import CoreML
import FluidAudio
import Foundation
import os
import SpeakerKit
import WhisperKit

enum LocalTranscriptionProgress: Sendable {
    case preparingModel
    case downloadingModel(Double)
    case loadingModel
    case transcribing(Double, language: String, pass: Int, total: Int)
    case engineTranscribing(Double?)
}

extension Double {
    var unitClamped: Double? { isFinite ? Swift.min(Swift.max(self, 0), 1) : nil }
}

struct StoredModelInfo: Identifiable, Sendable {
    enum Kind: Sendable {
        case whisper(SpeechModel)
        case parakeet(ParakeetModel)
        case speakerLabels

        init(_ settings: SpeechSettings) {
            self = settings.selectedEngine == .whisper
                ? .whisper(settings.model)
                : .parakeet(settings.selectedParakeetModel)
        }

        func isUsed(by settings: SpeechSettings) -> Bool {
            switch self {
            case .whisper(let model): settings.selectedEngine == .whisper && settings.model == model
            case .parakeet(let model): settings.selectedEngine == .parakeet && settings.selectedParakeetModel == model
            case .speakerLabels: settings.speakerLabels == true
            }
        }
    }

    let title: String
    let kind: Kind
    let url: URL
    let installed: Bool
    let sizeBytes: Int64
    let downloadBytes: Int64
    var existsOnDisk: Bool = false

    var id: String { url.path }
}

