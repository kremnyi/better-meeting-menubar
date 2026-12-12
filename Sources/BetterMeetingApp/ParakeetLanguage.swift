import NaturalLanguage

/// Parakeet v3 returns no per-segment language, so tags come from script and function-word evidence.
/// shortcut: hint, not model output; extend the word lists if other languages need labels.
enum ParakeetLanguage {
    private static let languages = SpeechSettings.parakeetLanguages.map(NLLanguage.init(rawValue:))

    static func tag(_ text: String, recognizer: NLLanguageRecognizer = NLLanguageRecognizer()) -> String? {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" && $0 != "’" }
        if text.unicodeScalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            let ukrainian = score(words, markers: "іїєґ", vocabulary: ukrainianWords)
            // Bulgarian uses "ъ" often ("България"), so only letters Bulgarian lacks mark Russian.
            let russian = score(words, markers: "ыэё", vocabulary: russianWords)
            guard ukrainian != russian else { return nil }
            return ukrainian > russian ? "uk" : "ru"
        }
        guard words.contains(where: { englishWords.contains(String($0)) }) else { return nil }
        // "was", "will", "to", "on" and "is" are also German, Polish, French or Dutch words.
        recognizer.reset()
        recognizer.languageConstraints = languages
        recognizer.processString(text)
        return recognizer.dominantLanguage == .english ? "en" : nil
    }

    static func tagging(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let recognizer = NLLanguageRecognizer()
        return segments.map { segment in
            TranscriptSegment(start: segment.start, end: segment.end, text: segment.text,
                              language: tag(segment.text, recognizer: recognizer))
        }
    }

    private static func score(_ words: [Substring], markers: String, vocabulary: Set<String>) -> Int {
        words.reduce(0) { total, word in
            total + word.count(where: markers.contains) + (vocabulary.contains(String(word)) ? 1 : 0)
        }
    }

    private static let ukrainianWords: Set<String> = [
        "що", "це", "як", "та", "але", "чи", "є", "буде", "треба", "дуже", "також", "можна",
        "щоб", "коли", "тому", "вже", "ще", "під", "від", "хто", "мене", "тобі", "дякую",
        "ласка", "або", "цей", "ця", "ці",
    ]

    private static let russianWords: Set<String> = [
        "что", "это", "как", "но", "или", "есть", "нужно", "очень", "также", "можно", "чтобы",
        "когда", "поэтому", "ещё", "под", "от", "кто", "меня", "тебе", "спасибо", "пожалуйста",
        "будет", "этот", "эта", "эти", "если", "здесь",
    ]

    private static let englishWords: Set<String> = [
        "the", "and", "is", "are", "was", "were", "we", "you", "to", "for", "that", "with",
        "this", "from", "have", "has", "it", "on", "at", "be", "not", "but", "or", "as", "by",
        "i", "our", "your", "they", "he", "she", "will", "can", "should", "would", "about", "into",
    ]
}
