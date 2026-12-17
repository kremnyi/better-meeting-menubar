import Foundation
import os

final class MeetingLibrary: Sendable {
    private struct Stamp: Equatable, Sendable {
        let inode: ino_t
        let modified: time_t
        let nanos: Int
        let size: off_t
        let changed: time_t
        let changedNanos: Int

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            inode = info.st_ino
            modified = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    private struct Folder: Sendable {
        let stamps: [Stamp?]
        let meeting: MeetingHistoryItem?
    }

    private let cache = OSAllocatedUnfairLock<[URL: Folder]>(initialState: [:])
    private let read: @Sendable (URL) -> MeetingHistoryItem?

    init(read: @escaping @Sendable (URL) -> MeetingHistoryItem? = { MeetingArtifacts.meeting(in: $0) }) {
        self.read = read
    }

    func meetings(in root: URL) throws -> [MeetingHistoryItem] {
        let folders = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        )
        let settled = time(nil) - 2
        let previous = cache.withLock { $0 }
        var results = [(folder: URL, entry: Folder?, meeting: MeetingHistoryItem?)?](repeating: nil, count: folders.count)
        let folderCount = folders.count
        results.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            func scan(_ index: Int) {
                guard !Task.isCancelled else { return }
                let folder = folders[index]
                // The folder's date changes when files are added, removed, or replaced atomically.
                let path = folder.path
                let stamps = [Stamp(path), Stamp(path + "/metadata.json")]
                if let cached = previous[folder], cached.stamps == stamps {
                    base[index] = (folder, cached, cached.meeting)
                    return
                }
                let meeting = self.read(folder)
                let entry: Folder? = (meeting?.recoveryFolder == nil && stamps[0] != nil
                    && stamps.allSatisfy { ($0?.modified ?? 0) < settled })
                    ? Folder(stamps: stamps, meeting: meeting)
                    : nil
                base[index] = (folder, entry, meeting)
            }
            if folderCount >= 8 {
                DispatchQueue.concurrentPerform(iterations: folderCount, execute: scan)
            } else {
                for index in 0..<folderCount { scan(index) }
            }
        }
        var scanned: [URL: Folder] = [:]
        scanned.reserveCapacity(folderCount)
        var meetings: [MeetingHistoryItem] = []
        meetings.reserveCapacity(folderCount)
        for item in results {
            guard let item else { continue }
            if let entry = item.entry { scanned[item.folder] = entry }
            if let meeting = item.meeting { meetings.append(meeting) }
        }
        meetings.sort { $0.recordedAt > $1.recordedAt }
        if !Task.isCancelled { cache.withLock { [scanned] in $0 = scanned } }
        return meetings
    }

    private struct SearchKey: Equatable, Sendable {
        let title: String
        let transcript: Stamp?
        let calendar: Stamp?
    }

    private struct SearchSnapshot: Sendable {
        var entries: [URL: (key: SearchKey, index: MeetingSearch.Index)] = [:]
        var vocabulary: [String] = []
    }

    /// One tokenized index per meeting, rebuilt only when its title, transcript.md, or calendar.json changes.
    /// Typing re-ranks the whole library on every keystroke; re-reading and re-tokenizing all transcripts each time is too slow.
    private let searchCache = OSAllocatedUnfairLock(initialState: SearchSnapshot())

    func search(_ meetings: [MeetingHistoryItem], query: String) -> [MeetingHistoryItem] {
        ranked(meetings, query: query).meetings
    }

    /// Meetings best match first. `query` also finds the best passages inside a transcript.
    func ranked(_ meetings: [MeetingHistoryItem], query text: String) -> (meetings: [MeetingHistoryItem], query: MeetingSearch.Query?) {
        guard !meetings.isEmpty, !Task.isCancelled else { return ([], nil) }
        var words: [String] = []
        MeetingSearch.forEachToken(in: text) { words.append(String(decoding: $0, as: UTF8.self)) }
        guard !words.isEmpty, let snapshot = searchSnapshot(for: meetings) else { return ([], nil) }
        let indexes = meetings.map { snapshot.entries[$0.folderURL]!.index }
        guard let found = MeetingSearch.rank(text, words: words, indexes: indexes, vocabulary: snapshot.vocabulary)
        else { return ([], nil) }
        return (found.order.map { meetings[$0] }, found.query)
    }

    /// Pre-warm the search index in the background so the first keystroke in the search box is instant.
    func warmSearchIndex(for meetings: [MeetingHistoryItem]) {
        guard !meetings.isEmpty, !Task.isCancelled else { return }
        _ = searchSnapshot(for: meetings)
    }

    /// nil when the task was cancelled part-way, so a half-built index is never kept.
    private func searchSnapshot(for meetings: [MeetingHistoryItem]) -> SearchSnapshot? {
        let old = searchCache.withLock { $0 }
        // Build changed entries into a pre-sized array with zero lock contention across all cores.
        let total = meetings.count
        var built = [(folder: URL, key: SearchKey, index: MeetingSearch.Index)?](repeating: nil, count: total)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        built.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: total) { i in
                if Task.isCancelled || cancelled.withLock({ $0 }) {
                    cancelled.withLock { $0 = true }
                    return
                }
                let meeting = meetings[i]
                let folder = meeting.folderURL
                let path = folder.path
                let key = SearchKey(title: meeting.title, transcript: Stamp(path + "/transcript.md"), calendar: Stamp(path + "/calendar.json"))
                guard old.entries[folder]?.key != key else { return }
                let file = folder.appendingPathComponent("transcript.md")
                let fields = key.calendar == nil ? [] : MeetingCalendar.searchFields(in: folder)
                let index = MeetingSearch.Index(title: meeting.title, calendar: fields,
                                                transcript: (try? Data(contentsOf: file)) ?? Data())
                buffer[i] = (folder, key, index)
            }
        }
        guard !Task.isCancelled, !cancelled.withLock({ $0 }) else { return nil }
        var next = SearchSnapshot()
        var anyChange = false
        for item in built {
            if let item {
                next.entries[item.folder] = (item.key, item.index)
                anyChange = true
            }
        }
        if !anyChange, old.entries.count == meetings.count { return old }
        next.entries.reserveCapacity(meetings.count)
        for meeting in meetings where next.entries[meeting.folderURL] == nil {
            next.entries[meeting.folderURL] = old.entries[meeting.folderURL]
        }
        var vocabulary = Set<String>()
        vocabulary.reserveCapacity(max(old.vocabulary.count, meetings.count * 256))
        for entry in next.entries.values {
            guard !Task.isCancelled else { return nil }
            vocabulary.formUnion(entry.index.terms.keys)
        }
        next.vocabulary = vocabulary.sorted()
        guard !Task.isCancelled else { return nil }
        searchCache.withLock { [next] in $0 = next }
        return next
    }

    /// Use the same token positions for passages and ranking. Read the file again so edits during a search win.
    func passages(in markdown: Data, for meeting: MeetingHistoryItem, matching query: MeetingSearch.Query,
                  limit: Int) -> [(time: TimeInterval?, text: String)] {
        let cached = searchCache.withLock { $0.entries[meeting.folderURL]?.index }
        let index = cached.flatMap { $0.digest == MeetingSearch.digest(markdown) ? $0 : nil }
            ?? MeetingSearch.Index(title: "", calendar: [], transcript: markdown)
        return index.passages(in: markdown, matching: query, limit: limit)
    }
}

