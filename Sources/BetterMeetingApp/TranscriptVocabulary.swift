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
