import Foundation
import NaturalLanguage

enum MeetingTitle {
    static func suggestInBackground(from text: String) async -> String? {
        let tagging = Task.detached(priority: .utility) { suggest(from: text) }
        return await withTaskCancellationHandler {
            await tagging.value
        } onCancel: {
            tagging.cancel()
        }
    }

    private typealias Word = (text: String, key: String, lemma: String, tag: NLTag?, range: Range<String.Index>)

    static func suggest(from text: String) -> String? {
        guard !Task.isCancelled, text.contains(where: { !$0.isWhitespace }) else { return nil }
        let tagger = NLTagger(tagSchemes: [.nameTypeOrLexicalClass, .lemma, .tokenType])
        tagger.string = text
        guard let language = tagger.dominantLanguage else { return nil }
        let tagged = NLTagger.availableTagSchemes(for: .word, language: language).contains(.nameTypeOrLexicalClass)
        var words: [Word] = []
        var options: NLTagger.Options = [.omitWhitespace, .omitPunctuation, .omitOther]
        if tagged { options.insert(.joinNames) }
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex, unit: .word, scheme: tagged ? .nameTypeOrLexicalClass : .tokenType,
            options: options
        ) { tag, range in
            // Over about 100k characters in one paragraph the tagger can return overlapping words, such as "sai" then "said".
            if let last = words.last, range.lowerBound < last.range.upperBound { return !Task.isCancelled }
            let word = String(text[range])
            let key = tagged ? word.lowercased() : stem(word)
            var lemma = key
            if tagged, tag == .noun || tag == .adjective,
               let value = tagger.tag(at: range.lowerBound, unit: .word, scheme: .lemma).0?.rawValue, !value.isEmpty {
                lemma = value.lowercased()
            }
            words.append((word, key, lemma, tag, range))
            return !Task.isCancelled
        }
        guard !Task.isCancelled else { return nil }

        func insideSentence(_ word: Word) -> Bool {
            let sentence = tagger.tokenRange(for: word.range, unit: .sentence)
            return text[sentence.lowerBound..<word.range.lowerBound].contains(where: \.isLetter)
        }

        var nameKeys: Set<String> = []
        var productKeys: Set<String> = []
        if tagged {
            nameKeys = Set(words.lazy.filter { $0.tag == .personalName || $0.tag == .organizationName }.map(\.key))
            // shortcut: infer products from recurring capitalized nouns until NaturalLanguage offers a product tag.
            let products = Dictionary(grouping: words.lazy.filter {
                $0.tag == .noun && !ignored.contains($0.lemma)
                    && $0.text.contains(where: \.isUppercase) && $0.text != $0.text.uppercased()
            }, by: \.key)
            for (key, mentions) in products where mentions.count >= 2 {
                guard !Task.isCancelled else { return nil }
                if mentions.contains(where: { $0.text.dropFirst().contains(where: \.isUppercase) || insideSentence($0) }) {
                    productKeys.insert(key)
                }
            }
        } else {
            // In languages without lexical tags, require a capital inside a sentence at least once.
            for word in words where word.text.contains(where: \.isUppercase) {
                guard !Task.isCancelled else { return nil }
                if insideSentence(word) { nameKeys.insert(word.key) }
            }
        }

        let subjectKeys = nameKeys.isEmpty ? productKeys : nameKeys
        let excludedNames = nameKeys.union(productKeys)
        func canStartTopic(_ word: Word) -> Bool {
            guard !excludedNames.contains(word.key) else { return false }
            if tagged { return (word.tag == .noun || word.tag == .adjective) && !ignored.contains(word.lemma) }
            return !untaggedIgnored.contains(word.key) && word.key.allSatisfy { $0.isLetter || $0 == "'" }
                && word.key.count(where: \.isLetter) >= 4
        }

