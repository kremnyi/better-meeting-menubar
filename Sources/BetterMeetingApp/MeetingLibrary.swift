import Foundation
import os

final class MeetingLibrary: Sendable {
    private struct Stamp: Equatable, Sendable {
        let modified: Date?
        let size: Int?
    }

    private struct Folder: Sendable {
        let stamps: [Stamp]
        let meeting: MeetingHistoryItem?
    }

    private let cache = OSAllocatedUnfairLock<[URL: Folder]>(initialState: [:])

    func meetings(in root: URL) throws -> [MeetingHistoryItem] {
        let folders = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        var scanned: [URL: Folder] = [:]
        let meetings = folders.compactMap { folder -> MeetingHistoryItem? in
            guard !Task.isCancelled else { return nil }
            // The folder's date changes when files are added, removed, or replaced atomically.
            let stamps = [Self.stamp(folder), Self.stamp(folder.appendingPathComponent("metadata.json"))]
            let meeting: MeetingHistoryItem?
            if let cached = cache.withLock({ $0[folder] }), cached.stamps == stamps,
               cached.meeting?.recoveryFolder == nil {
                meeting = cached.meeting
            } else {
                meeting = MeetingArtifacts.meeting(in: folder)
            }
            if Self.isSettled(stamps) { scanned[folder] = Folder(stamps: stamps, meeting: meeting) }
            return meeting
        }
        .sorted { $0.recordedAt > $1.recordedAt }
        let kept = scanned
        if !Task.isCancelled { cache.withLock { $0 = kept } }
        return meetings
    }

    private struct SearchKey: Equatable, Sendable {
        let title: String
        let transcript: Stamp
        let calendar: Stamp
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
        guard let snapshot = searchSnapshot(for: meetings),
              let found = MeetingSearch.rank(text, indexes: meetings.map { snapshot.entries[$0.folderURL]!.index },
                                             vocabulary: snapshot.vocabulary) else { return ([], nil) }
        return (found.order.map { meetings[$0] }, found.query)
    }

