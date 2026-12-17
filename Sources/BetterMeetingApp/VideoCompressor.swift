import AVFoundation
import CoreMedia
import Foundation
import os
import VideoToolbox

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
        /// Average video bitrate in bits per second, used as the low-bitrate skip baseline and as the target when `videoQuality` is nil.
        var videoBitRate: Int = 450_000 {
            didSet { videoQuality = nil }
        }
        /// Constant Quality HEVC (0.0...1.0) in 10-bit Main10; nil falls back to `videoBitRate` ABR.
        var videoQuality: Double? = 0.50
        /// For a stereo track; mono keeps at least 48 kbps for speech clarity.
        var stereoAudioBitRate = 64_000
        /// Longest gap between key frames, which sets how far a seek has to decode.
        var keyFrameInterval: TimeInterval = 20
        var minimumSavings = 0.15
        var durationTolerance: TimeInterval = 1.5
        /// A source already near the target bitrate is left alone: a second lossy pass would cost quality for no space.
        var skipsBelowRatio = 1.25

        init(
            videoBitRate: Int? = nil,
            videoQuality: Double? = nil,
            stereoAudioBitRate: Int = 64_000,
            keyFrameInterval: TimeInterval = 20,
            minimumSavings: Double = 0.15,
            durationTolerance: TimeInterval = 1.5,
            skipsBelowRatio: Double = 1.25
        ) {
            self.videoBitRate = videoBitRate ?? 450_000
            self.videoQuality = videoQuality ?? (videoBitRate == nil ? 0.50 : nil)
            self.stereoAudioBitRate = stereoAudioBitRate
            self.keyFrameInterval = keyFrameInterval
            self.minimumSavings = minimumSavings
            self.durationTolerance = durationTolerance
            self.skipsBelowRatio = skipsBelowRatio
        }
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
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { return .skipped(.noVideo) }
        if await isCompressed(asset) { return .skipped(.alreadyCompressed) }
        let rate = Double(try await video.load(.estimatedDataRate))
        if rate > 0 && rate <= Double(settings.videoBitRate) * settings.skipsBelowRatio { return .skipped(.lowBitRate) }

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

    // MARK: Tag

    static func isCompressed(_ recording: URL) async -> Bool {
        await isCompressed(AVURLAsset(url: recording))
    }

    static func isCompressed(_ asset: AVURLAsset) async -> Bool {
        // Check standard metadata first so already-compressed files short-circuit without loading every format.
        for item in (try? await asset.load(.metadata)) ?? [] {
            if let text = try? await item.load(.stringValue), text.contains(tagPrefix) { return true }
        }
        for format in (try? await asset.load(.availableMetadataFormats)) ?? [] {
            for item in (try? await asset.loadMetadata(for: format)) ?? [] {
                if let text = try? await item.load(.stringValue), text.contains(tagPrefix) { return true }
            }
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

        // Verify video and audio tracks concurrently using independent AVURLAssets so hardware decoders
        // overlap without sharing an AVAsset instance, and wait for clean reader teardown on cancel.
        let audioCount = copyAudio.count
        async let decodedVideo = decodeAll(url: candidate, mediaType: .video, trackIndex: 0, pixelBuffers: true)
        async let decodedAudio: Void = withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<audioCount {
                group.addTask { _ = try await decodeAll(url: candidate, mediaType: .audio, trackIndex: idx, pixelBuffers: false) }
            }
            try await group.waitForAll()
        }
        let decoded = try await decodedVideo
        try await decodedAudio
        guard decoded == frames else { throw fail("\(decoded) frames decode, expected \(frames)") }
    }

    /// How many video frames of a file decode without error.
    static func frameCount(of recording: URL) async throws -> Int {
        let asset = AVURLAsset(url: recording)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else { return 0 }
        return try await decodeAll(url: recording, mediaType: .video, trackIndex: 0, pixelBuffers: true)
    }

    /// Reads every sample of a track through its decoder; a corrupt frame ends the read with an error.
    /// Uses an independent AVURLAsset and finishes cancelling the reader before returning.
    private static func decodeAll(
        url: URL, mediaType: AVMediaType, trackIndex: Int, pixelBuffers: Bool
    ) async throws -> Int {
        let work = Task.detached(priority: .utility) { () throws -> Int in
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: mediaType)
            guard trackIndex < tracks.count else { throw Failure.verification("a track is missing") }
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = pixelBuffers
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                : pcmSettings
            let output = AVAssetReaderTrackOutput(track: tracks[trackIndex], outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw Failure.verification("a track cannot be read") }
            reader.add(output)
            guard reader.startReading() else { throw Failure.verification(reader.error?.localizedDescription ?? "unreadable") }
            defer { if reader.status == .reading { reader.cancelReading() } }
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
        return try await work.cancellableValue()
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
            AVVideoMaxKeyFrameIntervalDurationKey: settings.keyFrameInterval,
            AVVideoAllowFrameReorderingKey: true,
        ]
        if let quality = settings.videoQuality {
            compression[AVVideoQualityKey] = quality
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        } else {
            compression[AVVideoAverageBitRateKey] = settings.videoBitRate
        }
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
        let bitRate = channels == 1
            ? max(48_000, settings.stereoAudioBitRate / 2)
            : (channels == 2 ? settings.stereoAudioBitRate : channels * settings.stereoAudioBitRate / 2)
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layout,
            AVEncoderBitRateKey: bitRate,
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

        var pumps = [MediaPump(output: videoOutput, input: videoInput)]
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
            pumps.append(MediaPump(output: output, input: input))
        }

        do {
            return try await MediaPump.run(pumps, reader: reader, writer: writer, start: .zero)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.cannotEncode(error.localizedDescription)
        }
    }
}