        var names: [String: (text: String, count: Int, index: Int)] = [:]
        var topics: [String: (text: String, count: Int, length: Int, index: Int)] = [:]
        var previous: Word?
        for (index, word) in words.enumerated() {
            if subjectKeys.contains(word.key), tagged || (word.text.first?.isUppercase == true
                && word.text != word.text.uppercased() && !untaggedIgnored.contains(word.key)) {
                names[word.key, default: (word.text, 0, index)].count += 1
            }
            guard canStartTopic(word) else { previous = nil; continue }
            defer { previous = word }
            guard !tagged || word.tag == .noun else { continue }
            topics[word.lemma, default: (word.text, 0, 1, index)].count += 1
            guard let previous else { continue }
            let gap = text[previous.range.upperBound..<word.range.lowerBound]
            if !gap.isEmpty, gap.allSatisfy({ $0 == " " || $0 == "\t" }) {
                let phrase = "\(previous.lemma) \(word.lemma)"
                topics[phrase, default: ("\(previous.text) \(word.text)", 0, 2, index - 1)].count += 1
            }
        }

        let name = names.values.lazy.filter { tagged || $0.count >= 2 }.min {
            $0.count != $1.count ? $0.count > $1.count : $0.index < $1.index
        }
        let topic = topics.values.lazy.filter { $0.count >= 2 }.min {
            let leftScore = $0.count * $0.length
            let rightScore = $1.count * $1.length
            if leftScore != rightScore { return leftScore > rightScore }
            if $0.length != $1.length { return $0.length > $1.length }
            return $0.index < $1.index
        }
        guard let name, let topic else { return nil }
        // `capitalized` lowercases the rest of each word, so "API" became "Api"; words with capitals keep them.
        let topicTitle = topic.text.split(separator: " ").map { word in
            word.contains(where: \.isUppercase) ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
        return MeetingArtifacts.sanitizedTitle("\(name.text) — \(topicTitle)")
    }

    private static func stem(_ word: String) -> String {
        var stem = word.lowercased()
        if stem.contains("’") || stem.contains("ʼ") {
            stem = stem.replacingOccurrences(of: "[’ʼ]", with: "'", options: .regularExpression)
        }
        guard stem.count >= 6 else { return stem }
        for _ in 0..<2 where "аеєиіїоуюяьйыэёaeiouy".contains(stem.last!) { stem.removeLast() }
        return stem
    }

    private static let ignored: Set<String> = [
        "thing", "stuff", "meeting", "call", "topic", "time", "today", "tomorrow", "yesterday",
        "day", "week", "month", "year", "monday", "tuesday", "wednesday", "thursday", "friday",
        "saturday", "sunday", "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december",
    ]

    /// Compared by stem; forms the stem does not join are listed separately.
    private static let untaggedIgnored = Set((Array(ignored) + """
        зустріч дзвінок дзвінка мітинг тема теми тему темі часу сьогодні завтра вчора учора день днів
        тиждень тижня тижні тижнів місяць місяців року роки років наступного наступний наступному минулого
        минулий минулому понеділок понеділка вівторок вівторка середа четвер четверга п'ятниця субота неділя
        січень січня лютий лютого березень березня квітень квітня травень травня червень червня липень липня
        серпень серпня вересень вересня жовтень жовтня листопад грудень грудня
        будь ласка наприклад тобто також зараз потім просто давайте давай можна треба можемо потрібно якщо
        коли тоді тому чому дуже буде було були була будемо може можу мене мені тебе тобі його йому вона вони
        цього цьому цієї який якої якого якому яких тільки більше щось типу значить звичайно звісно можливо
        добре окей дякую думаю знаю дивись слухай взагалі коротше напевно мабуть через після перед навіть
        інший інша інше інші такий така таке такі саме немає нема робити зробити всіх всім усіх
        встреча созвон звонок звонка темы время времени сегодня вчера дней неделя месяц месяцев года году
        следующий следующего прошлый прошлого понедельник вторник среда среду четверг пятница суббота
        воскресенье январь февраль март марта апрель июнь июня июль июля август сентябрь октябрь ноябрь декабрь
        пожалуйста например также тоже сейчас потом можно нужно надо можем если когда тогда потому почему
        очень будет будем могу меня тебя него этот этого этой этом этих который которых только больше значит
        конечно хорошо ладно спасибо смотри слушай вообще короче наверное даже другой такой такая такое такие
        есть нету делать сделать
        """.split(whereSeparator: \.isWhitespace).map(String.init)).map(stem))
}