/// Ranked, forgiving transcript search. Words are folded (case, accents), reduced to a stem by a light suffix
/// stripper, and scored with BM25; title and calendar words weigh more than transcript words.
///
/// Why not `NLTagger(.lemma)`: measured on macOS 15, it returns no lemma at all for Ukrainian, and it costs
/// about 3 µs a word (a 2-hour transcript is ~18,000 words, so ~55 ms per meeting). A suffix stripper treats
/// Ukrainian, Russian, and English the same way. The idea (fold, light stemmer, BM25, typo fallback only for rare
/// words) comes from the MIT-licensed Hex app, src/meeting/query.rs; the code here is written fresh.
enum MeetingSearch {
    // Offsets must refer to identical UTF-8 bytes, even when two Unicode strings compare equal.
    static func digest(_ data: Data) -> Int {
        var hasher = Hasher()
        data.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    struct Index: Sendable {
        private struct Line: Sendable {
            let bytes: Range<Int>
            let words: Range<Int>
        }

        let digest: Int
        private(set) var terms: [String: Int32] = [:]
        private var counts: [Float] = []
        private var sequence: [Int32] = []
        private var lines: [Line] = []
        var length: Float { Float(max(1, sequence.count - 2)) }

        init(title: String, calendar: [String], transcript: Data) {
            digest = MeetingSearch.digest(transcript)
            var slots = MeetingSearch.TokenSlots()
            var scratch: [UInt8] = []
            scratch.reserveCapacity(64)

            func emitFolded(_ bytes: UnsafeBufferPointer<UInt8>, weight: Float) {
                guard !bytes.isEmpty else { return }
                let id = slots.id(for: bytes) {
                    let stem = MeetingSearch.stem(String(decoding: bytes, as: UTF8.self))
                    if let existing = terms[stem] { return existing }
                    let fresh = Int32(counts.count)
                    terms[stem] = fresh
                    counts.append(0)
                    return fresh
                }
                counts[Int(id)] += weight
                sequence.append(id)
            }

            func addString(_ text: String, weight: Float) {
                guard !text.isEmpty else { return }
                var copy = text
                copy.withUTF8 { raw in
                    MeetingSearch.scanUTF8(raw, scratch: &scratch) { emitFolded($0, weight: weight) }
                }
            }

            // Phrases can cross transcript lines, but cannot cross fields.
            addString(title, weight: 5)
            sequence.append(-1)
            for field in calendar { addString(field, weight: 3) }
            sequence.append(-1)
            guard !transcript.isEmpty else { return }
            transcript.withUnsafeBytes { rawBuf in
                let bytes = rawBuf.bindMemory(to: UInt8.self)
                guard !bytes.isEmpty else { return }
                // Validate UTF-8 once via cheap check only on invalid sequences; match original behavior.
                let heading: [UInt8] = Array("## Transcript".utf8)
                // Walk LF-delimited byte ranges directly without allocating Strings or joining lines.
                var lineStart = 0
                var bodyStart: Int?
                var pos = 0
                while pos <= bytes.count {
                    if pos == bytes.count || bytes[pos] == 10 {
                        let lineLen = pos - lineStart
                        if bodyStart == nil, lineLen >= heading.count {
                            var match = true
                            for k in 0..<heading.count where bytes[lineStart + k] != heading[k] {
                                match = false
                                break
                            }
                            if match {
                                bodyStart = pos + 1
                                break
                            }
                        }
                        lineStart = pos + 1
                    }
                    pos += 1
                }
                var cursor = bodyStart ?? 0
                guard cursor <= bytes.count else { return }
                // Reserve roughly based on average ~6 bytes/word and ~80 bytes/line.
                let remaining = bytes.count - cursor
                sequence.reserveCapacity(sequence.count + remaining / 6)
                lines.reserveCapacity(remaining / 60 + 16)
                while cursor <= bytes.count {
                    var lineEnd = cursor
                    while lineEnd < bytes.count && bytes[lineEnd] != 10 { lineEnd += 1 }
                    let firstWord = sequence.count
                    // Strip leading "[00:02:05] [uk] " metadata brackets directly in UTF-8 bytes.
                    var spokenStart = cursor
                    while spokenStart < lineEnd && bytes[spokenStart] == 0x5B { // '['
                        var close = spokenStart + 1
                        while close < lineEnd && bytes[close] != 0x5D { close += 1 } // ']'
                        guard close < lineEnd else { break }
                        spokenStart = close + 1
                        while spokenStart < lineEnd && bytes[spokenStart] == 0x20 { spokenStart += 1 }
                    }
                    if spokenStart < lineEnd {
                        let slice = UnsafeBufferPointer(start: bytes.baseAddress! + spokenStart, count: lineEnd - spokenStart)
                        MeetingSearch.scanUTF8(slice, scratch: &scratch) { emitFolded($0, weight: 1) }
                    }
                    lines.append(Line(bytes: cursor..<lineEnd, words: firstWord..<sequence.count))
                    if lineEnd == bytes.count { break }
                    cursor = lineEnd + 1
                }
            }
        }

        func count(_ stem: String) -> Float { terms[stem].map { counts[Int($0)] } ?? 0 }

        func containsPhrase(_ phrase: [String]) -> Bool {
            let ids = phrase.compactMap { terms[$0] }
            return ids.count == phrase.count && contains(ids, in: sequence.indices)
        }

        // Check the remaining words only where the first one occurs.
        private func contains(_ phrase: [Int32], in range: Range<Int>) -> Bool {
            guard let first = phrase.first, range.count >= phrase.count else { return false }
            return sequence.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return false }
                var position = range.lowerBound
                let stop = range.upperBound - phrase.count + 1
                // Darwin's wchar_t is Int32, the same as a term ID.
                while position < stop, let hit = wmemchr(base + position, first, stop - position) {
                    let i = UnsafePointer(hit) - base
                    if buffer[i...].starts(with: phrase) { return true }
                    position = i + 1
                }
                return false
            }
        }

