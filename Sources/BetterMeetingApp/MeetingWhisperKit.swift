import CoreML
import Foundation
import WhisperKit

final class MeetingWhisperKit: WhisperKit {
    /// The caller owns the chunks for one recording. Language and prompt changes don't change its VAD cuts.
    func transcribePass(
        _ speech: SpeechWindows, options: DecodingOptions, chunks: inout [AudioChunk]
    ) async throws -> [TranscriptionResult] {
        let audioArray = speech.samples
        let window = featureExtractor.windowSamples ?? Constants.defaultWindowSamples
        guard options.chunkingStrategy == .vad else {
            return try await transcribe(audioArray: audioArray, decodeOptions: options)
        }
        // Model windows are zero-padded. Never let a timestamp from the padded
        // part hide real speech in the next chunk when merging language passes.
        func trim(_ results: [TranscriptionResult], offset: Int, count: Int) {
            let rate = Float(WhisperKit.sampleRate)
            for result in results {
                var previous: TranscriptionSegment?
                result.segments = result.segments.compactMap { segment in
                    guard segment.start.isFinite, segment.end.isFinite else { return nil }
                    var line = segment
                    line.start = max(0, line.start)
                    line.end = min(Float(count) / rate, line.end)
                    guard line.end > line.start,
                          speech.hasSpeech(from: offset + Int(line.start * rate),
                                           to: offset + Int(line.end * rate)) else { return nil }
                    // A seek can land inside the preceding word. Discard only
                    // a short, contiguous suffix, never a repeated whole word.
                    if let previous, line.seek > previous.seek, abs(line.start - previous.end) < 0.02,
                       line.end - line.start < 0.5 {
                        let words = CallTranscript.words(line.text)
                        if words.count == 1, let tail = words.first, tail.count >= 3,
                           let word = CallTranscript.words(previous.text).last,
                           word.count > tail.count, word.hasSuffix(tail) { return nil }
                    }
                    previous = line
                    return line
                }
            }
        }
        let chunker = VADAudioChunker(
            windowPadding: 0,
            vad: voiceActivityDetector ?? EnergyVAD(energyThreshold: speech.vadThreshold)
        )
        if chunks.isEmpty {
            // Whisper fixes the language for the full chunk. A short turn is
            // enough to change it, so allow a cut after a 400 ms pause.
            let ranges = speech.ranges(minimumSeconds: 2, pauseFrames: 20)
            if ranges.count == 1, audioArray.count <= window {
                let results = try await transcribe(audioArray: audioArray, decodeOptions: options)
                trim(results, offset: 0, count: audioArray.count)
                return results
            }
            for range in ranges {
                try Task.checkCancellation()
                let part = range == audioArray.indices ? audioArray : Array(audioArray[range])
                let cuts = try await chunker.chunkAll(audioArray: part, maxChunkLength: window, decodeOptions: options)
                for cut in cuts {
                    let offset = range.lowerBound + cut.seekOffsetIndex
                    // trim() would drop every line from room tone alone, so don't pay to decode it.
                    guard speech.hasSound(from: offset, to: offset + cut.audioSamples.count) else { continue }
                    chunks.append(AudioChunk(seekOffsetIndex: offset, audioSamples: cut.audioSamples))
                }
            }
            guard !chunks.isEmpty else { return [] }
        }
        try Task.checkCancellation()
        progress.totalUnitCount = max(progress.totalUnitCount, Int64(chunks.count))
        var options = options
        options.clipTimestamps = []
        let results = await transcribeWithOptions(
            audioArrays: chunks.map(\.audioSamples), decodeOptionsArray: Array(repeating: options, count: chunks.count),
            seekOffsets: chunks.map(\.seekOffsetIndex))
        // WhisperKit 1.1.1 only logs a failed chunk when joining. Fail the pass before it can save a gap.
        try Task.checkCancellation()
        guard results.count == chunks.count else {
            throw WhisperError.audioProcessingFailed("Missing recognition results for part of the recording")
        }
        for (result, chunk) in zip(results, chunks) {
            trim(try result.get(), offset: chunk.seekOffsetIndex, count: chunk.audioSamples.count)
        }
        return chunker.updateSeekOffsetsForResults(chunkedResults: results, audioChunks: chunks)
    }

    override func setupTranscribeTask(
        currentTimings: TranscriptionTimings, progress: Progress,
        audioProcessor: any AudioProcessing, audioEncoder: any AudioEncoding,
        featureExtractor: any FeatureExtracting, segmentSeeker: any SegmentSeeking,
        textDecoder: any TextDecoding, tokenizer: any WhisperTokenizer
    ) -> TranscribeTask {
        let decoder = SpeechProbabilityDecoder(base: textDecoder)
        return MeetingTranscribeTask(
            currentTimings: currentTimings, progress: progress,
            audioProcessor: audioProcessor, audioEncoder: audioEncoder,
            featureExtractor: featureExtractor, segmentSeeker: segmentSeeker,
            speechDecoder: decoder, tokenizer: tokenizer
        )
    }
}

final class MeetingTranscriptionResult: TranscriptionResult, @unchecked Sendable {
    let segmentLanguageProbs: [Int: Float]

    init(
        text: String, segments: [TranscriptionSegment], language: String, timings: TranscriptionTimings,
        segmentLanguageProbs: [Int: Float]
    ) {
        self.segmentLanguageProbs = segmentLanguageProbs
        super.init(text: text, segments: segments, language: language, timings: timings)
    }

