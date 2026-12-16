import NaturalLanguage

/// Parakeet v3 returns no per-segment language, so tags come from script and function-word evidence.
/// shortcut: hint, not model output; extend the word lists if other languages need labels.
enum ParakeetLanguage {
    private static let languages = SpeechSettings.parakeetLanguages.map(NLLanguage.init(rawValue:))

    static func tag(_ text: String, recognizer: NLLanguageRecognizer = NLLanguageRecognizer()) -> String? {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" && $0 != "’" }
        if text.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            var balance = 0
            for word in words {
                if ukrainianWords.contains(word) { balance += 1 }
                if russianWords.contains(word) { balance -= 1 }
                for letter in word { balance += markers[letter] ?? 0 }
            }
            guard balance != 0 else { return nil }
            return balance > 0 ? "uk" : "ru"
        }
        guard words.contains(where: englishWords.contains) else { return nil }
        // "was", "will", "to", "on" and "is" are also German, Polish, French or Dutch words.
        recognizer.reset()
        recognizer.languageConstraints = languages
        recognizer.processString(text)
        return recognizer.dominantLanguage == .english ? "en" : nil
    }

    /// NaturalLanguage has no Slovenian, Estonian, Latvian, Lithuanian or Maltese. It labels their
    /// lines as a neighbour, confidently but not always the same one, so a guess of one of these
    /// counts as one shared language. The list comes from probing meeting sentences in those five.
    /// shortcut: a switch between two of them (Polish and Czech, say) is found only when `tag`
    /// or the Greek script also names a language.
    private static let neighbours: Set<String> = ["cs", "sk", "hr", "pl", "fi", "hu", "nl", "sv"]

    /// Turn-splitting also runs on switches beyond Ukrainian, Russian and English.
    static func containsSwitch(in segments: [TranscriptSegment]) -> Bool {
        let recognizer = NLLanguageRecognizer()
        var seen = Set<String>()
        for segment in segments {
            let text = segment.text
            guard let language = tag(text, recognizer: recognizer) ?? greek(text)
                ?? guess(text, recognizer: recognizer).map({ neighbours.contains($0) ? "neighbour" : $0 }) else { continue }
            seen.insert(language)
            if seen.count > 1 { return true }
        }
        return false
    }

    private static func greek(_ text: String) -> String? {
        text.unicodeScalars.contains(where: { (0x0370...0x03FF).contains($0.value) }) ? "el" : nil
    }

    /// Any of Parakeet's 25 languages, when NaturalLanguage is confident.
    private static func guess(_ text: String, recognizer: NLLanguageRecognizer) -> String? {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" && $0 != "’" }
        guard words.count >= 4 else { return nil }
        recognizer.reset()
        recognizer.languageConstraints = languages
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= 0.8, SpeechSettings.parakeetLanguages.contains(language.rawValue) else { return nil }
        return language.rawValue
    }

    static func tagging(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let recognizer = NLLanguageRecognizer()
        return segments.map { segment in
            TranscriptSegment(start: segment.start, end: segment.end, text: segment.text,
                              language: tag(segment.text, recognizer: recognizer),
                              speaker: segment.speaker, you: segment.you, source: segment.source,
                              words: segment.words)
        }
    }

    // Bulgarian uses "ъ" often ("България"), so only letters Bulgarian lacks mark Russian.
    private static let markers: [Character: Int] = ["і": 1, "ї": 1, "є": 1, "ґ": 1, "ы": -1, "э": -1, "ё": -1]

    private static let ukrainianWords: Set<Substring> = [
        "що", "це", "як", "та", "але", "чи", "є", "буде", "треба", "дуже", "також", "можна",
        "щоб", "коли", "тому", "вже", "ще", "під", "від", "хто", "мене", "тобі", "дякую",
        "ласка", "або", "цей", "ця", "ці",
    ]

    private static let russianWords: Set<Substring> = [
        "что", "это", "как", "но", "или", "есть", "нужно", "очень", "также", "можно", "чтобы",
        "когда", "поэтому", "ещё", "под", "от", "кто", "меня", "тебе", "спасибо", "пожалуйста",
        "будет", "этот", "эта", "эти", "если", "здесь",
    ]

    private static let englishWords: Set<Substring> = [
        "the", "and", "is", "are", "was", "were", "we", "you", "to", "for", "that", "with",
        "this", "from", "have", "has", "it", "on", "at", "be", "not", "but", "or", "as", "by",
        "i", "our", "your", "they", "he", "she", "will", "can", "should", "would", "about", "into",
    ]
}
