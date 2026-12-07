import AVFoundation
import CoreMedia
import Foundation

/// Re-encodes a saved screen recording with Apple's hardware HEVC encoder, then replaces the file only when the
/// copy passes every check. ScreenCaptureKit writes the original with no bitrate control (1.3 to 1.8 Mbps), so this
/// takes a meeting from about 630 MB to about 250 MB per hour. The audio is AAC at 128 kbps, down from about 246 kbps.
enum VideoCompressor {
    /// The description this step writes into the MP4. A file that holds any metadata text with `tagPrefix` is never
    /// re-encoded, and that includes the `bm-reencode-x265-crf24` comment of a batch the user ran by hand.
    static let tag = "bm-reencode-videotoolbox-hevc"
    static let tagPrefix = "bm-reencode-"
    /// A leftover of a job the process died in. The next start removes it, as `AudioExtractor` removes `.audio-*`.
    static let temporaryPrefix = ".video-"
    static let temporarySuffix = ".mp4"

    struct Settings: Equatable {
        /// Average video bitrate in bits per second, chosen from the measurements in docs.
        var videoBitRate = 450_000
        /// For a stereo track; other layouts get half of it per channel.
        var stereoAudioBitRate = 128_000
        /// Longest gap between key frames, which sets how far a seek has to decode.
        var keyFrameInterval: TimeInterval = 5
        var minimumSavings = 0.15
        var durationTolerance: TimeInterval = 1.5
        /// A source already near the target bitrate is left alone: a second lossy pass would cost quality for no space.
        var skipsBelowRatio = 1.25
    }

    enum SkipReason: Equatable {
        case alreadyCompressed, noVideo, lowBitRate, changedMeanwhile
        case notSmaller(before: Int64, after: Int64)
    }

    enum Outcome: Equatable {
        case replaced(before: Int64, after: Int64)
        case skipped(SkipReason)
    }

    enum Failure: LocalizedError, Equatable {
        case verification(String)
        case notEnoughSpace
        case cannotEncode(String)

        var errorDescription: String? {
            switch self {
            case .verification(let reason): "The smaller video failed a check, so the original is kept: \(reason)"
            case .notEnoughSpace: "Not enough free space to make a smaller video."
            case .cannotEncode(let reason): "The video could not be encoded: \(reason)"
            }
        }
    }

    /// Writes `destination` and returns how many video frames it holds.
    typealias Encoder = @Sendable (_ source: URL, _ destination: URL, _ settings: Settings) async throws -> Int

    static func isTemporary(_ name: String) -> Bool {
        name.hasPrefix(temporaryPrefix) && name.hasSuffix(temporarySuffix)
    }