    private static func transcript(of meeting: MeetingHistoryItem) -> String {
        (try? String(contentsOf: meeting.folderURL.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? ""
    }

    /// nil when the task was cancelled part-way, so a half-built index is never kept.
    private func searchSnapshot(for meetings: [MeetingHistoryItem]) -> SearchSnapshot? {
        let old = searchCache.withLock { $0 }
        var next = SearchSnapshot()
        var stale: [(meeting: MeetingHistoryItem, key: SearchKey)] = []
        for meeting in meetings {
            guard !Task.isCancelled else { return nil }
            let key = SearchKey(title: meeting.title,
                                transcript: Self.stamp(meeting.folderURL.appendingPathComponent("transcript.md")),
                                calendar: Self.stamp(meeting.folderURL.appendingPathComponent("calendar.json")))
            if let entry = old.entries[meeting.folderURL], entry.key == key {
                next.entries[meeting.folderURL] = entry
            } else {
                stale.append((meeting, key))
            }
        }
        // Tokenizing a 2-hour transcript takes about 30 ms, so a cold library is indexed on all cores, a few meetings at a time
        // so that a cancelled search stops soon.
        for start in stride(from: 0, to: stale.count, by: 16) {
            guard !Task.isCancelled else { return nil }
            let batch = Array(stale[start..<min(start + 16, stale.count)])
            let built = OSAllocatedUnfairLock(initialState: [MeetingSearch.Index?](repeating: nil, count: batch.count))
            DispatchQueue.concurrentPerform(iterations: batch.count) { offset in
                let meeting = batch[offset].meeting
                let index = MeetingSearch.Index(title: meeting.title, calendar: MeetingCalendar.searchFields(in: meeting.folderURL),
                                                transcript: Self.transcript(of: meeting))
                built.withLock { $0[offset] = index }
            }
            let indexes = built.withLock { $0 }
            for (offset, item) in batch.enumerated() { next.entries[item.meeting.folderURL] = (item.key, indexes[offset]!) }
        }
        // The sorted vocabulary serves prefix and typo matches; rebuild it only when a meeting changed.
        let changed = !stale.isEmpty || old.entries.count != next.entries.count
        let vocabulary = changed ? Array(Set(next.entries.values.lazy.flatMap { $0.index.terms.keys })).sorted() : old.vocabulary
        guard !Task.isCancelled else { return nil }
        next.vocabulary = vocabulary
        let snapshot = next
        searchCache.withLock { $0 = snapshot }
        return snapshot
    }

    private static func stamp(_ url: URL) -> Stamp {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return Stamp(modified: values?.contentModificationDate, size: values?.fileSize)
    }

    /// Some file systems store whole seconds, so files changed in the last two seconds are read fresh until they settle.
    private static func isSettled(_ stamps: [Stamp]) -> Bool {
        let settled = Date().addingTimeInterval(-2)
        return stamps.allSatisfy { ($0.modified ?? .distantPast) < settled }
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
    struct Index: Sendable {
        /// Weighted count of each stem: a title or calendar word counts more than a transcript word.
        let terms: [String: Float]
        /// Every word in order as a 32-bit fingerprint of its stem, to find a phrase without reading the transcript again.
        /// A fingerprint match could be a clash, but a clash across a whole phrase of words is too rare to matter.
        let sequence: [UInt32]
        let length: Float

        init(title: String, calendar: [String], transcript: String) {
            var slots: [String: Int] = [:]
            var stems: [String] = [], fingerprints: [UInt32] = [], counts: [Float] = []
            var sequence: [UInt32] = []
            var length: Float = 0
            func add(_ text: String, weight: Float) {
                sequence.append(0)
                for word in MeetingSearch.tokens(text) {
                    // Stem each distinct word once: a transcript repeats words a lot.
                    let slot = slots[word] ?? {
                        let stem = MeetingSearch.stem(word)
                        slots[word] = stems.count
                        stems.append(stem)
                        fingerprints.append(MeetingSearch.fingerprint(stem))
                        counts.append(0)
                        return stems.count - 1
                    }()
                    counts[slot] += weight
                    sequence.append(fingerprints[slot])
                    length += 1
                }
            }
            add(title, weight: 5)
            add(calendar.joined(separator: "\n"), weight: 3)
            add(MeetingSearch.spoken(transcript).joined(separator: "\n"), weight: 1)
            var terms: [String: Float] = [:]
            for (stem, count) in zip(stems, counts) { terms[stem, default: 0] += count }
            self.terms = terms
            self.sequence = sequence
            self.length = max(length, 1)
        }
    }

    /// What a query looks for: per word, the stems that count as that word, and the phrase to rank first.
    struct Query: Sendable {
        let words: [[String: Float]]
        let phrase: [UInt32]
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
        let words = tokens(text)
        guard !words.isEmpty, !indexes.isEmpty else { return nil }
        let stemmed = words.map(stem)
        var variants = stemmed.map { [$0: Float(1)] }
        // The last word may still be typing.
        for match in prefixMatches(word: words[words.count - 1], stem: stemmed[stemmed.count - 1], in: vocabulary) {
            variants[words.count - 1][match] = 1
        }
        func counts(_ variants: [String: Float]) -> [Float] {
            indexes.map { index in variants.reduce(0) { $0 + $1.value * (index.terms[$1.key] ?? 0) } }
        }
        var frequencies = variants.map(counts)
        for position in words.indices where words[position].count >= 5 && frequencies[position].filter({ $0 > 0 }).count < rareMatches {
            for match in typoMatches(of: stemmed[position], in: vocabulary) where variants[position][match] == nil {
                variants[position][match] = typoWeight
            }
            frequencies[position] = counts(variants[position])
        }

        let average = indexes.reduce(0) { $0 + $1.length } / Float(indexes.count)
        var scores = [Float](repeating: 0, count: indexes.count)
        var matched = [Int](repeating: 0, count: indexes.count)
        for position in words.indices {
            guard !Task.isCancelled else { return nil }
            let containing = Float(frequencies[position].filter { $0 > 0 }.count)
            let idf = log(1 + (Float(indexes.count) - containing + 0.5) / (containing + 0.5))
            for (index, tf) in frequencies[position].enumerated() where tf > 0 {
                let k1: Float = 1.2, b: Float = 0.75
                scores[index] += idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * indexes[index].length / average))
                matched[index] += 1
            }
        }
        var order = indexes.indices.filter { matched[$0] == words.count }
        // Equal scores keep the caller's order, which is newest first.
        order.sort { scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1 }

        if stemmed.count > 1 {
            let phrase = stemmed.map(fingerprint)
            let withPhrase = Set(order.filter { contains(indexes[$0].sequence, phrase: phrase) })
            order = isQuoted(text) ? order.filter(withPhrase.contains)
                : order.filter(withPhrase.contains) + order.filter { !withPhrase.contains($0) }
        }
        return Task.isCancelled ? nil : (order, Query(words: variants, phrase: stemmed.count > 1 ? stemmed.map(fingerprint) : []))
    }

    /// Up to `limit` transcript lines that match the most query words, best first, each with its timecode.
    /// A line without a timecode, such as an edited paragraph, belongs to the timecode above it.
    static func passages(in markdown: String, matching query: Query, limit: Int) -> [(time: TimeInterval?, text: String)] {
        var found: [(score: Int, time: TimeInterval?, text: String)] = []
        var current: TimeInterval?
        for line in transcriptLines(markdown) {
            if let time = MeetingTools.timecode(atStartOf: line) { current = time }
            let text = spokenPart(line)
            let lineStems = stems(text)
            let hits = query.words.filter { word in word.keys.contains { lineStems.contains($0) } }.count
            guard hits > 0 else { continue }
            let phrase = !query.phrase.isEmpty && contains(lineStems.map(fingerprint), phrase: query.phrase)
            found.append((hits + (phrase ? query.words.count : 0), current, text))
        }
        // Higher score first; the earlier line wins a tie.
        let best = found.enumerated().sorted { ($0.element.score, $1.offset) > ($1.element.score, $0.offset) }
        return best.prefix(limit).map { ($0.element.time, $0.element.text) }
    }

    /// Lowercase words without accents; letters and digits only. An apostrophe joins a word, as in "п'ять".
    /// Works on UTF-8 bytes, about six times faster than walking Unicode scalars over a whole transcript.
    /// Any non-ASCII letter counts as a word byte; only the Latin-1 and general punctuation blocks ("«", "—", "…") split.
    static func tokens(_ text: String) -> [String] {
        var folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return folded.withUTF8 { bytes in
            var words: [String] = []
            var start = -1
            var apostrophe = false
            var inWord = false
            func finish(at end: Int) {
                guard start >= 0 else { return }
                let word = UnsafeBufferPointer(rebasing: bytes[start..<end])
                words.append(apostrophe ? String(decoding: word.filter { $0 != 0x27 }, as: UTF8.self) : String(decoding: word, as: UTF8.self))
                start = -1
                apostrophe = false
            }
            for (index, byte) in bytes.enumerated() {
                // A continuation byte (10xxxxxx) belongs to the character before it and keeps that character's class.
                if byte & 0xC0 != 0x80 {
                    inWord = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x80 && byte != 0xC2 && byte != 0xE2)
                    if byte == 0x27, start >= 0 { apostrophe = true; inWord = true }
                }
                if inWord { if start < 0 { start = index } } else { finish(at: index) }
            }
            finish(at: bytes.count)
            return words
        }
    }