/// A reader output and its matching writer input. Only the serial queue touches the track while it runs.
final class MediaPump: @unchecked Sendable {
    private let output: AVAssetReaderOutput
    private let input: AVAssetWriterInput
    private var finished = false
    private var samples = 0

    init(output: AVAssetReaderOutput, input: AVAssetWriterInput) {
        self.output = output
        self.input = input
    }

    /// Returns the first track's sample count. AVFoundation can crash if two appends fail concurrently.
    static func run(_ tracks: [MediaPump], reader: AVAssetReader, writer: AVAssetWriter, start: CMTime) async throws -> Int {
        try Task.checkCancellation()
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard !tracks.isEmpty, reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? AVError(.unknown)
        }
        writer.startSession(atSourceTime: start)
        let queue = DispatchQueue(label: "Better Meeting media transfer", qos: .utility)
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let (results, done) = AsyncStream<Bool>.makeStream()
        for track in tracks {
            track.input.requestMediaDataWhenReady(on: queue) { [weak track] in
                guard let track else { return }
                while !track.finished, !stopped.withLock({ $0 }), track.input.isReadyForMoreMediaData {
                    guard let sample = track.output.copyNextSampleBuffer() else {
                        track.finished = true
                        track.input.markAsFinished()
                        done.yield(true)
                        return
                    }
                    guard track.input.append(sample) else {
                        track.finished = true
                        done.yield(false)
                        return
                    }
                    track.samples += 1
                }
            }
        }
        var remaining = tracks.count
        for await success in results {
            guard success else { break }
            remaining -= 1
            if remaining == 0 { break }
        }
        // AsyncStream ends on cancellation. Drain the active callback before cancelling either AV object.
        stopped.withLock { $0 = true }
        let samples = queue.sync { tracks[0].samples }
        try Task.checkCancellation()
        guard remaining == 0, reader.status != .failed, writer.status == .writing else {
            throw reader.error ?? writer.error ?? AVError(.unknown)
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? AVError(.unknown) }
        return samples
    }
}
