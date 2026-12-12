import CoreML
import Foundation
import os
import WhisperKit

final class MeetingWhisperKit: WhisperKit {
    /// Bound per call, so a pass never sees another pass's failure on the shared instance.
    @TaskLocal private static var chunkFailure: OSAllocatedUnfairLock<(any Error)?>?

    /// WhisperKit 1.1.1 only logs a failed VAD chunk and returns the rest; fail the pass instead of saving a gap.
    override func transcribe(
        audioArray: [Float], decodeOptions: DecodingOptions? = nil,
        callback: TranscriptionCallback? = nil, segmentCallback: SegmentDiscoveryCallback? = nil
    ) async throws -> [TranscriptionResult] {
        let failure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        let results = try await Self.$chunkFailure.withValue(failure) {
            try await super.transcribe(
                audioArray: audioArray, decodeOptions: decodeOptions, callback: callback, segmentCallback: segmentCallback
            )
        }
        if let error = failure.withLock({ $0 }) { throw error }
        return results
    }

    override func transcribeWithOptions(
        audioArrays: [[Float]], decodeOptionsArray: [DecodingOptions?] = [nil],
        seekOffsets: [Int]? = nil, callback: TranscriptionCallback? = nil
    ) async -> [Result<[TranscriptionResult], any Error>] {
        let results = await super.transcribeWithOptions(
            audioArrays: audioArrays, decodeOptionsArray: decodeOptionsArray, seekOffsets: seekOffsets, callback: callback
        )
        // Cancellation is checked by the caller; any other chunk error is kept.
        for case .failure(let error) in results where !(error is CancellationError) {
            Self.chunkFailure?.withLock { $0 = $0 ?? error }
            break
        }
        return results
    }

    override func setupTranscribeTask(
        currentTimings: TranscriptionTimings, progress: Progress,
        audioProcessor: any AudioProcessing, audioEncoder: any AudioEncoding,
        featureExtractor: any FeatureExtracting, segmentSeeker: any SegmentSeeking,
        textDecoder: any TextDecoding, tokenizer: any WhisperTokenizer
    ) -> TranscribeTask {
        super.setupTranscribeTask(
            currentTimings: currentTimings, progress: progress,
            audioProcessor: audioProcessor, audioEncoder: audioEncoder,
            featureExtractor: featureExtractor, segmentSeeker: segmentSeeker,
            textDecoder: SpeechProbabilityDecoder(base: textDecoder), tokenizer: tokenizer
        )
    }
}

extension WhisperKit {
    /// At most `limit` windows, more for long audio so a language spoken for ten minutes still gets a window (spacing about five minutes).
    static func languageWindowCount(samples: Int, limit: Int) -> Int {
        let length = Constants.defaultWindowSamples
        return min(max(limit, samples / (length * 10)), (samples + length - 1) / length)
    }

    /// Whisper names a language even for silence, so mostly silent windows are skipped unless all are.
    func languageProbabilities(in samples: [Float], candidates: [String], limit: Int = 12) async throws -> [[String: Float]] {
        let length = Constants.defaultWindowSamples
        let count = Self.languageWindowCount(samples: samples.count, limit: limit)
        let windows = (0..<count).lazy.map { index in
            let start = count > 1 ? index * (samples.count - length) / (count - 1) : 0
            return Array(samples[start..<min(start + length, samples.count)])
        }
        let detector = voiceActivityDetector ?? EnergyVAD()
        var remaining = Set(candidates)
        var probabilities: [[String: Float]] = []
        // Keep only one 30-second window in memory. Use every window if none contains at least 10% speech.
        for includeSilence in [false, true] {
            for window in windows {
                try Task.checkCancellation()
                if !includeSilence {
                    let activity = detector.voiceActivity(in: window)
                    guard activity.count(where: { $0 }) * 10 >= activity.count else { continue }
                }
                // Once every candidate has qualified, no later window can change the chosen passes.
                let scores = try await detectLangauge(audioArray: window).langProbs.mapValues { exp($0) }
                probabilities.append(scores)
                for (language, score) in scores where score >= TranscriptionPasses.detectionThreshold {
                    remaining.remove(language)
                }
                if remaining.isEmpty { return probabilities }
            }
            if !probabilities.isEmpty { break }
        }
        return probabilities
    }
}

// WhisperKit 1.1.1 still hardcodes noSpeechProb to zero, so read the SOT logits as OpenAI Whisper does. Remove when WhisperKit supplies it.
final class SpeechProbabilityDecoder: TextDecoding {
    private var base: any TextDecoding
    init(base: any TextDecoding) { self.base = base }

