import Foundation
import WhisperKit

struct ScoredSegment: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
    let lang: String
    let score: Float
    let nospeech: Float

    var transcript: TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text, language: lang)
    }
}

struct TranscriptionLanguage: RawRepresentable, Hashable {
    let rawValue: String

    init?(rawValue: String) {
        guard Constants.languageCodes.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    static let defaultCandidates = ["uk", "ru", "en"]
    static let allCases = Constants.languageCodes.compactMap(Self.init(rawValue:))
        .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }

    var label: String {
        (Locale.current.localizedString(forLanguageCode: rawValue) ?? rawValue).capitalized
    }

    static func candidates(from saved: [String]) -> [String] {
        var seen: Set<String> = []
        let unique = saved.filter { Constants.languageCodes.contains($0) && seen.insert($0).inserted }
        return unique.isEmpty ? defaultCandidates : unique
    }
}

enum TranscriptionPasses {
    private static let backend = "WhisperKit-1.1.0-nospeech-3-vad-samples"

    private struct Cache: Codable {
        let model: String
        let backend: String
        let options: Data
        var hints: String? = nil
        let audioSize: Int?
        let audioModified: Date?
        let segments: [ScoredSegment]
    }

    /// The candidates detection chose; detection reads only the audio, so hints and decoding options are not part of the key.
    private struct Detection: Codable {
        let model: String
        let backend: String
        let threshold: Float
        let audioSize: Int?
        let audioModified: Date?
        let candidates: [String]
        let languages: [String]
    }

    static let detectionThreshold: Float = 0.3

    static func run(
        audioURL: URL, languages: [String], hints: String = "",
        settings: SpeechSettings = SpeechSettings(),
        audioReady: (@Sendable () async throws -> Void)? = nil,
        detectLanguages: (() async throws -> [[String: Float]])? = nil,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void,
        transcribe: (DecodingOptions, _ report: @escaping @Sendable (Double) -> Void) async throws -> [ScoredSegment]
    ) async throws -> [TranscriptSegment] {
        try settings.validate()
        guard !languages.isEmpty, languages.allSatisfy(Constants.languageCodes.contains),
              Set(languages).count == languages.count else { throw TranscriptionError.invalidLanguages }
        // A pending export has no cache yet; its passes are keyed on the m4a once it is written.
        var stamp = try audioReady == nil ? AudioStamp(of: audioURL) : nil
        let hints = hints.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let cacheFolder = audioURL.deletingLastPathComponent()
        var passes = languages
        let detectionURL = cacheFolder.appendingPathComponent("pass_languages.json")
        var detected: [String]?
        if languages.count > 1, let detectLanguages {
            // Passes can be cached for a language detection rejected (a single-language run), so the saved choice always decides.
            if let stamp, let data = try? Data(contentsOf: detectionURL),
               let saved = try? JSONDecoder().decode(Detection.self, from: data),
               saved.model == settings.model.rawValue, saved.backend == backend, saved.threshold == detectionThreshold,
               saved.audioSize == stamp.size, saved.audioModified == stamp.modified, saved.candidates == languages,
               !saved.languages.isEmpty, saved.languages == languages.filter(saved.languages.contains) {
                passes = saved.languages
            } else {
                let windows = try await detectLanguages()
                try Task.checkCancellation()
                let found = languages.filter { language in windows.contains { $0[language] ?? 0 >= detectionThreshold } }
                passes = found.isEmpty ? [languages[0]] : found
                detected = passes
            }
        }
        let total = passes.count
        var segments: [ScoredSegment] = []
        for (index, language) in passes.enumerated() {
            try Task.checkCancellation()
            let report: @Sendable (Double) -> Void = { fraction in
                progressHandler(.transcribing(
                    (Double(index) + fraction) / Double(total), language: language, pass: index + 1, total: total
                ))
            }
            let url = cacheFolder.appendingPathComponent("pass_\(language).json")
            let options = settings.decodingOptions(language: language)
            let encoded = try encoder.encode(options)
            if let stamp, let data = try? Data(contentsOf: url),
               let cache = try? JSONDecoder().decode(Cache.self, from: data),
               cache.model == settings.model.rawValue, cache.backend == backend, cache.options == encoded,
               (cache.hints ?? "") == hints, cache.audioSize == stamp.size, cache.audioModified == stamp.modified {
                segments.append(contentsOf: cache.segments)
            } else {
                let pass = try await transcribe(options, report)
                try Task.checkCancellation()
                if stamp == nil, let audioReady {
                    try await audioReady()
                    stamp = try AudioStamp(of: audioURL)
                }
                let cache = Cache(
                    model: settings.model.rawValue, backend: backend,
                    options: encoded, hints: hints.isEmpty ? nil : hints, audioSize: stamp?.size,
                    audioModified: stamp?.modified, segments: pass
                )
                try encoder.encode(cache).write(to: url, options: .atomic)
                segments.append(contentsOf: pass)
            }
            report(1)
        }
        // Saved only after every chosen pass is cached; a failed write costs one more detection, not the transcript.
        if let detected, let stamp {
            try? encoder.encode(Detection(
                model: settings.model.rawValue, backend: backend, threshold: detectionThreshold,
                audioSize: stamp.size, audioModified: stamp.modified, candidates: languages, languages: detected
            )).write(to: detectionURL, options: .atomic)
        }
        let noSpeechThreshold = settings.noSpeechThreshold, logProbThreshold = settings.logProbThreshold
        // One pass has nothing to choose between; merge's cursor rules could drop its short or overlapping lines.
        return (total > 1
            ? merge(segments, noSpeechThreshold: noSpeechThreshold, logProbThreshold: logProbThreshold)
            : withoutSilence(segments, noSpeechThreshold: noSpeechThreshold, logProbThreshold: logProbThreshold)
                .sorted { $0.start < $1.start }
        ).map(\.transcript)
    }