    required init(from decoder: Decoder) throws {
        segmentLanguageProbs = [:]
        try super.init(from: decoder)
    }
}

/// Carries each window's SOT acoustic language probability alongside its segments without shared state across chunks.
private final class MeetingTranscribeTask: TranscribeTask {
    private let speechDecoder: SpeechProbabilityDecoder
    private var segmentLanguageProbs: [Int: Float] = [:]

    init(
        currentTimings: TranscriptionTimings, progress: Progress?,
        audioProcessor: (any AudioProcessing)? = nil, audioEncoder: any AudioEncoding,
        featureExtractor: any FeatureExtracting, segmentSeeker: any SegmentSeeking,
        speechDecoder: SpeechProbabilityDecoder, tokenizer: any WhisperTokenizer
    ) {
        self.speechDecoder = speechDecoder
        super.init(
            currentTimings: currentTimings, progress: progress,
            audioProcessor: audioProcessor, audioEncoder: audioEncoder,
            featureExtractor: featureExtractor, segmentSeeker: segmentSeeker,
            textDecoder: speechDecoder, tokenizer: tokenizer
        )
    }

    override func windowPostProcess(
        seek: Int, segmentSize: Int, originalSegments: [TranscriptionSegment]
    ) async -> [TranscriptionSegment] {
        if let probability = speechDecoder.lastLanguageProb {
            for segment in originalSegments {
                segmentLanguageProbs[segment.id] = probability
            }
        }
        return originalSegments
    }

    override func finalizeTranscriptionResult(
        tokens: [Int], segments allSegments: [TranscriptionSegment],
        language detectedLanguage: String?, timings: TranscriptionTimings
    ) -> TranscriptionResult {
        let base = super.finalizeTranscriptionResult(
            tokens: tokens, segments: allSegments, language: detectedLanguage, timings: timings
        )
        return MeetingTranscriptionResult(
            text: base.text, segments: base.segments, language: base.language,
            timings: base.timings, segmentLanguageProbs: segmentLanguageProbs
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
        // Keep the full-window vote for continuous speech. Shorter probes also give
        // brief language changes a chance to qualify, even on a sub-30-second clip.
        let count = Self.languageWindowCount(samples: samples.count, limit: limit)
        var windows: [Range<Int>] = []
        var seenRanges = Set<Range<Int>>()
        func appendWindow(_ range: Range<Int>) {
            guard !range.isEmpty, seenRanges.insert(range).inserted else { return }
            windows.append(range)
        }
        for length in [Constants.defaultWindowSamples, 8 * WhisperKit.sampleRate] {
            let n = max(count, min(limit, (samples.count + length - 1) / length))
            for index in 0..<n {
                let start = n > 1 ? index * (samples.count - length) / (n - 1) : 0
                appendWindow(start..<min(start + length, samples.count))
            }
        }
        // Also probe pause-delimited turns so brief switches between fixed stride points qualify.
        let probeLength = 8 * WhisperKit.sampleRate
        let turns = SpeechWindows(samples).ranges(minimumSeconds: 2, pauseFrames: 20)
        if turns.count > 1 {
            let maxTurnProbes = min(turns.count, 8)
            for index in 0..<maxTurnProbes {
                let turn = turns[index * turns.count / maxTurnProbes]
                let end = min(turn.upperBound, turn.lowerBound + probeLength)
                appendWindow(turn.lowerBound..<end)
            }
        }
        // Detection must include quieter voices than the normal chunker's pause threshold.
        let detector = voiceActivityDetector ?? EnergyVAD(energyThreshold: 0.004)
        var remaining = Set(candidates)
        var probabilities: [[String: Float]] = []
        // Keep only one window in memory. Use every window if none contains at least 10% speech.
        for includeSilence in [false, true] {
            for range in windows {
                try Task.checkCancellation()
                let window = Array(samples[range])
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
    /// Softmax probability of `options.language` over all language tokens from the last SOT pass.
    private(set) var lastLanguageProb: Float?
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
        lastLanguageProb = options.language.flatMap { Self.languageProbability(of: $0, in: logits, tokenizer: tokenizer) }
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

    /// Softmax probability of `language` restricted to Whisper's language tokens in the SOT logits.
    static func languageProbability(
        of language: String, in logits: MLMultiArray, tokenizer: any WhisperTokenizer
    ) -> Float? {
        guard let target = tokenizer.convertTokenToId("<|\(language)|>"),
              tokenizer.allLanguageTokens.contains(target) else { return nil }
        return subsetProbability(of: target, among: tokenizer.allLanguageTokens, in: logits)
    }

    static func subsetProbability(of target: Int, among subset: Set<Int>, in logits: MLMultiArray) -> Float? {
        let count = logits.count
        guard (0..<count).contains(target), subset.contains(target) else { return nil }
        let tokens = subset.filter { (0..<count).contains($0) }
        guard !tokens.isEmpty else { return nil }
        var targetValue = 0.0
        var maximum = -Double.infinity
        var values: [Double] = []
        values.reserveCapacity(tokens.count)
        for id in tokens {
            let value = logits[id].doubleValue
            if id == target { targetValue = value }
            if value > maximum { maximum = value }
            values.append(value)
        }
        let denominator = values.reduce(0.0) { $0 + exp($1 - maximum) }
        guard denominator > 0, denominator.isFinite else { return nil }
        let prob = Float(exp(targetValue - maximum) / denominator)
        return prob.isFinite ? prob : nil
    }
}