        /// Score by exact stem IDs. Decode only the winning lines and their nearest preceding timecodes.
        func passages(in markdown: Data, matching query: Query, limit: Int) -> [(TimeInterval?, String)] {
            // A word can have dozens of prefix and typo matches. Mark their IDs once per word.
            var marks = [Int](repeating: -1, count: terms.count)
            var scores = [Int](repeating: 0, count: lines.count)
            for (word, variants) in query.words.enumerated() {
                for stem in variants.keys {
                    if let id = terms[stem] { marks[Int(id)] = word }
                }
                for (i, line) in lines.enumerated() {
                    for j in line.words where marks[Int(sequence[j])] == word {
                        scores[i] += 1
                        break
                    }
                }
            }
            let phrase = query.phrase.compactMap { terms[$0] }
            let canMatch = !phrase.isEmpty && phrase.count == query.phrase.count
            var best: [Int] = []
            for i in lines.indices where scores[i] > 0 {
                if canMatch && scores[i] == query.words.count && contains(phrase, in: lines[i].words) {
                    scores[i] += query.words.count
                }
                let rank = best.firstIndex { scores[$0] < scores[i] } ?? best.count
                if rank < limit {
                    best.insert(i, at: rank)
                    if best.count > limit { best.removeLast() }
                }
            }
            func line(_ i: Int) -> String { String(decoding: markdown[lines[i].bytes], as: UTF8.self) }
            return best.map { match in
                let text = line(match)
                var time = MeetingTools.timecode(atStartOf: text)
                var i = match
                while time == nil && i > 0 {
                    i -= 1
                    time = MeetingTools.timecode(atStartOf: line(i))
                }
                return (time, spokenPart(text))
            }
        }
    }

    /// What a query looks for: per word, the stems that count as that word, and the phrase to rank first.
    struct Query: Sendable {
        let words: [[String: Float]]
        let phrase: [String]
    }

    /// A stem found by typo counts less than one found by spelling or prefix.
    private static let typoWeight: Float = 0.5
    /// A word with fewer matching meetings than this gets typo matches too.
    private static let rareMatches = 3
    private static let maxPrefixStems = 40

    /// Returns matching indexes, best first. Stop as soon as the intersection is empty.
    /// A meeting must match every word, as the old substring search did. A phrase in quotes is required, not only preferred.
    fileprivate static func rank(_ text: String, words: [String], indexes: [Index], vocabulary: [String])
        -> (order: [Int], query: Query)? {
        let stemmed = words.map(stem)
        var variants = stemmed.map { [$0: Float(1)] }
        // The last word may still be typing.
        for match in prefixMatches(word: words[words.count - 1], stem: stemmed[stemmed.count - 1], in: vocabulary) {
            variants[words.count - 1][match] = 1
        }
        func counts(_ variants: [String: Float]) -> [Float] {
            indexes.map { index in variants.reduce(0) { $0 + $1.value * index.count($1.key) } }
        }
        let average = indexes.reduce(0) { $0 + $1.length } / Float(indexes.count)
        var scores = [Float](repeating: 0, count: indexes.count)
        var order = Array(indexes.indices)
        for position in words.indices {
            guard !Task.isCancelled else { return nil }
            var frequencies = counts(variants[position])
            var containing = Float(frequencies.count { $0 > 0 })
            if containing < Float(rareMatches), words[position].count >= 5 {
                let matches = typoMatches(of: stemmed[position], in: vocabulary)
                if !matches.isEmpty {
                    for match in matches where variants[position][match] == nil { variants[position][match] = typoWeight }
                    frequencies = counts(variants[position])
                    containing = Float(frequencies.count { $0 > 0 })
                }
            }
            order.removeAll { frequencies[$0] == 0 }
            guard !order.isEmpty else { return nil }
            let idf = log(1 + (Float(indexes.count) - containing + 0.5) / (containing + 0.5))
            for index in order {
                let tf = frequencies[index]
                let k1: Float = 1.2, b: Float = 0.75
                scores[index] += idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * indexes[index].length / average))
            }
        }
        // Equal scores keep the caller's order, which is newest first.
        order.sort { scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1 }

        let phrase = stemmed.count > 1 ? stemmed : []
        if !phrase.isEmpty {
            var rest: [Int] = []
            order = order.filter {
                if indexes[$0].containsPhrase(phrase) { return true }
                rest.append($0)
                return false
            }
            if !isQuoted(text) { order += rest }
        }
        return Task.isCancelled ? nil : (order, Query(words: variants, phrase: phrase))
    }

    /// Open-addressed flat byte table mapping distinct folded spellings to term IDs with zero per-token allocations.
    fileprivate struct TokenSlots {
        private struct Entry {
            var hash: UInt64 = 0
            var offset: Int32 = 0
            var length: Int32 = 0
            var id: Int32 = -1
        }

        private var arena: [UInt8] = []
        private var table: [Entry] = Array(repeating: Entry(), count: 1024)
        private var count = 0

        init() {
            arena.reserveCapacity(16_384)
        }

        mutating func id(for bytes: UnsafeBufferPointer<UInt8>, make: () -> Int32) -> Int32 {
            var hash: UInt64 = 14_695_981_039_346_656_037
            for b in bytes {
                hash ^= UInt64(b)
                hash = hash &* 1_099_511_628_211
            }
            if count * 10 >= table.count * 7 { grow() }
            let mask = table.count - 1
            var slot = Int(truncatingIfNeeded: hash) & mask
            let len = Int32(bytes.count)
            while table[slot].id >= 0 {
                if table[slot].hash == hash && table[slot].length == len {
                    let off = Int(table[slot].offset)
                    let matches = arena.withUnsafeBytes { arenaBuf in
                        memcmp(arenaBuf.baseAddress! + off, bytes.baseAddress!, Int(len)) == 0
                    }
                    if matches { return table[slot].id }
                }
                slot = (slot + 1) & mask
            }
            let id = make()
            let offset = Int32(arena.count)
            arena.append(contentsOf: bytes)
            table[slot] = Entry(hash: hash, offset: offset, length: len, id: id)
            count += 1
            return id
        }

        private mutating func grow() {
            let old = table
            table = Array(repeating: Entry(), count: old.count * 2)
            let mask = table.count - 1
            for entry in old where entry.id >= 0 {
                var slot = Int(truncatingIfNeeded: entry.hash) & mask
                while table[slot].id >= 0 { slot = (slot + 1) & mask }
                table[slot] = entry
            }
        }
    }

    /// Single-pass zero-copy UTF-8 folding scanner for ASCII and Ukrainian/Russian Cyrillic.
    /// Falls back to Foundation's `.folding` only for words containing accented Latin or rare Unicode scalars,
    /// preserving identical folding behavior while eliminating NSString/UTF-16 overhead on 99.9% of text.
    static func scanUTF8(
        _ bytes: UnsafeBufferPointer<UInt8>,
        scratch: inout [UInt8],
        emit: (UnsafeBufferPointer<UInt8>) -> Void
    ) {
        let count = bytes.count
        var i = 0
        var wordRawStart = 0
        var needsSlowFold = false
        scratch.removeAll(keepingCapacity: true)

        func flushWord(at end: Int) {
            if !needsSlowFold {
                if !scratch.isEmpty {
                    scratch.withUnsafeBufferPointer(emit)
                    scratch.removeAll(keepingCapacity: true)
                }
            } else {
                scratch.removeAll(keepingCapacity: true)
                needsSlowFold = false
                if wordRawStart < end {
                    let slice = UnsafeBufferPointer(start: bytes.baseAddress! + wordRawStart, count: end - wordRawStart)
                    let rawString = String(decoding: slice, as: UTF8.self)
                    forEachToken(in: rawString) { data in
                        data.withUnsafeBytes { raw in
                            emit(raw.bindMemory(to: UInt8.self))
                        }
                    }
                }
            }
        }

        while i < count {
            let b = bytes[i]
            if b < 0x80 {
                if (0x61...0x7A).contains(b) || (0x30...0x39).contains(b) {
                    if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                    if !needsSlowFold { scratch.append(b) }
                    i += 1
                } else if (0x41...0x5A).contains(b) {
                    if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                    if !needsSlowFold { scratch.append(b | 0x20) }
                    i += 1
                } else if b == 0x27 && (!scratch.isEmpty || needsSlowFold) {
                    // Apostrophe joins letters inside a word ("п'ять" -> "пять").
                    i += 1
                } else {
                    flushWord(at: i)
                    i += 1
                }
            } else if b == 0xD0, i + 1 < count {
                let c = bytes[i + 1]
                if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                if !needsSlowFold {
                    if c >= 0xB0 && c <= 0xBF {
                        // а..п, with й (D0 B9) folded to и (D0 B8).
                        scratch.append(0xD0)
                        scratch.append(c == 0xB9 ? 0xB8 : c)
                    } else if c >= 0x90 && c <= 0x9F {
                        // А..П -> а..п, with Й (D0 99) -> и (D0 B8).
                        scratch.append(0xD0)
                        scratch.append(c == 0x99 ? 0xB8 : (c + 0x20))
                    } else if c >= 0xA0 && c <= 0xAF {
                        // Р..Я -> р..я (D1 80..8F).
                        scratch.append(0xD1)
                        scratch.append(c - 0x20)
                    } else if c == 0x81 {
                        // Ё -> е (D0 B5).
                        scratch.append(0xD0); scratch.append(0xB5)
                    } else if c == 0x84 {
                        // Є -> є (D1 94).
                        scratch.append(0xD1); scratch.append(0x94)
                    } else if c == 0x86 || c == 0x87 {
                        // І, Ї -> і (D1 96).
                        scratch.append(0xD1); scratch.append(0x96)
                    } else {
                        needsSlowFold = true
                    }
                }
                i += 2
            } else if b == 0xD1, i + 1 < count {
                let c = bytes[i + 1]
                if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                if !needsSlowFold {
                    if c >= 0x80 && c <= 0x8F {
                        // р..я
                        scratch.append(0xD1); scratch.append(c)
                    } else if c == 0x91 {
                        // ё -> е (D0 B5).
                        scratch.append(0xD0); scratch.append(0xB5)
                    } else if c == 0x94 || c == 0x96 {
                        // є, і
                        scratch.append(0xD1); scratch.append(c)
                    } else if c == 0x97 {
                        // ї -> і (D1 96).
                        scratch.append(0xD1); scratch.append(0x96)
                    } else {
                        needsSlowFold = true
                    }
                }
                i += 2
            } else if b == 0xD2, i + 1 < count {
                let c = bytes[i + 1]
                if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                if !needsSlowFold {
                    if c == 0x90 || c == 0x91 {
                        // Ґ, ґ -> ґ (D2 91).
                        scratch.append(0xD2); scratch.append(0x91)
                    } else {
                        needsSlowFold = true
                    }
                }
                i += 2
            } else if Self.foldsToLetter(bytes, at: i) {
                // µ and the Ω, K, Å signs fold to letters, so they stay in the word like forEachToken keeps them.
                if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                needsSlowFold = true
                i += b == 0xC2 ? 2 : 3
            } else if b == 0xC2 {
                // Latin-1 punctuation block («, », NBSP) splits words.
                flushWord(at: i)
                i += 2
            } else if b == 0xE2 {
                // General punctuation block (—, …, “, ”, ’) splits words.
                flushWord(at: i)
                i += 3
            } else {
                // Accented Latin, combining diacritics, or other Unicode scripts: fold this word with Foundation.
                if scratch.isEmpty && !needsSlowFold { wordRawStart = i }
                needsSlowFold = true
                i += 1
            }
        }
        flushWord(at: count)
    }

    /// The only scalars in the two splitting blocks that Foundation's folding turns into letters:
    /// µ (C2 B5) becomes μ, and the Ω, K, Å signs (E2 84 A6, AA, AB) become ω, k, a.
    private static func foldsToLetter(_ bytes: UnsafeBufferPointer<UInt8>, at i: Int) -> Bool {
        switch bytes[i] {
        case 0xC2: i + 1 < bytes.count && bytes[i + 1] == 0xB5
        case 0xE2: i + 2 < bytes.count && bytes[i + 1] == 0x84 && [0xA6, 0xAA, 0xAB].contains(bytes[i + 2])
        default: false
        }
    }

    /// Lowercase words without accents; letters and digits only. An apostrophe joins a word, as in "п'ять".
    /// Works on UTF-8 bytes, about six times faster than walking Unicode scalars over a whole transcript.
    /// Any non-ASCII letter counts as a word byte; only the Latin-1 and general punctuation blocks ("«", "—", "…") split.
    static func forEachToken(in text: String, _ emit: (Data) -> Void, newline: () -> Void = {}) {
        // Foundation returns an NSString. Convert it in bulk instead of copying one Unicode scalar at a time.
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) as NSString
        guard let data = folded.data(using: String.Encoding.utf8.rawValue) else { return }
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            var apostrophe = false
            func finish(at end: Int) {
                guard start < end else { return }
                // Hash the original bytes. Only distinct spellings need Swift strings and Unicode hashing.
                let word = data[start..<end]
                emit(apostrophe ? word.filter { $0 != 0x27 } : word)
                apostrophe = false
            }
            for (i, byte) in bytes.enumerated() {
                if byte >= 0x80 && byte != 0xC2 && byte != 0xE2 { continue }
                if (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte) { continue }
                if byte == 0x27 && start < i { apostrophe = true; continue }
                finish(at: i)
                if byte == 10 { newline() }
                // The two punctuation blocks occupy two or three bytes including their continuation bytes.
                start = i + (byte == 0xC2 ? 2 : byte == 0xE2 ? 3 : 1)
            }
            finish(at: bytes.count)
        }
    }

    /// Cuts the longest known ending if at least three letters stay. Both sides of a match are cut the same way,
    /// so "зустріч" meets "зустрічі" and "scheduled" meets "schedule" without a dictionary.
    static func stem(_ word: String) -> String {
        guard let last = word.utf8.last, endingBytes.contains(last),
              let minimum = word.index(word.startIndex, offsetBy: 3, limitedBy: word.endIndex) else { return word }
        var start = word.endIndex
        var cut = start
        for _ in 0..<6 where start > minimum {
            start = word.index(before: start)
            let suffix = word[start...]
            if endings.contains(suffix), !(suffix == "s" && word.hasSuffix("ss")) { cut = start }
        }
        return cut == word.endIndex ? word : String(word[..<cut])
    }

    private static let endingBytes = Set(endings.compactMap { $0.utf8.last })

    /// Ukrainian, Russian, then English endings, folded like the words they meet ("й" becomes "и").
    private static let endings: Set<Substring> = Set("""
        ювали овали ували ывали ються ається ується лися лись лася лося ться
        ують ають яють али яли или ули ала яла ила ула ало яло ило ать ять ить ати яти ити уть ють ают яют ует ает
        ами ями ові еві ого его ому ему ими ыми ах ях ам ям ом ем ою ею ої ей ів ов ев ий ій ой ую юю ая яя ое ее ие ые
        ит ат ят ут ют ет ал ял ил ул ли ла ло ть ти ся сь
        а я у ю и ы і е є о ь
        ings ing ed es s e ly
        """.split(whereSeparator: \.isWhitespace).map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)[...] })

    /// Stems that start with what is typed so far, and short stems that the typed word extends ("meetin" finds "meet").
    private static func prefixMatches(word: String, stem: String, in vocabulary: [String]) -> [String] {
        guard stem.count >= 3 else { return [] }
        var matches: [String] = []
        var position = lowerBound(of: stem, in: vocabulary)
        while position < vocabulary.count, vocabulary[position].hasPrefix(stem), matches.count < maxPrefixStems {
            matches.append(vocabulary[position])
            position += 1
        }
        // Only an unfinished ending of up to three letters: "marketing" must not reach "mark".
        for length in stride(from: max(4, word.count - 3), to: word.count, by: 1) {
            let shorter = String(word.prefix(length))
            let at = lowerBound(of: shorter, in: vocabulary)
            if at < vocabulary.count, vocabulary[at] == shorter { matches.append(shorter) }
        }
        return matches
    }

    /// Stems one letter away: one letter changed, missing, or extra.
    private static func typoMatches(of stem: String, in vocabulary: [String]) -> [String] {
        let letters = stem.unicodeScalars
        let size = stem.utf8.count
        return vocabulary.filter { candidate in
            guard abs(candidate.utf8.count - size) <= 2 else { return false }
            // After the first difference, one deletion on either side or a substitution must suffice.
            var a = letters[...], b = candidate.unicodeScalars[...]
            while let first = a.first, first == b.first {
                a.removeFirst()
                b.removeFirst()
            }
            if a.isEmpty || b.isEmpty { return a.count + b.count == 1 }
            return a.dropFirst().elementsEqual(b) || a.elementsEqual(b.dropFirst())
                || a.dropFirst().elementsEqual(b.dropFirst())
        }
    }

    private static func lowerBound(of value: String, in sorted: [String]) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func isQuoted(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, let first = trimmed.first, let last = trimmed.last else { return false }
        return "\"\u{201C}\u{201E}\u{00AB}".contains(first) && "\"\u{201D}\u{201C}\u{00BB}".contains(last)
    }

    /// "[00:02:05] [uk] Speaker 1: text" becomes "Speaker 1: text".
    private static func spokenPart(_ line: String) -> String {
        var rest = Substring(line)
        while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            rest = rest[rest.index(after: close)...].drop(while: { $0 == " " })
        }
        return String(rest)
    }
}
