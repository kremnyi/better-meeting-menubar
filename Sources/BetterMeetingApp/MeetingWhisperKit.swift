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
                    if Self.isHallucinationLoop(line.text, noSpeechProb: line.noSpeechProb, avgLogProb: line.avgLogprob) {
                        return nil
                    }
                    // A seek can land inside the preceding word or repeat a short phrase across a chunk cut.
                    if let previous, line.seek > previous.seek {
                        if abs(line.start - previous.end) < 0.02, line.end - line.start < 0.5 {
                            let words = CallTranscript.words(line.text)
                            if words.count == 1, let tail = words.first, tail.count >= 3,
                               let word = CallTranscript.words(previous.text).last,
                               word.count > tail.count, word.hasSuffix(tail) { return nil }
                        }
                        if abs(line.start - previous.end) < 0.25 {
                            guard let cleaned = Self.trimSeamOverlap(of: line.text, after: previous.text) else {
                                return nil
                            }
                            line.text = cleaned
                        }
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

    /// Remove a short contiguous stutter repeated across a Whisper chunk cut (2-4 words or exact duplicate).
    /// Returns `nil` when the entire line duplicates the preceding segment.
    static func trimSeamOverlap(of text: String, after previousText: String) -> String? {
        let current = CallTranscript.words(text)
        let prev = CallTranscript.words(previousText)
        guard !current.isEmpty, !prev.isEmpty else { return text }
        if current == prev, current.count <= 6 { return nil }
        let maxOverlap = min(4, prev.count, current.count - 1)
        guard maxOverlap >= 2 else { return text }
        for overlap in stride(from: maxOverlap, through: 2, by: -1) {
            if prev.suffix(overlap).elementsEqual(current.prefix(overlap)) {
                let tokens = text.split { !$0.isLetter && !$0.isNumber }
                guard tokens.count == current.count, overlap < tokens.count else { return text }
                let trimmed = String(text[tokens[overlap].startIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        return text
    }

    /// Detect degenerate Whisper repetition loops (e.g. "Thank you. Thank you. Thank you. Thank you.")
    /// on low-confidence or near-silent audio that are too short to trip zlib's compression ratio.
    static func isHallucinationLoop(_ text: String, noSpeechProb: Float, avgLogProb: Float) -> Bool {
        guard noSpeechProb > 0.35 || avgLogProb < -0.6 else { return false }
        let words = CallTranscript.words(text)
        guard words.count >= 4 else { return false }
        for ngram in 1...3 {
            guard words.count >= ngram * 4 else { continue }
            var start = 0
            while start + ngram * 4 <= words.count {
                let unit = words[start..<(start + ngram)]
                var repeats = 1
                while start + (repeats + 1) * ngram <= words.count,
                      words[(start + repeats * ngram)..<(start + (repeats + 1) * ngram)].elementsEqual(unit) {
                    repeats += 1
                }
                if repeats >= 4, repeats * ngram * 4 >= words.count * 3 { return true }
                start += 1
            }
        }
        return false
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
        speechDecoder.clearWindowCache()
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
    /// Probes run in parallel across up to 4 workers and stop as soon as every candidate language qualifies.
    func languageProbabilities(in speech: SpeechWindows, candidates: [String], limit: Int = 12) async throws -> [[String: Float]] {
        let samples = speech.samples
        guard !samples.isEmpty else { return [] }
        // Keep the full-window vote for continuous speech. Shorter probes also give
        // brief language changes a chance to qualify, even on a sub-30-second clip.
        let count = Self.languageWindowCount(samples: samples.count, limit: limit)
        let fullLength = Constants.defaultWindowSamples
        let shortLength = 8 * WhisperKit.sampleRate
        var phase1: [Range<Int>] = []
        var phase2: [Range<Int>] = []
        var seenRanges = Set<Range<Int>>()
        var fullStarts = Set<Int>()
        func append(_ range: Range<Int>, to list: inout [Range<Int>]) {
            guard !range.isEmpty, seenRanges.insert(range).inserted else { return }
            list.append(range)
        }
        let fullCount = max(count, min(limit, (samples.count + fullLength - 1) / fullLength))
        for index in 0..<fullCount {
            let start = fullCount > 1 ? index * max(0, samples.count - fullLength) / (fullCount - 1) : 0
            fullStarts.insert(start)
            append(start..<min(start + fullLength, samples.count), to: &phase1)
        }
        // Pause-delimited turn probes catch brief switches between fixed 30 s stride points without
        // re-encoding the same seconds 15+ times on a single-language recording.
        let minGapSamples = 3 * WhisperKit.sampleRate
        func nearFullStart(_ start: Int) -> Bool {
            fullStarts.contains { abs($0 - start) < minGapSamples }
        }
        let turns = speech.ranges(minimumSeconds: 2, pauseFrames: 20)
        if turns.count > 1 {
            let distinct = turns.filter { !nearFullStart($0.lowerBound) }
            let maxTurnProbes = min(distinct.count, 6)
            for index in 0..<maxTurnProbes {
                let turn = distinct[index * distinct.count / maxTurnProbes]
                let end = min(turn.upperBound, turn.lowerBound + shortLength)
                append(turn.lowerBound..<end, to: &phase2)
            }
        } else if samples.count > shortLength {
            let shortCount = min(3, (samples.count + shortLength - 1) / shortLength)
            for index in 0..<shortCount {
                let start = shortCount > 1 ? index * max(0, samples.count - shortLength) / (shortCount - 1) : 0
                guard !nearFullStart(start) else { continue }
                append(start..<min(start + shortLength, samples.count), to: &phase2)
            }
        }

        // Reuse SpeechWindows's precomputed 20 ms frame energies (0.004^2 = 1.6e-5 matches EnergyVAD(0.004)).
        func hasVoice(_ range: Range<Int>) -> Bool {
            let first = max(0, range.lowerBound / OwnVoice.frameSamples)
            let last = min(speech.energy.count, (range.upperBound + OwnVoice.frameSamples - 1) / OwnVoice.frameSamples)
            guard first < last else { return false }
            let frames = speech.energy[first..<last]
            return frames.count(where: { $0 >= 0.000016 }) * 10 >= frames.count
        }

        var remaining = Set(candidates)
        var probabilities: [[String: Float]] = []
        let concurrency = min(4, SpeechSettings.whisperWorkers)

        func probe(_ ranges: [Range<Int>]) async throws {
            guard !ranges.isEmpty, !remaining.isEmpty else { return }
            let workers = min(concurrency, ranges.count)
            try await withThrowingTaskGroup(of: [String: Float].self) { group in
                var next = 0
                func submit(_ range: Range<Int>) {
                    let window = Array(samples[range])
                    group.addTask {
                        try Task.checkCancellation()
                        return try await self.detectLangauge(audioArray: window).langProbs.mapValues { exp($0) }
                    }
                }
                while next < workers {
                    submit(ranges[next])
                    next += 1
                }
                while let scores = try await group.next() {
                    probabilities.append(scores)
                    for (language, score) in scores where score >= TranscriptionPasses.detectionThreshold {
                        remaining.remove(language)
                    }
                    if remaining.isEmpty {
                        group.cancelAll()
                        break
                    }
                    if next < ranges.count {
                        submit(ranges[next])
                        next += 1
                    }
                }
            }
        }

        // Use every window only if none contains at least 10% speech.
        let voiced1 = phase1.filter(hasVoice)
        let voiced2 = phase2.filter(hasVoice)
        if !voiced1.isEmpty || !voiced2.isEmpty {
            try await probe(voiced1)
            if !remaining.isEmpty { try await probe(voiced2) }
        } else {
            try await probe(phase1)
            if !remaining.isEmpty { try await probe(phase2) }
        }
        return probabilities
    }
}

// WhisperKit 1.1.1 still hardcodes noSpeechProb to zero, so read the SOT logits as OpenAI Whisper does. Remove when WhisperKit supplies it.
final class SpeechProbabilityDecoder: TextDecoding {
    private var base: any TextDecoding
    /// Softmax probability of `options.language` over all language tokens from the last SOT pass.
    private(set) var lastLanguageProb: Float?
    /// Cache deterministic SOT probabilities for the current window's encoder output so temperature
    /// fallback retries don't repeat identical Core ML decoder predictions.
    private var cachedSOT: (encoder: MLMultiArray, language: String?, noSpeech: Float, langProb: Float?)?
    init(base: any TextDecoding) { self.base = base }

    func clearWindowCache() { cachedSOT = nil }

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
        let noSpeech: Float
        if let cached = cachedSOT, cached.encoder === audio, cached.language == options.language {
            noSpeech = cached.noSpeech
            lastLanguageProb = cached.langProb
        } else {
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
            noSpeech = try Self.probability(of: noSpeechToken, in: logits)
            let langProb = options.language.flatMap { Self.languageProbability(of: $0, in: logits, tokenizer: tokenizer) }
            lastLanguageProb = langProb
            cachedSOT = (audio, options.language, noSpeech, langProb)
        }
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
        func compute(_ read: (Int) -> Double) -> Float? {
            var targetValue = 0.0
            var maximum = -Double.infinity
            var values: [Double] = []
            values.reserveCapacity(tokens.count)
            for id in tokens {
                let value = read(id)
                if id == target { targetValue = value }
                if value > maximum { maximum = value }
                values.append(value)
            }
            let denominator = values.reduce(0.0) { $0 + exp($1 - maximum) }
            guard denominator > 0, denominator.isFinite else { return nil }
            let prob = Float(exp(targetValue - maximum) / denominator)
            return prob.isFinite ? prob : nil
        }
        if logits.shape.last?.intValue == count, logits.strides.last?.intValue == 1 {
            switch logits.dataType {
            case .float16: return logits.withUnsafeBufferPointer(ofType: Float16.self) { buf in compute { Double(buf[$0]) } }
            case .float32: return logits.withUnsafeBufferPointer(ofType: Float.self) { buf in compute { Double(buf[$0]) } }
            default: break
            }
        }
        return compute { logits[$0].doubleValue }
    }
}