    static func withoutSilence(_ segments: [ScoredSegment], noSpeechThreshold: Float, logProbThreshold: Float) -> [ScoredSegment] {
        segments.filter { !($0.nospeech > noSpeechThreshold && $0.score < logProbThreshold) }
    }

    // Port of GivenFLY/better-meeting merge_passes as in its PR #7 (4b4e1bc); a pass is a language, and the segments are one flat list.
    // A line crossing the cursor must reach past it and be half uncovered, or sentences repeat; one that fails stays in reserve.
    static func merge(
        _ passes: [ScoredSegment],
        noSpeechThreshold: Float = SpeechSettings().noSpeechThreshold,
        logProbThreshold: Float = SpeechSettings().logProbThreshold
    ) -> [ScoredSegment] {
        var segments = withoutSilence(passes, noSpeechThreshold: noSpeechThreshold, logProbThreshold: logProbThreshold)
        segments.sort { $0.start < $1.start }
        guard var cursor = segments.first?.start else { return [] }
        var merged: [ScoredSegment] = []
        // The cursor only moves forward, so the reachable segments form a growing prefix.
        var reached = 0
        var open: [Int] = []
        var seen = Set<String>()
        var following = 0
        while true {
            while reached < segments.count, segments[reached].start <= cursor + 2 {
                open.append(reached)
                reached += 1
            }
            // A line crossing the cursor must reach well past it, or tails repeat; a short line starting after it is kept.
            // Every pick ends past the cursor, so it moves forward and each line is picked at most once.
            open.removeAll { !(segments[$0].end > cursor + 0.2 || (segments[$0].start >= cursor && segments[$0].end > cursor)) }
            var best: ScoredSegment?, reserve: ScoredSegment?
            // Only a language's next line competes; its later lines would otherwise win and skip the next one.
            seen.removeAll(keepingCapacity: true)
            for index in open {
                let segment = segments[index]
                if segment.start < cursor, segment.end - cursor >= 1 { reserve = preferred(reserve, segment) }
                guard !seen.contains(segment.lang),
                      segment.start >= cursor || uncovered(segment, taken: merged) >= (segment.end - segment.start) / 2
                else { continue }
                seen.insert(segment.lang)
                best = preferred(best, segment)
            }
            // A winner 1 s or more past the cursor would leave a gap, so crossing lines compete too.
            if (best?.start ?? .infinity) >= cursor + 1 { best = preferred(reserve, best) }
            while following < segments.count, segments[following].start <= cursor { following += 1 }
            if let best {
                merged.append(best)
                cursor = best.end
            } else if following < segments.count {
                cursor = segments[following].start
            } else {
                break
            }
        }
        return merged
    }

    // Both groups are visited in stable start order, and any competing reserve starts before the delayed winner.
    private static func preferred(_ first: ScoredSegment?, _ second: ScoredSegment?) -> ScoredSegment? {
        guard let first, let second else { return first ?? second }
        return second.score > first.score ? second : first
    }

    // Seconds of the line that no taken line covers; taken lines are in order of end time.
    private static func uncovered(_ segment: ScoredSegment, taken: [ScoredSegment]) -> Double {
        var spans: [(Double, Double)] = []
        for line in taken.reversed() {
            if line.end <= segment.start { break }
            spans.append((max(line.start, segment.start), min(line.end, segment.end)))
        }
        var covered = 0.0, reach = segment.start
        spans.sort(by: <)
        for (from, to) in spans {
            let from = max(from, reach)
            if to > from {
                covered += to - from
                reach = to
            }
        }
        return segment.end - segment.start - covered
    }
}

enum TranscriptionError: LocalizedError {
    case invalidLanguages

    var errorDescription: String? { "Choose at least one supported language, without duplicates." }
}
