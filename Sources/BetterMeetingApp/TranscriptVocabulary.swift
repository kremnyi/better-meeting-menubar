import Foundation

/// Keep acoustic hints separate from literal spelling corrections. Reapply the
/// latter after loading a cached pass, without teaching Whisper the wrong name.
struct TranscriptVocabulary {
    let prompt: String
    private let spellings: [String: String]
    private let pattern: NSRegularExpression?

    init(_ hints: String) {
        var terms: [String: String] = [:]
        var names: [String] = []
        let hints = hints.replacingOccurrences(of: "→", with: "->")
        for item in hints.split(separator: ",") {
            let pair = item.components(separatedBy: "->").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard pair.count <= 2, let heard = pair.first, !heard.isEmpty,
                  let name = pair.last, !name.isEmpty else { continue }
            names.append(name)
            if pair.count == 2 { terms[heard.lowercased()] = name }
            let hasUpper = name.contains(where: \.isUppercase)
            let hasHyphen = name.contains("-")
            guard hasUpper || hasHyphen else { continue }
            var variants: [String] = []
            if hasUpper {
                // A model may write a product name such as "GitHub" as two words.
                let spaced = name.replacingOccurrences(of: #"(\p{Ll})(\p{Lu})"#, with: "$1 $2", options: .regularExpression)
                variants += [name.lowercased(), spaced.lowercased()]
            }
            if hasHyphen {
                let spaced = name.replacingOccurrences(of: "-", with: " ").lowercased()
                let joined = name.replacingOccurrences(of: "-", with: "").lowercased()
                variants.append(spaced)
                if joined.count >= 4 { variants.append(joined) }
            }
            // Generated spellings must never override an explicit correction.
            for key in variants where terms[key] == nil { terms[key] = name }
        }
        prompt = hints.contains("->") ? names.joined(separator: ", ") : hints.trimmingCharacters(in: .whitespacesAndNewlines)
        spellings = terms
        // Longest match first. Escape all input and replace once, so corrections never cascade.
        let alternatives = terms.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        pattern = terms.isEmpty ? nil : try? NSRegularExpression(
            pattern: #"(?<![\p{L}\p{M}\p{N}_])(?:"# + alternatives + #")(?![\p{L}\p{M}\p{N}_])"#,
            options: .caseInsensitive
        )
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
            }
        }
        return result
    }
}