    static func fingerprint(_ stem: String) -> UInt32 { UInt32(truncatingIfNeeded: stem.hashValue) | 1 }

    static func stems(_ text: String) -> [String] { tokens(text).map(stem) }

    /// Cuts the longest known ending if at least three letters stay. Both sides of a match are cut the same way,
    /// so "зустріч" meets "зустрічі" and "scheduled" meets "schedule" without a dictionary.
    static func stem(_ word: String) -> String {
        guard word.count > 3 else { return word }
        for length in stride(from: min(6, word.count - 3), through: 1, by: -1) {
            let ending = String(word.suffix(length))
            if endings.contains(ending), !(ending == "s" && word.hasSuffix("ss")) { return String(word.dropLast(length)) }
        }
        return word
    }

    /// Ukrainian, Russian, then English endings, folded like the words they meet ("й" becomes "и").
    private static let endings: Set<String> = Set("""
        ювали овали ували ывали ються ається ується лися лись лася лося ться
        ують ають яють али яли или ули ала яла ила ула ало яло ило ать ять ить ати яти ити уть ють ают яют ует ает
        ами ями ові еві ого его ому ему ими ыми ах ях ам ям ом ем ою ею ої ей ів ов ев ий ій ой ую юю ая яя ое ее ие ые
        ит ат ят ут ют ет ал ял ил ул ли ла ло ть ти ся сь
        а я у ю и ы і е є о ь
        ings ing ed es s e ly
        """.split(whereSeparator: \.isWhitespace).map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) })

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

    /// A plain loop: this runs over every word of every candidate transcript.
    private static func contains(_ words: [UInt32], phrase: [UInt32]) -> Bool {
        guard let first = phrase.first, words.count >= phrase.count else { return false }
        var start = 0
        while start <= words.count - phrase.count {
            if words[start] == first {
                var offset = 1
                while offset < phrase.count, words[start + offset] == phrase[offset] { offset += 1 }
                if offset == phrase.count { return true }
            }
            start += 1
        }
        return false
    }

    private static func isQuoted(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, let first = trimmed.first, let last = trimmed.last else { return false }
        return "\"\u{201C}\u{201E}\u{00AB}".contains(first) && "\"\u{201D}\u{201C}\u{00BB}".contains(last)
    }

    /// The lines without their timecode and language tag, which every line repeats.
    static func spoken(_ markdown: String) -> [String] { transcriptLines(markdown).map(spokenPart) }

    /// The lines after "## Transcript", or every line when the user's edit removed that heading.
    private static func transcriptLines(_ markdown: String) -> ArraySlice<String> {
        let lines = markdown.components(separatedBy: "\n")
        guard let heading = lines.firstIndex(where: { $0.hasPrefix("## Transcript") }) else { return lines[...] }
        return lines[(heading + 1)...]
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