actor LocalTranscriber {
    private var whisper: (model: SpeechModel, kit: MeetingWhisperKit)?
    private var parakeet: (model: ParakeetModel, manager: AsrManager)?
    private var speakerKit: SpeakerKit?
    private var activeTranscriptions = 0
    private let downloadBase: URL

    static let defaultDownloadBase = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("BetterMeeting", isDirectory: true)

    init(downloadBase: URL = defaultDownloadBase) {
        self.downloadBase = downloadBase
    }

    static func cachedModelFolder(in downloadBase: URL = defaultDownloadBase, model: SpeechModel = .turbo) -> URL? {
        let folder = whisperDirectory(model, in: downloadBase)
        return hasModelFiles(in: folder) ? folder : nil
    }

    static func cachedParakeetModels(in downloadBase: URL = defaultDownloadBase, model: ParakeetModel = .ultra) -> Bool {
        AsrModels.modelsExist(at: parakeetDirectory(model, in: downloadBase), version: model.asrVersion)
            && (try? Data(contentsOf: parakeetVocabulary(model, in: downloadBase))).map(validParakeetVocabulary) == true
    }

    private static func parakeetVocabulary(_ model: ParakeetModel, in downloadBase: URL) -> URL {
        parakeetDirectory(model, in: downloadBase).appendingPathComponent(ModelNames.ASR.vocabularyFile)
    }

    private static func validParakeetVocabulary(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return false }
        if let tokens = json as? [String] { return !tokens.isEmpty }
        guard let tokens = json as? [String: String], !tokens.isEmpty else { return false }
        return tokens.keys.allSatisfy { Int($0).map { $0 >= 0 } == true }
    }

    /// Only a malformed vocabulary is removed (FluidAudio fetches it again); read failures and cancellation keep the cache.
    func repairParakeetVocabulary(model: ParakeetModel = .ultra) throws {
        try Task.checkCancellation()
        let vocabulary = Self.parakeetVocabulary(model, in: downloadBase)
        guard FileManager.default.fileExists(atPath: vocabulary.path) else { return }
        let data = try Data(contentsOf: vocabulary)
        guard !Self.validParakeetVocabulary(data) else { return }
        try Task.checkCancellation()
        try FileManager.default.removeItem(at: vocabulary)
    }

    private static func whisperDirectory(_ model: SpeechModel, in downloadBase: URL) -> URL {
        downloadBase.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(model.rawValue)")
    }

    private static func parakeetDirectory(_ model: ParakeetModel, in downloadBase: URL) -> URL {
        downloadBase.appendingPathComponent("models/\(model.rawValue)", isDirectory: true)
    }

    private static func hasManifest(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && (values?.fileSize ?? 0) > 0
    }

    /// Each model's weights download after its manifest, so a stopped download can leave a manifest alone.
    static func hasModelFiles(in folder: URL) -> Bool {
        ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { name in
            let compiled = folder.appendingPathComponent("\(name).mlmodelc")
            return hasManifest(compiled.appendingPathComponent("coremldata.bin"))
                && hasManifest(compiled.appendingPathComponent("weights/weight.bin"))
                || hasManifest(folder.appendingPathComponent("\(name).mlpackage/Manifest.json"))
        }
    }

    /// A Hugging Face download keeps unfinished files here, outside the model folder, so it can resume.
    private static func partialDownloads(of folder: URL) -> URL {
        folder.deletingLastPathComponent()
            .appendingPathComponent(".cache/huggingface/download/\(folder.lastPathComponent)", isDirectory: true)
    }

    private static func speakerKitDirectory(in downloadBase: URL) -> URL {
        downloadBase.appendingPathComponent("models/argmaxinc/speakerkit-coreml", isDirectory: true)
    }

    /// Paths must match where SpeakerKit's default pyannote setup loads its compiled bundles.
    static func hasSpeakerModels(in folder: URL) -> Bool {
        [
            (ModelInfo.segmenter(), "SpeakerSegmenter"),
            (ModelInfo.embedder(), "SpeakerEmbedderPreprocessor"),
            (ModelInfo.embedder(), "SpeakerEmbedder"),
            (ModelInfo.plda(), "PldaProjector"),
        ].allSatisfy { info, name in
            hasManifest(info.modelURL(baseURL: folder).appendingPathComponent("\(name).mlmodelc/coremldata.bin"))
        }
    }

    static func storedModels(in downloadBase: URL = defaultDownloadBase, sizes: Bool = true) -> [StoredModelInfo] {
        func info(_ title: String, kind: StoredModelInfo.Kind, url: URL, installed: Bool, downloadBytes: Int64) -> StoredModelInfo {
            StoredModelInfo(
                title: title, kind: kind, url: url, installed: installed,
                sizeBytes: sizes ? sizeOnDisk(of: url) + sizeOnDisk(of: partialDownloads(of: url)) : 0,
                downloadBytes: downloadBytes,
                existsOnDisk: [url, partialDownloads(of: url)].contains { FileManager.default.fileExists(atPath: $0.path) }
            )
        }
        let speakers = speakerKitDirectory(in: downloadBase)
        return SpeechModel.allCases.map { model in
            let url = whisperDirectory(model, in: downloadBase)
            return info("Whisper \(model.label)", kind: .whisper(model), url: url,
                        installed: hasModelFiles(in: url), downloadBytes: model.downloadBytes)
        } + ParakeetModel.allCases.map { model in
            let url = parakeetDirectory(model, in: downloadBase)
            return info("Parakeet \(model.label)", kind: .parakeet(model), url: url,
                        installed: cachedParakeetModels(in: downloadBase, model: model), downloadBytes: model.downloadBytes)
        } + [
            info("Speaker labels", kind: .speakerLabels, url: speakers,
                 installed: hasSpeakerModels(in: speakers), downloadBytes: 11_000_000),
        ]
    }

    static func sizeOnDisk(of folder: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    @discardableResult
    func prepare(
        model: SpeechModel = .turbo,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> MeetingWhisperKit {
        try Task.checkCancellation()
        if let whisper, whisper.model == model { return whisper.kit }
        await unloadLoadedModels()
        try Task.checkCancellation()
        progressHandler(.preparingModel)
        let modelFolder = try await download(model: model) {
            progressHandler(.downloadingModel($0))
        }

        progressHandler(.loadingModel)
        let loaded = try await Self.removingDamagedModel(at: modelFolder) {
            try await MeetingWhisperKit(
                modelFolder: modelFolder.path,
                tokenizerFolder: downloadBase,
                verbose: false,
                prewarm: false,
                load: true,
                download: false
            )
        }
        whisper = (model, loaded)
        try Task.checkCancellation()
        return loaded
    }

    /// Each step re-checks, so a job that starts during an unload keeps the engine it just loaded.
    func unloadIfIdle() async {
        await unloadLoadedModels(onlyIfIdle: true)
    }

    /// The downloader reuses existing files, even when their contents are damaged, so a CoreML load failure removes the folder.
    /// A CoreML error can also be temporary, so the folder goes only when a second load fails too.
    static func removingDamagedModel<T>(at folder: URL, _ load: () async throws -> T) async throws -> T {
        for _ in 0..<2 {
            do {
                return try await load()
            } catch {
                try Task.checkCancellation()
                guard (error as NSError).domain == MLModelErrorDomain else { throw error }
            }
        }
        try FileManager.default.removeItem(at: folder)
        throw WhisperError.modelsUnavailable("Speech model files could not be loaded. Retry to download them again.")
    }

    // Take each engine before awaiting cleanup, so a new job can safely load its own instance.
    private func unloadLoadedModels(onlyIfIdle: Bool = false) async {
        guard !onlyIfIdle || activeTranscriptions == 0 else { return }
        await whisper.take()?.kit.unloadModels()
        guard !onlyIfIdle || activeTranscriptions == 0 else { return }
        await parakeet.take()?.manager.cleanup()
        guard !onlyIfIdle || activeTranscriptions == 0 else { return }
        await speakerKit.take()?.unloadModels()
    }

    func deleteStoredModel(at url: URL) async throws {
        let path = url.standardizedFileURL.path
        func holds(_ folder: URL) -> Bool { folder.standardizedFileURL.path == path }
        if let model = whisper?.model, holds(Self.whisperDirectory(model, in: downloadBase)) {
            await whisper.take()?.kit.unloadModels()
        }
        if let model = parakeet?.model, holds(Self.parakeetDirectory(model, in: downloadBase)) {
            await parakeet.take()?.manager.cleanup()
        }
        if speakerKit != nil, holds(Self.speakerKitDirectory(in: downloadBase)) { await speakerKit.take()?.unloadModels() }
        for folder in [url, Self.partialDownloads(of: url)] where FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    @discardableResult
    func download(model: SpeechModel, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if let cached = Self.cachedModelFolder(in: downloadBase, model: model) { return cached }
        return try await WhisperKit.download(
            variant: model.rawValue,
            downloadBase: downloadBase,
            progressCallback: { update in
                if let fraction = update.fractionCompleted.unitClamped { progress(fraction) }
            }
        )
    }

    func download(_ kind: StoredModelInfo.Kind, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch kind {
        case .whisper(let model):
            try await download(model: model, progress: progress)
        case .parakeet(let model):
            try repairParakeetVocabulary(model: model)
            _ = try await AsrModels.download(
                to: Self.parakeetDirectory(model, in: downloadBase), version: model.asrVersion
            ) { update in
                guard case .downloading = update.phase, let fraction = update.fractionCompleted.unitClamped else { return }
                progress(fraction)
            }
        case .speakerLabels:
            guard !Self.hasSpeakerModels(in: Self.speakerKitDirectory(in: downloadBase)) else { return }
            _ = try await SpeakerKit(PyannoteConfig(downloadBase: downloadBase.path, verbose: false))
        }
    }

    private func prepareSpeakerKit() async throws -> SpeakerKit {
        if let speakerKit { return speakerKit }
        try Task.checkCancellation()
        // Fewer CoreML workers than SpeakerKit's 4 and 8: on a 17-minute sample peak memory fell from 607 MB to 403 MB.
        let kit = try await Self.removingDamagedModel(at: Self.speakerKitDirectory(in: downloadBase)) {
            try await SpeakerKit(PyannoteConfig(
                downloadBase: downloadBase.path, load: true, verbose: false,
                concurrentSegmenterWorkers: 2, concurrentEmbedderWorkers: 4
            ))
        }
        try Task.checkCancellation()
        // Another caller may have finished loading while this one waited.
        if let speakerKit {
            await kit.unloadModels()
            return speakerKit
        }
        speakerKit = kit
        return kit
    }

    func detectSpeakers(
        audio: MeetingAudio, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerLabels.Turn] {
        activeTranscriptions += 1
        defer { activeTranscriptions -= 1 }
        let kit = try await prepareSpeakerKit()
        do {
            return try await SpeakerLabels.detect(audio: audio, kit: kit, progress: progress)
        } catch {
            // A failed run may leave the models in an unknown state; load them fresh next time.
            if !(error is CancellationError), speakerKit === kit { await speakerKit.take()?.unloadModels() }
            throw error
        }
    }

    func prepareParakeet(
        model: ParakeetModel = .ultra,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> AsrManager {
        if let parakeet, parakeet.model == model { return parakeet.manager }
        await unloadLoadedModels()
        try Task.checkCancellation()
        progressHandler(.preparingModel)
        try repairParakeetVocabulary(model: model)
        let folder = Self.parakeetDirectory(model, in: downloadBase)
        let models = try await Self.removingDamagedModel(at: folder) {
            try await AsrModels.downloadAndLoad(
                to: folder,
                version: model.asrVersion,
                progressHandler: { progress in
                    switch progress.phase {
                    case .listing:
                        progressHandler(.preparingModel)
                    case .downloading:
                        guard let fraction = progress.fractionCompleted.unitClamped else { return }
                        progressHandler(.downloadingModel(fraction))
                    case .compiling:
                        progressHandler(.loadingModel)
                    }
                }
            )
        }
        try Task.checkCancellation()
        progressHandler(.loadingModel)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        parakeet = (model, manager)
        try Task.checkCancellation()
        return manager
    }

    func transcribe(
        audioURL: URL,
        audio: MeetingAudio,
        languages: [String],
        hints: String,
        settings: SpeechSettings,
        audioReady: (@Sendable () async throws -> Void)?,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> [TranscriptSegment] {
        activeTranscriptions += 1
        defer { activeTranscriptions -= 1 }
        let vocabulary = TranscriptVocabulary(hints)
        let segments: [TranscriptSegment]
        switch settings.selectedEngine {
        case .parakeet:
            segments = try await transcribeParakeet(
                audio: audio, model: settings.selectedParakeetModel, labelSources: settings.speakerLabels == true,
                progressHandler: progressHandler
            )
        case .whisper:
            segments = try await transcribeWhisperCall(
                audioURL: audioURL, audio: audio, languages: languages, hints: vocabulary.prompt,
                settings: settings, audioReady: audioReady, progressHandler: progressHandler
            )
        }
        try Task.checkCancellation()
        return vocabulary.apply(to: segments)
    }

    private func transcribeWhisperCall(
        audioURL: URL,
        audio: MeetingAudio,
        languages: [String],
        hints: String,
        settings: SpeechSettings,
        audioReady: (@Sendable () async throws -> Void)?,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> [TranscriptSegment] {
        func half(_ index: Int) -> @Sendable (LocalTranscriptionProgress) -> Void {
            { progress in
                if case .transcribing(let fraction, let language, let pass, let total) = progress {
                    progressHandler(.transcribing((Double(index) + fraction) / 2, language: language, pass: pass, total: total))
                } else {
                    progressHandler(progress)
                }
            }
        }
        let labelSources = settings.speakerLabels == true
        // AudioOnlyRecording writes system audio first, then microphone. Decode them independently
        // so simultaneous voices don't mask each other.
        if let tracks = try? await audio.callTracks(), tracks.count == 2 {
            var sources: [(lines: [TranscriptSegment], signal: CallTranscript.Signal)] = []
            let prefixes = ["system_", "mic_"]
            for (index, track) in tracks.enumerated() {
                try Task.checkCancellation()
                guard let samples = try? await track.samples(), !samples.isEmpty else { break }
                let raw = SpeechWindows(samples)
                let lines = try await transcribeWhisperSamples(
                    raw, start: track.start, audioURL: audioURL, cachePrefix: prefixes[index],
                    languages: languages, hints: hints, settings: settings,
                    audioReady: index == 0 ? audioReady : nil, progressHandler: half(index)
                )
                sources.append((lines, CallTranscript.Signal(raw, start: track.start)))
            }
            if sources.count == 2 {
                return CallTranscript.merge(system: sources[0].lines, microphone: sources[1].lines, labelSources: labelSources,
                                            signals: (sources[0].signal, sources[1].signal))
            }
        }
        try Task.checkCancellation()
        let mix = SpeechWindows(try await audio.load())
        if let mic = try? await audio.screenMicrophone(),
           let aligned = CallTranscript.alignedMicrophone(mic, in: mix) {
            let primary = try await transcribeWhisperSamples(
                mix, start: 0, audioURL: audioURL, cachePrefix: "",
                languages: languages, hints: hints, settings: settings,
                audioReady: audioReady, progressHandler: half(0)
            )
            let extra = try await recoverSpeech(after: primary) {
                try await transcribeWhisperSamples(
                    SpeechWindows(aligned.samples), start: aligned.start, audioURL: audioURL, cachePrefix: "mic_",
                    languages: languages, hints: hints, settings: settings,
                    audioReady: nil, progressHandler: half(1)
                )
            }
            return CallTranscript.merge(system: primary, microphone: extra, labelSources: labelSources, alreadyMixed: true)
        }
        return try await transcribeWhisperSamples(
            mix, start: 0, audioURL: audioURL, cachePrefix: "",
            languages: languages, hints: hints, settings: settings,
            audioReady: audioReady, progressHandler: progressHandler
        )
    }

    private func transcribeWhisperSamples(
        _ raw: SpeechWindows,
        start: Double,
        audioURL: URL,
        cachePrefix: String,
        languages: [String],
        hints: String,
        settings: SpeechSettings,
        audioReady: (@Sendable () async throws -> Void)?,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> [TranscriptSegment] {
        var promptTokens: [Int]?
        var chunks: [AudioChunk] = []
        var prepared: SpeechWindows?
        func speech() -> SpeechWindows {
            if let prepared { return prepared }
            let input = raw.samples.contains(where: { $0 != 0 }) ? raw.leveled().speech : SpeechWindows([])
            prepared = input
            return input
        }
        let segments = try await TranscriptionPasses.run(
            audioURL: audioURL, languages: languages, hints: hints, settings: settings,
            cachePrefix: cachePrefix, audioReady: audioReady,
            detectLanguages: {
                let samples = speech().samples
                guard !samples.isEmpty else { return [] }
                let whisper = try await self.prepare(model: settings.model, progressHandler: progressHandler)
                return try await whisper.languageProbabilities(in: samples, candidates: languages)
            },
            progressHandler: progressHandler
        ) { options, report in
            let input = speech()
            guard !input.samples.isEmpty else { return [] }
            let whisper = try await self.prepare(model: settings.model, progressHandler: progressHandler)
            guard let language = options.language else { throw TranscriptionError.invalidLanguages }
            var options = options
            if !hints.isEmpty, promptTokens == nil {
                guard let tokenizer = whisper.tokenizer else { throw WhisperError.tokenizerUnavailable() }
                promptTokens = tokenizer.encode(text: " " + hints)
            }
            options.promptTokens = promptTokens
            report(0)
            try Task.checkCancellation()
            let duration = Double(input.samples.count) / Double(WhisperKit.sampleRate)
            // Chunks decoded in parallel finish out of order; report the furthest point reached.
            let furthest = OSAllocatedUnfairLock(initialState: 0.0)
            whisper.segmentDiscoveryCallback = { segments in
                guard duration > 0, let end = segments.lazy.map(\.end).max() else { return }
                report(furthest.withLock { reached in
                    reached = max(reached, min(max(Double(end) / duration, 0), 0.99))
                    return reached
                })
            }
            defer { whisper.segmentDiscoveryCallback = nil }
            let results = try await whisper.transcribePass(input, options: options, chunks: &chunks)
            try Task.checkCancellation()
            return results.lazy.flatMap(\.segments).compactMap { segment in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                // A decoding window may span a language change. Average this line's tokens,
                // including its timestamps, just as WhisperKit does for the whole window.
                var sum: Float = 0, count = 0
                for (token, probabilities) in zip(segment.tokens, segment.tokenLogProbs) {
                    guard let logP = probabilities[token], logP.isFinite else { continue }
                    sum += logP
                    count += 1
                }
                return ScoredSegment(
                    start: Double(segment.start), end: Double(segment.end), text: text,
                    lang: language, score: segment.avgLogprob, nospeech: segment.noSpeechProb,
                    lineScore: count == 0 ? nil : sum / Float(count)
                )
            }
        }
        guard start > 0 else { return segments }
        return segments.map {
            TranscriptSegment(start: $0.start + start, end: $0.end + start, text: $0.text, language: $0.language)
        }
    }

    private func transcribeParakeet(
        audio: MeetingAudio, model: ParakeetModel, labelSources: Bool,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> [TranscriptSegment] {
        func half(_ index: Int) -> @Sendable (LocalTranscriptionProgress) -> Void {
            { progress in
                if case .engineTranscribing(let fraction) = progress {
                    progressHandler(.engineTranscribing((Double(index) + (fraction ?? 0)) / 2))
                } else {
                    progressHandler(progress)
                }
            }
        }
        // AudioOnlyRecording writes system audio first, then microphone. Decode them in turn
        // so we hold at most one isolated track in addition to the mix used for speaker labels.
        if let tracks = try? await audio.callTracks(), tracks.count == 2 {
            var sources: [(lines: [TranscriptSegment], signal: CallTranscript.Signal)] = []
            for (index, track) in tracks.enumerated() {
                try Task.checkCancellation()
                guard let samples = try? await track.samples(), !samples.isEmpty else { break }
                let input = SpeechWindows(samples)
                let lines = try await transcribeParakeet(input, model: model, start: track.start, progressHandler: half(index))
                sources.append((lines, CallTranscript.Signal(input, start: track.start)))
            }
            if sources.count == 2 {
                return CallTranscript.merge(system: sources[0].lines, microphone: sources[1].lines, labelSources: labelSources,
                                            signals: (sources[0].signal, sources[1].signal))
            }
        }
        // A missing, disabled or unreadable source must not prevent use of the normal mix.
        try Task.checkCancellation()
        let mix = SpeechWindows(try await audio.load())
        if let mic = try? await audio.screenMicrophone(),
           let aligned = CallTranscript.alignedMicrophone(mic, in: mix) {
            // The mix already contains both voices. A rolling decode can join the
            // start of one turn to the end of another, hiding the microphone words.
            let primary = try await transcribeParakeet(mix, model: model, start: 0, separateTurns: true, progressHandler: half(0))
            let extra = try await recoverSpeech(after: primary) {
                try await transcribeParakeet(SpeechWindows(aligned.samples), model: model, start: aligned.start, separateTurns: true,
                                             progressHandler: half(1))
            }
            return CallTranscript.merge(system: primary, microphone: extra, labelSources: labelSources, alreadyMixed: true)
        }
        return try await transcribeParakeet(mix, model: model, start: 0, progressHandler: progressHandler)
    }

    /// An extra attempt must not lose a completed decode. Cancellation still stops the whole job.
    private func recoverSpeech(
        after primary: [TranscriptSegment], _ attempt: () async throws -> [TranscriptSegment]
    ) async throws -> [TranscriptSegment] {
        do {
            return try await attempt()
        } catch {
            try Task.checkCancellation()
            guard !primary.isEmpty, !(error is CancellationError) else { throw error }
            return []
        }
    }

    private func transcribeParakeet(
        _ input: SpeechWindows, model: ParakeetModel, start: Double, separateTurns: Bool = false,
        progressHandler: @escaping @Sendable (LocalTranscriptionProgress) -> Void
    ) async throws -> [TranscriptSegment] {
        try Task.checkCancellation()
        let samples = input.samples
        // FluidAudio rejects audio this short with an error, so a recording stopped at once gets an empty transcript and no model load.
        guard samples.count >= ASRConstants.minimumRequiredSamples(forSampleRate: ASRConfig.default.sampleRate),
              samples.contains(where: { $0 != 0 }) else { return [] }
        let manager = try await prepareParakeet(model: model, progressHandler: progressHandler)
        progressHandler(.engineTranscribing(nil))
        // Catch sustained quiet turns (3+ seconds) without disturbing earlier loud speech.
        let (windows, quiet) = input.leveled(window: 3 * ASRConstants.sampleRate)
        let ranges = windows.ranges(window: ASRConstants.maxModelSamples)
        // Keep the model's rolling context for normal conversation. A quiet turn
        // needing gain uses the leveled input from the start. Language changes
        // also benefit from independent turns.
        func pass(_ sections: [(range: Range<Int>, boost: Bool)], from base: Double, to end: Double) async throws -> [TranscriptSegment] {
            var lines: [TranscriptSegment] = []
            let scale = (end - base) / Double(samples.count)
            for (range, boost) in sections {
                try Task.checkCancellation()
                let source = boost ? windows.samples : samples
                let part = range == source.indices ? source : Array(source[range])
                let offset = start + Double(range.lowerBound) / Double(ASRConstants.sampleRate)
                let decoded = try await decodeParakeet(part, manager: manager, offset: offset) { fraction in
                    let reached = Double(range.lowerBound) + fraction * Double(range.count)
                    progressHandler(.engineTranscribing(base + scale * reached))
                }
                lines.append(contentsOf: decoded)
                progressHandler(.engineTranscribing(base + scale * Double(range.upperBound)))
            }
            return lines
        }
        let turns = ranges.map { (range: $0, boost: true) }
        let continuous = !separateTurns && samples.count > ASRConstants.maxModelSamples
        let primary = continuous ? windows.sections(ranges, quiet: quiet) : turns
        let canSplit = ranges.count > 1 && primary.contains { !$0.boost }
        var segments = try await pass(primary, from: 0, to: canSplit ? 0.6 : 0.95)
        if canSplit && (segments.isEmpty || ParakeetLanguage.containsSwitch(in: segments)) {
            let separated = try await recoverSpeech(after: segments) { try await pass(turns, from: 0.6, to: 0.95) }
            if !separated.isEmpty { segments = separated }
        }
        // The loudest turn can mask the rest of a gap. If we recovered only
        // part of it, try the smaller uncovered interval once. Never repeat a decode.
        var attempted = Set<Range<Int>>()
        for _ in 0..<2 {
            let before = segments.count
            let gaps = windows.gaps(in: segments, offset: start)
            for gap in gaps where attempted.insert(gap).inserted {
                try Task.checkCancellation()
                let offset = start + Double(gap.lowerBound) / Double(ASRConstants.sampleRate)
                let gapAudio = SpeechWindows(Array(windows.samples[gap])).normalizedForRecovery()
                let recovered = try await recoverSpeech(after: segments) {
                    try await decodeParakeet(gapAudio, manager: manager, offset: offset,
                                             recovering: true) { _ in }
                }
                segments.append(contentsOf: recovered)
            }
            if segments.count == before { break }
            segments.sort { $0.start < $1.start }
        }
        progressHandler(.engineTranscribing(1))
        return ParakeetLanguage.tagging(segments)
    }

    private func decodeParakeet(
        _ samples: [Float], manager: AsrManager, offset: Double, recovering: Bool = false,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscriptSegment] {
        // FluidAudio ends its progress stream only for audio over this length.
        let progressTask = samples.count > ASRConstants.maxModelSamples ? Task {
            do {
                for try await fraction in await manager.transcriptionProgressStream {
                    progress(fraction)
                }
            } catch {}
        } : nil
        defer { progressTask?.cancel() }
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        // Parakeet detects the language itself; pinning one garbled English product names in a Russian call.
        let result = try await manager.transcribe(samples, decoderState: &decoderState, language: nil)
        try Task.checkCancellation()
        // A retry adds new text. Require a phrase and confidence above FluidAudio's
        // fallback of 0.5 when token probabilities are missing.
        if recovering, result.confidence <= 0.5 || CallTranscript.words(result.text).count < 2 { return [] }
        let duration = Double(samples.count) / Double(ASRConstants.sampleRate)
        return Self.segments(from: result).compactMap { line in
            let start = max(0, line.start), end = min(duration, line.end)
            guard end > start else { return nil }
            return TranscriptSegment(start: start + offset, end: end + offset, text: line.text, language: nil)
        }
    }

    static func segments(from result: ASRResult) -> [TranscriptSegment] {
        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [] }
            return [TranscriptSegment(start: 0, end: max(result.duration, 0), text: text, language: nil)]
        }
        var segments: [TranscriptSegment] = []
        var start = 0
        for index in words.indices {
            let isLast = index == words.count - 1
            let longEnough = index - start + 1 >= 40
            let sentenceEnd = words[index].word.last.map { ".!?…".contains($0) } == true
            let nextGap = isLast ? 0 : words[index + 1].startTime - words[index].endTime
            guard isLast || longEnough || sentenceEnd || nextGap > 1.0 else { continue }
            var text = words[start...index].lazy.map(\.word).joined(separator: " ")
            for mark in [",", ".", "?", "!", ";", ":", "…"] {
                text = text.replacingOccurrences(of: " \(mark)", with: mark)
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                segments.append(TranscriptSegment(
                    start: words[start].startTime, end: words[index].endTime, text: text, language: nil
                ))
            }
            start = index + 1
        }
        return segments
    }
}