    static func removeTemporaries(in folder: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where isTemporary(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: Job

    /// Never throws for a reason that makes the original wrong: every failure leaves the original in place
    /// and removes the temporary file. A cancel throws `CancellationError` and is the only outcome to retry.
    static func compress(
        _ recording: URL, settings: Settings = Settings(), encoder: Encoder = transcode
    ) async throws -> Outcome {
        let fileManager = FileManager.default
        let folder = recording.deletingLastPathComponent()
        removeTemporaries(in: folder)
        let asset = AVURLAsset(url: recording)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { return .skipped(.noVideo) }
        if await isCompressed(asset) { return .skipped(.alreadyCompressed) }
        if try await hasLowBitRate(asset, settings: settings) { return .skipped(.lowBitRate) }

        let before = try fileSize(recording)
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < before + 512 << 20 {
            throw Failure.notEnoughSpace
        }
        let attributes = try fileManager.attributesOfItem(atPath: recording.path)
        let temporary = folder.appendingPathComponent("\(temporaryPrefix)\(UUID().uuidString)\(temporarySuffix)")
        defer { try? fileManager.removeItem(at: temporary) }

        let frames = try await encoder(recording, temporary, settings)
        try Task.checkCancellation()
        try await verify(original: recording, candidate: temporary, frames: frames, settings: settings)
        let after = try fileSize(temporary)
        guard Double(after) <= Double(before) * (1 - settings.minimumSavings) else {
            return .skipped(.notSmaller(before: before, after: after))
        }

        // The file keeps its dates, so the library order and Finder's Date Modified do not change.
        var dates: [FileAttributeKey: Any] = [:]
        for key in [FileAttributeKey.modificationDate, .creationDate] {
            if let date = attributes[key] { dates[key] = date }
        }
        try fileManager.setAttributes(dates, ofItemAtPath: temporary.path)
        try Task.checkCancellation()
        // The original must still be the file that was checked; a meeting replaced in the meantime is left alone.
        guard try fileSize(recording) == before else { return .skipped(.changedMeanwhile) }
        _ = try fileManager.replaceItemAt(recording, withItemAt: temporary)
        try? fileManager.setAttributes(dates, ofItemAtPath: recording.path)
        return .replaced(before: before, after: after)
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        Int64(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 ?? 0)
    }

    private static func hasLowBitRate(_ asset: AVURLAsset, settings: Settings) async throws -> Bool {
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { return false }
        let rate = Double(try await video.load(.estimatedDataRate))
        return rate > 0 && rate <= Double(settings.videoBitRate) * settings.skipsBelowRatio
    }

    // MARK: Tag

    static func isCompressed(_ recording: URL) async -> Bool {
        await isCompressed(AVURLAsset(url: recording))
    }

    static func isCompressed(_ asset: AVURLAsset) async -> Bool {
        var items = (try? await asset.load(.metadata)) ?? []
        for format in (try? await asset.load(.availableMetadataFormats)) ?? [] {
            items += (try? await asset.loadMetadata(for: format)) ?? []
        }
        for item in items {
            if let text = try? await item.load(.stringValue), text.contains(tagPrefix) { return true }
        }
        return false
    }

    // MARK: Checks

    /// A candidate passes when it has the same length and tracks as the original and every video frame decodes.
    static func verify(original: URL, candidate: URL, frames: Int, settings: Settings = Settings()) async throws {
        let source = AVURLAsset(url: original)
        let copy = AVURLAsset(url: candidate)
        let fail = { (reason: String) in Failure.verification(reason) }
        guard try await copy.load(.isReadable) else { throw fail("the new file cannot be read") }

        let sourceDuration = try await source.load(.duration).seconds
        let copyDuration = try await copy.load(.duration).seconds
        guard copyDuration.isFinite, abs(copyDuration - sourceDuration) <= settings.durationTolerance else {
            throw fail("length \(copyDuration) s, expected \(sourceDuration) s")
        }
        let copyVideo = try await copy.loadTracks(withMediaType: .video)
        guard copyVideo.count == 1 else { throw fail("\(copyVideo.count) video tracks") }
        let sourceAudio = try await source.loadTracks(withMediaType: .audio)
        let copyAudio = try await copy.loadTracks(withMediaType: .audio)
        guard copyAudio.count == sourceAudio.count else {
            throw fail("\(copyAudio.count) audio tracks, expected \(sourceAudio.count)")
        }
        for (before, after) in zip(sourceAudio, copyAudio) {
            let expected = try await before.load(.timeRange).duration.seconds
            let actual = try await after.load(.timeRange).duration.seconds
            guard abs(actual - expected) <= settings.durationTolerance else {
                throw fail("an audio track is \(actual) s, expected \(expected) s")
            }
        }

        let decoded = try await decodeAll(copyVideo[0], in: copy, pixelBuffers: true)
        guard decoded == frames else { throw fail("\(decoded) frames decode, expected \(frames)") }
        for track in copyAudio { _ = try await decodeAll(track, in: copy, pixelBuffers: false) }
    }

    /// How many video frames of a file decode without error.
    static func frameCount(of recording: URL) async throws -> Int {
        let asset = AVURLAsset(url: recording)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return 0 }
        return try await decodeAll(track, in: asset, pixelBuffers: true)
    }

    /// Reads every sample of a track through its decoder; a corrupt frame ends the read with an error.
    private static func decodeAll(_ track: AVAssetTrack, in asset: AVAsset, pixelBuffers: Bool) async throws -> Int {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = pixelBuffers
            ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            : pcmSettings
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.verification("a track cannot be read") }
        reader.add(output)
        guard reader.startReading() else { throw Failure.verification(reader.error?.localizedDescription ?? "unreadable") }
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if pixelBuffers {
                guard CMSampleBufferGetImageBuffer(sample) != nil else {
                    throw Failure.verification("a video frame did not decode")
                }
            }
            count += 1
        }
        if reader.status == .failed { throw Failure.verification(reader.error?.localizedDescription ?? "decode error") }
        return count
    }

    private static let pcmSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ]

    // MARK: Encoding

    static func videoSettings(
        width: Int, height: Int, frameRate: Float, colour: [String: String]?, settings: Settings
    ) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: settings.videoBitRate,
            AVVideoMaxKeyFrameIntervalDurationKey: settings.keyFrameInterval,
        ]
        if frameRate > 0 { compression[AVVideoExpectedSourceFrameRateKey] = frameRate }
        var output: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            // Fails the job on a Mac without the media engine, which beats a slow software encode in the background.
            AVVideoEncoderSpecificationKey: ["RequireHardwareAcceleratedVideoEncoder": true],
        ]
        if let colour { output[AVVideoColorPropertiesKey] = colour }
        return output
    }

    static func audioSettings(channels: Int, sampleRate: Double, layout: Data, settings: Settings) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layout,
            AVEncoderBitRateKey: channels == 2 ? settings.stereoAudioBitRate : channels * settings.stereoAudioBitRate / 2,
        ]
    }

    private static func channelLayout(of description: CMFormatDescription, channels: Int) -> Data {
        var size = 0
        if let pointer = CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: &size), size > 0 {
            return Data(bytes: pointer, count: size)
        }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono
            : channels == 2 ? kAudioChannelLayoutTag_Stereo
            : kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        return withUnsafeBytes(of: &layout) { Data($0.prefix(MemoryLayout<AudioChannelLayout>.size)) }
    }

    private static func colourProperties(of description: CMFormatDescription) -> [String: String]? {
        func text(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(description, extensionKey: key) as? String }
        guard let primaries = text(kCMFormatDescriptionExtension_ColorPrimaries),
              let transfer = text(kCMFormatDescriptionExtension_TransferFunction),
              let matrix = text(kCMFormatDescriptionExtension_YCbCrMatrix) else { return nil }
        return [
            AVVideoColorPrimariesKey: primaries, AVVideoTransferFunctionKey: transfer, AVVideoYCbCrMatrixKey: matrix,
        ]
    }

    /// Hardware HEVC for the video and AAC for each audio track, with the size, frame times, audio track count and
    /// rotation of the source. Returns the number of video frames written.
    static let transcode: Encoder = { source, destination, settings in
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure.cannotEncode("no video track")
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoDescription = try await videoTrack.load(.formatDescriptions).first
        guard let videoDescription else { throw Failure.cannotEncode("no video format") }
        let dimensions = CMVideoFormatDescriptionGetDimensions(videoDescription)

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false
        let comment = AVMutableMetadataItem()
        // An MP4 writer keeps only the ISO description; the iTunes comment of the hand-made files is read in `isCompressed`.
        comment.identifier = .commonIdentifierDescription
        comment.value = tag as NSString
        writer.metadata = [comment]

        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        videoOutput.alwaysCopiesSampleData = false
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: videoSettings(
                width: Int(dimensions.width), height: Int(dimensions.height),
                frameRate: try await videoTrack.load(.nominalFrameRate),
                colour: colourProperties(of: videoDescription), settings: settings))
        videoInput.transform = try await videoTrack.load(.preferredTransform)
        videoInput.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else { throw Failure.cannotEncode("video setup") }
        reader.add(videoOutput)
        writer.add(videoInput)

        // One serial queue for every pump: AVFoundation crashed when a failing video append met an audio append
        // on another thread.
        let queue = DispatchQueue(label: "VideoCompressor.pump", qos: .utility)
        var pumps = [Pump(output: videoOutput, input: videoInput, queue: queue)]
        for track in audioTracks {
            guard let description = try await track.load(.formatDescriptions).first,
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
                throw Failure.cannotEncode("audio format")
            }
            let channels = max(1, Int(format.mChannelsPerFrame))
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: audioSettings(
                    channels: channels, sampleRate: format.mSampleRate,
                    layout: channelLayout(of: description, channels: channels), settings: settings))
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output), writer.canAdd(input) else { throw Failure.cannotEncode("audio setup") }
            reader.add(output)
            writer.add(input)
            pumps.append(Pump(output: output, input: input, queue: queue))
        }

        guard reader.startReading() else { throw Failure.cannotEncode(reader.error?.localizedDescription ?? "reader") }
        guard writer.startWriting() else { throw Failure.cannotEncode(writer.error?.localizedDescription ?? "writer") }
        writer.startSession(atSourceTime: .zero)

        // AVFoundation forbids cancelling a reader or writer while another thread copies from or appends to it.
        // A cancel therefore only stops the pumps; the reader and the writer are cancelled once they are quiet.
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for pump in pumps { group.addTask { await pump.run() } }
            }
        } onCancel: {
            pumps.forEach { $0.finish() }
        }
        if Task.isCancelled {
            pumps.forEach { $0.drain() }
            reader.cancelReading()
            writer.cancelWriting()
            throw CancellationError()
        }
        if reader.status == .failed { throw Failure.cannotEncode(reader.error?.localizedDescription ?? "reader") }
        if writer.status == .failed { throw Failure.cannotEncode(writer.error?.localizedDescription ?? "writer") }
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure.cannotEncode(writer.error?.localizedDescription ?? "writer") }
        return pumps[0].samples
    }

    /// Moves the samples of one track from the reader to the writer on its own queue.
    private final class Pump: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        private let queue: DispatchQueue
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var finished = false
        private var count = 0
        /// Valid after `run` returns.
        var samples: Int { lock.withLock { count } }

        init(output: AVAssetReaderOutput, input: AVAssetWriterInput, queue: DispatchQueue) {
            self.output = output
            self.input = input
            self.queue = queue
        }

        /// Returns when a block that is running on the pump's queue has ended.
        func drain() { queue.sync {} }

        /// Ends `run` once, from the queue or from a cancel.
        func finish() {
            let waiting = lock.withLock {
                finished = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }

        private var isFinished: Bool { lock.withLock { finished } }

        func run() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let done = lock.withLock {
                    if !finished { self.continuation = continuation }
                    return finished
                }
                if done { return continuation.resume() }
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    while !isFinished, input.isReadyForMoreMediaData {
                        guard let sample = output.copyNextSampleBuffer() else {
                            if !isFinished { input.markAsFinished() }
                            return finish()
                        }
                        // A false append means the writer failed or was cancelled; its status carries the error.
                        guard !isFinished, input.append(sample) else { return finish() }
                        lock.withLock { count += 1 }
                    }
                }
            }
        }
    }
}
