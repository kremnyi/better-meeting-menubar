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
        var scanned: [URL: Folder] = [:]
        let meetings = folders.compactMap { folder -> MeetingHistoryItem? in
            guard !Task.isCancelled else { return nil }
            // The folder's date changes when files are added, removed, or replaced atomically.
            let path = folder.path
            let stamps = [Stamp(path), Stamp(path + "/metadata.json")]
            if let cached = previous[folder], cached.stamps == stamps {
                scanned[folder] = cached
                return cached.meeting
            }
            let meeting = read(folder)
            if meeting?.recoveryFolder == nil, stamps[0] != nil, stamps.allSatisfy({ ($0?.modified ?? 0) < settled }) {
                scanned[folder] = Folder(stamps: stamps, meeting: meeting)
            }
            return meeting
        }
        .sorted { $0.recordedAt > $1.recordedAt }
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

    var hasSearchIndex: Bool { searchCache.withLock { !$0.entries.isEmpty } }

    func search(_ meetings: [MeetingHistoryItem], query: String) -> [MeetingHistoryItem] {
        ranked(meetings, query: query).meetings
    }

    /// Meetings best match first. `query` also finds the best passages inside a transcript.
    func ranked(_ meetings: [MeetingHistoryItem], query text: String) -> (meetings: [MeetingHistoryItem], query: MeetingSearch.Query?) {
        guard let snapshot = searchSnapshot(for: meetings),
              let found = MeetingSearch.rank(text, indexes: meetings.map { snapshot.entries[$0.folderURL]!.index },
                                             vocabulary: snapshot.vocabulary) else { return ([], nil) }
        return (found.order.map { meetings[$0] }, found.query)
    }

    /// nil when the task was cancelled part-way, so a half-built index is never kept.
    private func searchSnapshot(for meetings: [MeetingHistoryItem]) -> SearchSnapshot? {
        let old = searchCache.withLock { $0 }
        // Check file stamps in parallel too. On a warm search they cost more than ranking.
        let changes = OSAllocatedUnfairLock(initialState: SearchSnapshot())
        for start in stride(from: 0, to: meetings.count, by: 16) {
            guard !Task.isCancelled else { return nil }
            DispatchQueue.concurrentPerform(iterations: min(16, meetings.count - start)) { offset in
                let meeting = meetings[start + offset]
                let folder = meeting.folderURL
                let path = folder.path
                let key = SearchKey(title: meeting.title, transcript: Stamp(path + "/transcript.md"), calendar: Stamp(path + "/calendar.json"))
                guard old.entries[folder]?.key != key else { return }
                let file = folder.appendingPathComponent("transcript.md")
                let index = MeetingSearch.Index(title: meeting.title, calendar: MeetingCalendar.searchFields(in: folder),
                                                transcript: (try? Data(contentsOf: file)) ?? Data())
                changes.withLock { $0.entries[folder] = (key, index) }
            }
        }
        var next = changes.withLock { $0 }
        if next.entries.isEmpty, old.entries.count == meetings.count { return old }
        for meeting in meetings where next.entries[meeting.folderURL] == nil {
            next.entries[meeting.folderURL] = old.entries[meeting.folderURL]
        }
        var vocabulary = Set<String>()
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
            var slots: [String: Int32] = [:]
            // Keep the original line offsets, but tokenize each field only once.
            // Split on the LF byte, including in CRLF files. Keep the BOM and empty lines in the byte offsets.
            let text = String(validating: transcript, as: UTF8.self) ?? ""
            let raw = text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            let start = raw.firstIndex { $0.hasPrefix("## Transcript") }.map { $0 + 1 } ?? 0
            let body = raw[start...]
            var offset = raw[..<start].reduce(0) { $0 + $1.utf8.count + 1 }
            var first = 0
            var line = start
            func endLine() {
                let end = offset + raw[line].utf8.count
                lines.append(Line(bytes: offset..<end, words: first..<sequence.count))
                offset = end + 1
                first = sequence.count
                line += 1
            }
            func add(_ text: String, weight: Float, newline: () -> Void = {}) {
                forEachToken(in: text) { word in
                    // All forms of a stem share an ID. Stem each spelling once.
                    let id = slots[word] ?? {
                        let stem = MeetingSearch.stem(word)
                        let id = terms[stem] ?? Int32(counts.count)
                        if Int(id) == counts.count {
                            terms[stem] = id
                            counts.append(0)
                        }
                        slots[word] = id
                        return id
                    }()
                    counts[Int(id)] += weight
                    sequence.append(id)
                } newline: { newline() }
            }
            // Phrases can cross transcript lines, but cannot cross fields.
            add(title, weight: 5)
            sequence.append(-1)
            add(calendar.joined(separator: "\n"), weight: 3)
            sequence.append(-1)
            first = sequence.count
            if !body.isEmpty {
                add(body.map(spokenPart).joined(separator: "\n"), weight: 1, newline: endLine)
                endLine()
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

    /// Returns the matching indexes, best first, or nil when the query has no words or the task was cancelled.
    /// A meeting must match every word, as the old substring search did. A phrase in quotes is required, not only preferred.
    static func rank(_ text: String, indexes: [Index], vocabulary: [String])
        -> (order: [Int], query: Query)? {
        var words: [String] = []
        forEachToken(in: text) { words.append($0) }
        guard !words.isEmpty, !indexes.isEmpty else { return nil }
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
        var matched = [Int](repeating: 0, count: indexes.count)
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
            let idf = log(1 + (Float(indexes.count) - containing + 0.5) / (containing + 0.5))
            for (index, tf) in frequencies.enumerated() where tf > 0 {
                let k1: Float = 1.2, b: Float = 0.75
                scores[index] += idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * indexes[index].length / average))
                matched[index] += 1
            }
        }
        var order = indexes.indices.filter { matched[$0] == words.count }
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

    /// Lowercase words without accents; letters and digits only. An apostrophe joins a word, as in "п'ять".
    /// Works on UTF-8 bytes, about six times faster than walking Unicode scalars over a whole transcript.
    /// Any non-ASCII letter counts as a word byte; only the Latin-1 and general punctuation blocks ("«", "—", "…") split.
    private static func forEachToken(in text: String, _ emit: (String) -> Void, newline: () -> Void = {}) {
        // Foundation returns an NSString. Convert it in bulk instead of copying one Unicode scalar at a time.
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) as NSString
        guard let data = folded.data(using: String.Encoding.utf8.rawValue) else { return }
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            var apostrophe = false
            func finish(at end: Int) {
                guard start < end else { return }
                let word = UnsafeBufferPointer(rebasing: bytes[start..<end])
                emit(apostrophe ? String(decoding: word.filter { $0 != 0x27 }, as: UTF8.self) : String(decoding: word, as: UTF8.self))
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
        let letters = Array(stem.unicodeScalars)
        let size = stem.utf8.count
        return vocabulary.filter { candidate in
            // The byte length is a cheap check before the letter-by-letter one.
            guard abs(candidate.utf8.count - size) <= 2 else { return false }
            let other = Array(candidate.unicodeScalars)
            guard abs(other.count - letters.count) <= 1, other != letters else { return false }
            let shortest = min(letters.count, other.count)
            var front = 0
            while front < shortest, letters[front] == other[front] { front += 1 }
            var back = 0
            while back < shortest - front, letters[letters.count - 1 - back] == other[other.count - 1 - back] { back += 1 }
            return front + back >= max(letters.count, other.count) - 1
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