    var tokenizer: (any WhisperTokenizer)? {
        get { base.tokenizer }
        set { base.tokenizer = newValue }
    }
    var isModelMultilingual: Bool {
        get { base.isModelMultilingual }
        set { base.isModelMultilingual = newValue }
    }
    var logitsFilters: [any LogitsFiltering]? {
        get { base.logitsFilters }
        set { base.logitsFilters = newValue }
    }
    var supportsWordTimestamps: Bool { base.supportsWordTimestamps }
    var logitsSize: Int? { base.logitsSize }
    var kvCacheEmbedDim: Int? { base.kvCacheEmbedDim }
    var kvCacheMaxSequenceLength: Int? { base.kvCacheMaxSequenceLength }
    var windowSize: Int? { base.windowSize }
    var embedSize: Int? { base.embedSize }

    func predictLogits(_ inputs: any TextDecoderInputType) async throws -> (any TextDecoderOutputType)? {
        try await base.predictLogits(inputs)
    }

    func detectLanguage(
        from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType,
        sampler tokenSampler: any TokenSampling, options: DecodingOptions, temperature: FloatType
    ) async throws -> DecodingResult {
        try await base.detectLanguage(
            from: encoderOutput, using: decoderInputs, sampler: tokenSampler,
            options: options, temperature: temperature
        )
    }

    func decodeText(
        from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType,
        sampler tokenSampler: any TokenSampling, options: DecodingOptions,
        callback: TranscriptionCallback?
    ) async throws -> DecodingResult {
        guard let tokenizer, let inputs = decoderInputs as? DecodingInputs,
              let audio = encoderOutput as? MLMultiArray else {
            throw WhisperError.prepareDecoderInputsFailed("Missing inputs for speech detection")
        }
        inputs.inputIds[0] = NSNumber(value: tokenizer.specialTokens.startOfTranscriptToken)
        inputs.cacheLength[0] = 0
        let prediction = try await base.predictLogits(TextDecoderMLMultiArrayInputType(
            inputIds: inputs.inputIds, cacheLength: inputs.cacheLength,
            keyCache: inputs.keyCache, valueCache: inputs.valueCache,
            kvCacheUpdateMask: inputs.kvCacheUpdateMask, encoderOutputEmbeds: audio,
            decoderKeyPaddingMask: inputs.decoderKeyPaddingMask
        )) as? TextDecoderMLMultiArrayOutputType
        guard let logits = prediction?.logits else {
            throw WhisperError.decodingLogitsFailed("Missing logits for speech detection")
        }
        // HF tokenizers use either spelling; unknown tokens may resolve to end-of-text.
        guard let noSpeechToken = ["<|nospeech|>", "<|nocaptions|>"].compactMap({ name -> Int? in
            guard let id = tokenizer.convertTokenToId(name), tokenizer.convertIdToToken(id) == name else { return nil }
            return id
        }).first else { throw WhisperError.tokenizerUnavailable("Missing no-speech token") }
        let noSpeech = try Self.probability(of: noSpeechToken, in: logits)
        var result = try await base.decodeText(
            from: encoderOutput, using: decoderInputs, sampler: tokenSampler,
            options: options, callback: callback
        )
        result.noSpeechProb = noSpeech
        // WhisperKit calls a window silent on no-speech alone; OpenAI Whisper also needs low confidence, so a confident repeat is retried.
        let silent = noSpeech > (options.noSpeechThreshold ?? 1) && result.avgLogProb < (options.logProbThreshold ?? -.infinity)
        result.fallback = DecodingFallback(
            options: options,
            isFirstTokenLogProbTooLow: result.fallback?.fallbackReason == "firstTokenLogProbThreshold",
            noSpeechProb: silent ? noSpeech : 0, compressionRatio: result.compressionRatio, avgLogProb: result.avgLogProb
        )
        return result
    }

    /// Same order of operations as the Double path, so both paths give the same value.
    static func probability(of token: Int, in logits: MLMultiArray) throws -> Float {
        let count = logits.count
        guard (0..<count).contains(token) else {
            throw WhisperError.tokenizerUnavailable("No-speech token is outside the model vocabulary")
        }
        func probability<Values: RandomAccessCollection>(_ values: Values) -> Float
            where Values.Element == Double, Values.Index == Int {
            let maximum = values.max() ?? 0
            let denominator = values.reduce(0.0) { $0 + exp($1 - maximum) }
            return Float(exp(values[token] - maximum) / denominator)
        }
        // Avoid allocating an array of doubles per window. Strided outputs still need Core ML indexing.
        if logits.shape.last?.intValue == count, logits.strides.last?.intValue == 1 {
            switch logits.dataType {
            case .float16: return logits.withUnsafeBufferPointer(ofType: Float16.self) { probability($0.prefix(count).lazy.map(Double.init)) }
            case .float32: return logits.withUnsafeBufferPointer(ofType: Float.self) { probability($0.prefix(count).lazy.map(Double.init)) }
            default: break
            }
        }
        return probability((0..<count).map { logits[$0].doubleValue })
    }
}
