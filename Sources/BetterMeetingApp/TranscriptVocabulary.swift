import FluidAudio
import Foundation

typealias ParakeetWordTiming = WordTiming

/// Keep acoustic hints separate from literal spelling corrections. Reapply the
/// latter after loading a cached pass, without teaching Whisper the wrong name.
struct TranscriptVocabulary {
    let prompt: String
    /// Latin-script terms (4+ letters) eligible for Parakeet's CTC acoustic word spotter.
    let acousticTerms: [CustomVocabularyTerm]
    private let spellings: [String: String]
    private let pattern: NSRegularExpression?

    init(_ hints: String) {
        var terms: [String: String] = [:]
        var names: [String] = []
        var acousticOrder: [String] = []
        var acousticMap: [String: (text: String, aliases: [String])] = [:]
        let hints = hints.replacingOccurrences(of: "→", with: "->")
        for item in hints.split(separator: ",") {
            let pair = item.components(separatedBy: "->").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard pair.count <= 2, let heard = pair.first, !heard.isEmpty,
                  let name = pair.last, !name.isEmpty else { continue }
            names.append(name)
            if Self.isAcousticCandidate(name) {
                let key = name.lowercased()
                if acousticMap[key] == nil {
                    acousticOrder.append(key)
                    acousticMap[key] = (name, [])
                }
                if pair.count == 2, Self.isAcousticCandidate(heard), heard.lowercased() != key,
                   acousticMap[key]?.aliases.contains(where: { $0.caseInsensitiveCompare(heard) == .orderedSame }) != true {
                    acousticMap[key]?.aliases.append(heard)
                }
            }
            if pair.count == 2 { terms[heard.lowercased()] = name }
            // A model may write a product name such as "GitHub" or "Wi-Fi" as two words or one.
            // Only a capital after the first letter marks a name: "follow-up" and "Follow-up"
            // must not rewrite "follow up".
            guard name.contains(where: \.isUppercase) else { continue }
            let spaced = name.replacingOccurrences(of: #"(\p{Ll})(\p{Lu})"#, with: "$1 $2", options: .regularExpression)
            var variants = [name.lowercased(), spaced.lowercased()]
            if name.contains("-"), name.dropFirst().contains(where: \.isUppercase) {
                variants.append(name.replacingOccurrences(of: "-", with: " ").lowercased())
                let joined = name.replacingOccurrences(of: "-", with: "").lowercased()
                if joined.count >= 4 { variants.append(joined) }
            }
            // Generated spellings must never override an explicit correction.
            for key in variants where terms[key] == nil { terms[key] = name }
        }
        prompt = hints.contains("->") ? names.joined(separator: ", ") : hints.trimmingCharacters(in: .whitespacesAndNewlines)
        acousticTerms = acousticOrder.compactMap { key in
            guard let entry = acousticMap[key] else { return nil }
            return CustomVocabularyTerm(text: entry.text, aliases: entry.aliases.isEmpty ? nil : entry.aliases)
        }
        spellings = terms
        // Longest match first. Escape all input and replace once, so corrections never cascade.
        let alternatives = terms.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        pattern = terms.isEmpty ? nil : try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{M}\p{N}_])(?:"# + alternatives + #")(?![\p{L}\p{M}\p{N}_])"#,
            options: .caseInsensitive
        )
    }

    /// Parakeet's CTC word spotter uses a Latin BPE vocabulary; skip short words and non-Latin scripts.
    private static func isAcousticCandidate(_ text: String) -> Bool {
        var letters = 0
        for scalar in text.unicodeScalars {
            if CharacterSet.letters.contains(scalar) {
                guard (0x0041...0x024F).contains(scalar.value) else { return false }
                letters += 1
            }
        }
        return letters >= 4
    }

    /// Fast pure-Swift pre-filter returning only the tight audio/word windows that contain a word or
    /// multi-word span plausibly similar to an acoustic vocabulary term. Lets Parakeet skip CTC
    /// completely (and avoid loading the CTC model) when no candidate appears, and run CTC on tiny
    /// ~2-4 s slices instead of an entire hour-long recording.
    struct AcousticCandidateWindow: Equatable, Sendable {
        let wordRange: Range<Int>
        let startTime: Double
        let endTime: Double
    }

    func acousticCandidateWindows(
        in words: [ParakeetWordTiming], duration: Double, padSeconds: Double = 1.0, maxWindowSeconds: Double = 14.5
    ) -> [AcousticCandidateWindow] {
        guard !acousticTerms.isEmpty, !words.isEmpty, duration > 0 else { return [] }
        struct Target {
            let normalized: String
            let joined: String
            let wordCount: Int
            let canonicalNormalized: String
        }
        var targets: [Target] = []
        var maxWords = 1
        for term in acousticTerms {
            let canonical = Self.normalizeForSimilarity(term.text)
            guard !canonical.isEmpty else { continue }
            var forms = [term.text]
            if let aliases = term.aliases { forms.append(contentsOf: aliases) }
            for form in forms {
                let norm = Self.normalizeForSimilarity(form)
                guard !norm.isEmpty else { continue }
                let wc = norm.split(separator: " ").count
                maxWords = max(maxWords, wc)
                targets.append(Target(
                    normalized: norm,
                    joined: norm.replacingOccurrences(of: " ", with: ""),
                    wordCount: wc,
                    canonicalNormalized: canonical
                ))
            }
        }
        guard !targets.isEmpty else { return [] }
        let normalizedWords = words.map { Self.normalizeForSimilarity($0.word) }
        let singleWordCanonicals = Set(targets.filter { $0.wordCount == 1 }.map(\.canonicalNormalized))
        let maxSpan = min(maxWords + 1, 4)
        var hits: [Range<Int>] = []
        for i in normalizedWords.indices {
            guard !normalizedWords[i].isEmpty else { continue }
            let limit = min(normalizedWords.count, i + maxSpan)
            for end in (i + 1)...limit {
                let spanWords = normalizedWords[i..<end]
                if spanWords.count > 1 {
                    if spanWords.last?.isEmpty == true { continue }
                    // A span containing an already-exact single-word term is handled literally, not by CTC.
                    if spanWords.contains(where: singleWordCanonicals.contains) { continue }
                }
                let spaced = spanWords.joined(separator: " ")
                let compact = spanWords.joined()
                var matched = false
                for target in targets {
                    guard spanWords.count <= target.wordCount + 1 else { continue }
                    // Exact case-insensitive canonical matches are already handled in 0 ms by literal `apply(to:)`.
                    if spaced == target.canonicalNormalized { continue }
                    if spanWords.count > 1 {
                        let targetParts = target.normalized.split(separator: " ").map(String.init)
                        if Self.boundaryStopwords.contains(spanWords.first ?? ""), targetParts.first != spanWords.first { continue }
                        if Self.boundaryStopwords.contains(spanWords.last ?? ""), targetParts.last != spanWords.last { continue }
                    }
                    if Self.similarity(spaced, target.normalized) >= 0.55
                        || (spanWords.count > 1 && target.wordCount == 1 && Self.similarity(compact, target.joined) >= 0.55) {
                        matched = true
                        break
                    }
                }
                if matched {
                    hits.append(i..<end)
                    break
                }
            }
        }
        guard !hits.isEmpty else { return [] }
        // Build padded time windows and merge nearby hits while keeping each slice inside one 15 s CTC pass.
        var merged: [AcousticCandidateWindow] = []
        for hit in hits {
            let winStart = max(0, words[hit.lowerBound].startTime - padSeconds)
            let winEnd = min(duration, words[hit.upperBound - 1].endTime + padSeconds)
            if let last = merged.indices.last,
               winStart <= merged[last].endTime + 0.5,
               max(merged[last].endTime, winEnd) - merged[last].startTime <= maxWindowSeconds {
                merged[last] = AcousticCandidateWindow(
                    wordRange: merged[last].wordRange.lowerBound..<max(merged[last].wordRange.upperBound, hit.upperBound),
                    startTime: merged[last].startTime,
                    endTime: max(merged[last].endTime, winEnd)
                )
            } else {
                merged.append(AcousticCandidateWindow(wordRange: hit, startTime: winStart, endTime: winEnd))
            }
        }
        // Expand each window's wordRange within [startTime, endTime] for context, keeping windows strictly disjoint.
        var result: [AcousticCandidateWindow] = []
        result.reserveCapacity(merged.count)
        for index in merged.indices {
            let win = merged[index]
            let minLow = result.last?.wordRange.upperBound ?? 0
            let maxHigh = index + 1 < merged.count ? merged[index + 1].wordRange.lowerBound : words.count
            var low = win.wordRange.lowerBound
            while low > minLow, words[low - 1].startTime >= win.startTime { low -= 1 }
            var high = win.wordRange.upperBound
            while high < maxHigh, words[high].endTime <= win.endTime { high += 1 }
            result.append(AcousticCandidateWindow(wordRange: low..<high, startTime: win.startTime, endTime: win.endTime))
        }
        return result
    }

    private static func normalizeForSimilarity(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        let lhs = Array(a.unicodeScalars), rhs = Array(b.unicodeScalars)
        let maxLen = max(lhs.count, rhs.count)
        guard maxLen > 0 else { return 0 }
        // Fast length-difference bound: cannot reach 0.55 if lengths differ by > 45% of maxLen.
        let maxDistance = Int(Double(maxLen) * 0.45)
        if abs(lhs.count - rhs.count) > maxDistance { return 0 }
        var prev = Array(0...rhs.count)
        var curr = [Int](repeating: 0, count: rhs.count + 1)
        for i in 1...lhs.count {
            curr[0] = i
            var rowMin = i
            for j in 1...rhs.count {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                let value = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
                curr[j] = value
                if value < rowMin { rowMin = value }
            }
            if rowMin > maxDistance { return 0 }
            swap(&prev, &curr)
        }
        return 1.0 - Double(prev[rhs.count]) / Double(maxLen)
    }

    /// Group `TokenTiming`s into word-level token index ranges using the exact same word-boundary
    /// rule as FluidAudio's `buildWordTimings(from:)`.
    static func wordTokenRanges(from tokenTimings: [TokenTiming]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var currentWord = ""
        var tokenStart = 0
        var tokenEnd = 0
        func flush() {
            guard !currentWord.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            ranges.append(tokenStart..<tokenEnd)
        }
        for (index, timing) in tokenTimings.enumerated() {
            let token = timing.token
            if token.isEmpty || token == "<blank>" || token == "<pad>" { continue }
            let startsNewWord = token.hasPrefix(" ") || token.hasPrefix("\u{2581}") || currentWord.isEmpty
            if startsNewWord && !currentWord.isEmpty {
                flush()
                currentWord = ""
            }
            if startsNewWord {
                currentWord = token.hasPrefix("\u{2581}") ? String(token.dropFirst()) :
                    token.hasPrefix(" ") ? String(token.dropFirst()) : token
                tokenStart = index
            } else {
                currentWord += token
            }
            tokenEnd = index + 1
        }
        flush()
        return ranges
    }

    /// Apply CTC-approved word-range replacements directly to `WordTiming`s, preserving
    /// surrounding punctuation and exact word timestamps.
    static func applyAcousticReplacements(
        _ candidates: [VocabularyRescorer.CandidateEvidence],
        baseWordCount: Int,
        to words: [WordTiming]
    ) -> [WordTiming] {
        guard baseWordCount == words.count else { return words }
        let applied = candidates
            .filter { $0.legacyOutcome == .applied && !$0.wordRange.isEmpty && $0.wordRange.lowerBound >= 0 && $0.wordRange.upperBound <= words.count }
            .sorted { $0.wordRange.lowerBound > $1.wordRange.lowerBound }
        guard !applied.isEmpty else { return words }
        var result = words
        var lowestTouched = words.count
        for candidate in applied {
            guard candidate.wordRange.upperBound <= lowestTouched else { continue }
            let range = candidate.wordRange
            // Prevent multi-word acoustic spans from swallowing adjacent function words
            // (e.g. "and Clickhouse" -> "ClickHouse" or "through Revenue Cat" -> "RevenueCat").
            if range.count > 1 {
                let canonicalWords = candidate.canonicalTerm
                    .split { !$0.isLetter && !$0.isNumber }
                    .map { $0.lowercased() }
                if range.count > max(1, canonicalWords.count) + 1 { continue }
                let firstEdge = Self.normalizedEdgeWord(result[range.lowerBound].word)
                let lastEdge = Self.normalizedEdgeWord(result[range.upperBound - 1].word)
                if Self.boundaryStopwords.contains(firstEdge), canonicalWords.first != firstEdge { continue }
                if Self.boundaryStopwords.contains(lastEdge), canonicalWords.last != lastEdge { continue }
            }
            let first = result[range.lowerBound]
            let last = result[range.upperBound - 1]
            let leading = first.word.prefix { Self.isWrapperPunctuation($0) }
            let trailing = last.word.reversed().prefix { Self.isWrapperPunctuation($0) }.reversed()
            let replacement = String(leading) + candidate.canonicalTerm + String(trailing)
            result.replaceSubrange(range, with: [WordTiming(word: replacement, startTime: first.startTime, endTime: last.endTime)])
            lowestTouched = range.lowerBound
        }
        return result
    }

    private static let boundaryStopwords: Set<String> = [
        "a", "an", "and", "are", "at", "by", "for", "from", "in", "is",
        "of", "on", "or", "that", "the", "then", "this", "through", "to", "was", "with",
    ]

    private static func normalizedEdgeWord(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
    }

    private static func isWrapperPunctuation(_ character: Character) -> Bool {
        ".,!?;:…\"'“”‘’()[]{}".contains(character)
    }

    func apply(to segments: [TranscriptSegment]) -> [TranscriptSegment] {
        guard let pattern else { return segments }
        var result = segments
        for (index, line) in segments.enumerated() {
            let text = line.text
            let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: text),
                      let spelling = spellings[text[range].lowercased()] else { continue }
                result[index].text.replaceSubrange(range, with: spelling)
                // Text changed, so any pre-vocabulary word array no longer matches `text`.
                result[index].words = nil
            }
        }
        return result
    }
}
