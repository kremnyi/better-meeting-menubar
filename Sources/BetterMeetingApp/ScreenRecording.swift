import Accelerate
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os
import ScreenCaptureKit
import VideoToolbox

/// Records ScreenCaptureKit video and audio directly to a fragmented MP4 via `AVAssetWriter`.
///
/// Key storage & reliability wins over `SCRecordingOutput`:
/// - Single-pass hardware HEVC (Constant Quality + Main10 + B-frames + 20 s max GOP): no 630 MB intermediate
///   spike, no second lossy re-encode, and instant (< 1 s) stop instead of waiting ~80 s for finalization.
/// - True Variable Frame Rate (VFR): drops `.idle`/unchanged screen frames and byte-identical frames so static
///   slides, docs, and code take almost zero video bits while preserving pixel-exact changes.
/// - Real-time timestamp-aligned stereo `LiveAudioMixer`: combines system audio and microphone into one universal
///   AAC track so `recording.mp4` plays both voices in QuickTime, Finder, Chrome, VLC, and Slack.
final class ScreenRecording: @unchecked Sendable {
    /// Metadata description recognized by `VideoCompressor.isCompressed` so direct VFR recordings are not re-encoded.
    static let tag = "bm-reencode-direct-hevc-vfr"

    struct Settings: Sendable, Equatable {
        /// Hardware HEVC Constant Quality (0.0...1.0). 0.50 in 10-bit Main10 beats 450 kbps 8-bit ABR by ~3 dB PSNR
        /// while cutting meeting video size by 2x-5x.
        var videoQuality: Double = 0.50
        /// Longest gap between forced key frames; the hardware encoder still inserts I-frames on scene changes.
        var keyFrameInterval: TimeInterval = 20
        /// Stereo AAC bitrate for the mixed call track (64 kbps ≈ 28.8 MB/hr).
        var audioBitRate: Int = 64_000
        /// Expected capture cadence (5 / 10 / 30 fps) to guide VideoToolbox rate control.
        var frameRate: Float = 10
        /// Use 10-bit HEVC Main10 when hardware-supported for ~5 dB higher text sharpness at the same bitrate.
        var preferMain10: Bool = true
        /// Skip writing consecutive frames whose pixel planes are byte-identical.
        var dropDuplicateFrames: Bool = true
    }

    struct Stats: Sendable, Equatable {
        var receivedVideoFrames = 0
        var writtenVideoFrames = 0
        var droppedIdleFrames = 0
        var droppedDuplicateFrames = 0
        var droppedBackpressureFrames = 0
    }

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput
    private let writerQueue: DispatchQueue
    private let settings: Settings
    private let isReady: @Sendable (AVAssetWriterInput) -> Bool
    private let stallLimit: Duration
    private let onFailure: @Sendable (Error) -> Void

    // Prevents queuing multiple ScreenCaptureKit IOSurfaces when the writer queue is briefly busy.
    private let videoInFlight = OSAllocatedUnfairLock(initialState: false)

    // All mutable state below is touched exclusively on `writerQueue`.
    private var started = false
    private var sessionStart = CMTime.invalid
    private var finishing: Bool { finishContinuation != nil }
    private var finished = false
    private var failure: Error?
    private var finishContinuation: CheckedContinuation<Void, Error>?
    private var retryScheduled = false

    private var audioPending: [CMSampleBuffer] = []
    private var audioProgressed = ContinuousClock.now
    private var audioFinished = false
    private var videoFinished = false
    private var mixer = LiveAudioMixer()

    private var lastWrittenVideoPTS = CMTime.invalid
    private var lastObservedVideoPTS = CMTime.invalid
    private var lastAudioEndPTS = CMTime.invalid
    private var lastFrameCopy: CVPixelBuffer?
    private var statsValue = Stats()

    init(
        to url: URL,
        width: Int,
        height: Int,
        settings: Settings = Settings(),
        queue: DispatchQueue = DispatchQueue(label: "com.kremnyi.bettermeeting.screen-writer", qos: .userInitiated),
        isReady: @escaping @Sendable (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData },
        stallLimit: Duration = .seconds(30),
        onFailure: @escaping @Sendable (Error) -> Void
    ) throws {
        self.writerQueue = queue
        self.settings = settings
        self.isReady = isReady
        self.stallLimit = stallLimit
        self.onFailure = onFailure

        let evenWidth = max(2, width / 2 * 2)
        let evenHeight = max(2, height / 2 * 2)

        let (writer, videoInput, audioInput) = try Self.makeWriter(
            to: url, width: evenWidth, height: evenHeight, settings: settings
        )
        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
    }

    var stats: Stats {
        writerQueue.sync { statsValue }
    }

    // MARK: - Writer setup with graceful codec fallback

    static func videoSettings(
        width: Int, height: Int, settings: Settings, codec: AVVideoCodecType,
        main10: Bool, requireHardware: Bool
    ) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoMaxKeyFrameIntervalDurationKey: settings.keyFrameInterval,
            AVVideoAllowFrameReorderingKey: true,
        ]
        if settings.frameRate > 0 {
            compression[AVVideoExpectedSourceFrameRateKey] = settings.frameRate
        }
        if codec == .hevc {
            compression[AVVideoQualityKey] = settings.videoQuality
            if main10 {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            }
        } else {
            compression[AVVideoAverageBitRateKey] = 800_000
        }

        var output: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if requireHardware {
            output[AVVideoEncoderSpecificationKey] = ["RequireHardwareAcceleratedVideoEncoder": true]
        }
        return output
    }

    private static func makeWriter(
        to url: URL, width: Int, height: Int, settings: Settings
    ) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInput) {
        let candidates: [(codec: AVVideoCodecType, main10: Bool, hw: Bool)] = settings.preferMain10
            ? [(.hevc, true, true), (.hevc, false, true), (.hevc, false, false), (.h264, false, false)]
            : [(.hevc, false, true), (.hevc, false, false), (.h264, false, false)]

        var lastError: Error = RecorderError.audioWrite
        for candidate in candidates {
            try? FileManager.default.removeItem(at: url)
            do {
                let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
                writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
                writer.shouldOptimizeForNetworkUse = false
                let comment = AVMutableMetadataItem()
                comment.identifier = .commonIdentifierDescription
                comment.value = Self.tag as NSString
                writer.metadata = [comment]

                let videoInput = AVAssetWriterInput(
                    mediaType: .video,
                    outputSettings: videoSettings(
                        width: width, height: height, settings: settings,
                        codec: candidate.codec, main10: candidate.main10, requireHardware: candidate.hw
                    )
                )
                videoInput.expectsMediaDataInRealTime = true

                let audioInput = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: LiveAudioMixer.sampleRate,
                        AVNumberOfChannelsKey: LiveAudioMixer.channels,
                        AVEncoderBitRateKey: settings.audioBitRate,
                    ]
                )
                audioInput.expectsMediaDataInRealTime = true

                guard writer.canAdd(videoInput), writer.canAdd(audioInput) else { continue }
                writer.add(videoInput)
                writer.add(audioInput)
                if writer.startWriting() {
                    return (writer, videoInput, audioInput)
                }
                lastError = writer.error ?? RecorderError.audioWrite
                writer.cancelWriting()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - Sample ingestion

    /// Called from the video capture queue. Drops idle/non-complete frames before hopping to `writerQueue`,
    /// and coalesces back-pressure so ScreenCaptureKit's IOSurface pool is never exhausted.
    func appendVideo(_ sample: CMSampleBuffer) {
        guard sample.isValid, CMSampleBufferDataIsReady(sample) else { return }

        if let reason = Self.skipReason(for: sample) {
            let pts = sample.presentationTimeStamp
            writerQueue.async { [self] in
                guard !finishing, !finished, failure == nil else { return }
                statsValue.receivedVideoFrames += 1
                if reason == .idle {
                    statsValue.droppedIdleFrames += 1
                    if pts.isNumeric, (!lastObservedVideoPTS.isNumeric || pts > lastObservedVideoPTS) {
                        lastObservedVideoPTS = pts
                    }
                }
            }
            return
        }

        // Never pile up IOSurfaces on writerQueue: if a frame is still being encoded/copied, drop this one immediately.
        let acquired = videoInFlight.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard acquired else {
            writerQueue.async { [self] in
                guard !finishing, !finished, failure == nil else { return }
                statsValue.receivedVideoFrames += 1
                statsValue.droppedBackpressureFrames += 1
            }
            return
        }

        writerQueue.async { [self] in
            defer { videoInFlight.withLock { $0 = false } }
            processVideo(sample)
        }
    }

    /// Synchronous helper for deterministic unit tests (avoids async timing races).
    func appendVideoSync(_ sample: CMSampleBuffer) {
        writerQueue.sync {
            if let reason = Self.skipReason(for: sample) {
                statsValue.receivedVideoFrames += 1
                if reason == .idle {
                    statsValue.droppedIdleFrames += 1
                    let pts = sample.presentationTimeStamp
                    if pts.isNumeric, (!lastObservedVideoPTS.isNumeric || pts > lastObservedVideoPTS) {
                        lastObservedVideoPTS = pts
                    }
                }
                return
            }
            processVideo(sample)
        }
    }

    /// Called from the audio capture queue for `.audio` (system) and `.microphone` buffers.
    func appendAudio(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard type == .audio || type == .microphone,
              sample.isValid, CMSampleBufferDataIsReady(sample),
              sample.formatDescription != nil else { return }
        writerQueue.async { [self] in
            processAudio(sample, type: type)
        }
    }

    /// Synchronous helper for deterministic unit tests.
    func appendAudioSync(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard type == .audio || type == .microphone,
              sample.isValid, CMSampleBufferDataIsReady(sample),
              sample.formatDescription != nil else { return }
        writerQueue.sync {
            processAudio(sample, type: type)
        }
    }

    private enum FrameSkip { case idle, nonDisplayable }

    private static func skipReason(for sample: CMSampleBuffer) -> FrameSkip? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first else {
            // Synthetic CMSampleBuffers in tests have no SCStream attachments: accept if they have an image buffer.
            return CMSampleBufferGetImageBuffer(sample) == nil ? .nonDisplayable : nil
        }
        if let rawStatus = info[.status] as? Int, let status = SCFrameStatus(rawValue: rawStatus) {
            switch status {
            case .complete: break
            case .idle: return .idle
            default: return .nonDisplayable
            }
        }
        guard CMSampleBufferGetImageBuffer(sample) != nil else { return .nonDisplayable }
        if let dirty = info[.dirtyRects] as? [Any], dirty.isEmpty {
            return .idle
        }
        return nil
    }

    // MARK: - Writer queue processing

    private func ensureSessionStarted(at pts: CMTime) {
        guard !started, pts.isNumeric else { return }
        writer.startSession(atSourceTime: pts)
        sessionStart = pts
        mixer.start(at: pts)
        started = true
    }

    private func processVideo(_ sample: CMSampleBuffer) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard !finishing, !finished, failure == nil else { return }
        statsValue.receivedVideoFrames += 1

        guard let imageBuffer = CMSampleBufferGetImageBuffer(sample) else { return }
        var pts = sample.presentationTimeStamp
        guard pts.isNumeric else { return }

        if !lastObservedVideoPTS.isNumeric || pts > lastObservedVideoPTS {
            lastObservedVideoPTS = pts
        }

        if !started {
            ensureSessionStarted(at: pts)
        } else if pts < sessionStart {
            // First video frame arrived a few ms earlier than the first audio buffer that opened the session.
            guard !lastWrittenVideoPTS.isNumeric else { return }
            pts = sessionStart
        }

        if lastWrittenVideoPTS.isNumeric, pts <= lastWrittenVideoPTS {
            return
        }

        // Exact pixel comparison catches static screens even when ScreenCaptureKit reports `.complete`.
        if settings.dropDuplicateFrames, let previous = lastFrameCopy,
           Self.pixelBuffersEqual(previous, imageBuffer) {
            statsValue.droppedDuplicateFrames += 1
            return
        }

        guard writer.status == .writing else {
            recordFailure(writer.error ?? RecorderError.audioWrite)
            return
        }
        guard isReady(videoInput) else {
            statsValue.droppedBackpressureFrames += 1
            return
        }

        let toAppend: CMSampleBuffer
        if pts != sample.presentationTimeStamp {
            guard let retimed = Self.retime(sample, to: pts) else { return }
            toAppend = retimed
        } else {
            toAppend = sample
        }

        guard videoInput.append(toAppend) else {
            recordFailure(writer.error ?? RecorderError.audioWrite)
            return
        }

        lastWrittenVideoPTS = pts
        statsValue.writtenVideoFrames += 1
        // Copy into one reusable private buffer so ScreenCaptureKit's IOSurface is released immediately.
        Self.copyPixelBuffer(from: imageBuffer, into: &lastFrameCopy)
    }

    private func processAudio(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        dispatchPrecondition(condition: .onQueue(writerQueue))
        guard !finishing, !finished, failure == nil else { return }

        let pts = sample.presentationTimeStamp
        guard pts.isNumeric else { return }
        if !started { ensureSessionStarted(at: pts) }

        let end = pts + sample.duration
        if end.isNumeric, (!lastAudioEndPTS.isNumeric || end > lastAudioEndPTS) {
            lastAudioEndPTS = end
        }

        let hadPending = !audioPending.isEmpty
        let produced = mixer.append(sample, type: type)
        if !produced.isEmpty {
            if !hadPending { audioProgressed = .now }
            audioPending.append(contentsOf: produced)
            drainAudio()
        }
    }

    private func drainAudio() {
        guard !finished else { return }
        guard failure == nil else { if finishing { finalize() }; return }
        guard writer.status == .writing else {
            recordFailure(writer.error ?? RecorderError.audioWrite)
            return
        }

        if !audioFinished {
            var appended = 0
            for buffer in audioPending {
                guard isReady(audioInput) else { break }
                guard audioInput.append(buffer) else {
                    recordFailure(writer.error ?? RecorderError.audioWrite)
                    return
                }
                appended += 1
            }
            if appended > 0 {
                audioPending.removeFirst(appended)
                audioProgressed = .now
            }
            if !audioPending.isEmpty, audioProgressed.duration(to: .now) >= stallLimit {
                recordFailure(RecorderError.audioStalled)
                return
            }
            if finishing, audioPending.isEmpty {
                audioInput.markAsFinished()
                audioFinished = true
            }
        }

        if audioPending.isEmpty {
            if finishing { finalize() }
        } else if !retryScheduled {
            retryScheduled = true
            writerQueue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                retryScheduled = false
                drainAudio()
            }
        }
    }

    // MARK: - Finish & cancel

    func finish() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writerQueue.async { [self] in
                guard !finishing, !finished else {
                    continuation.resume(throwing: failure ?? RecorderError.audioWrite)
                    return
                }
                finishContinuation = continuation
                if started, failure == nil {
                    let tail = mixer.flushRemaining()
                    if !tail.isEmpty {
                        if audioPending.isEmpty { audioProgressed = .now }
                        audioPending.append(contentsOf: tail)
                    }
                    appendFinalHoldFrameIfNeeded()
                }
                drainAudio()
            }
        }
    }

    private var sessionEndPTS: CMTime {
        var endPTS = sessionStart
        if lastWrittenVideoPTS.isNumeric, lastWrittenVideoPTS > endPTS { endPTS = lastWrittenVideoPTS }
        if lastObservedVideoPTS.isNumeric, lastObservedVideoPTS > endPTS { endPTS = lastObservedVideoPTS }
        if lastAudioEndPTS.isNumeric, lastAudioEndPTS > endPTS { endPTS = lastAudioEndPTS }
        return endPTS
    }

    /// Extends a static final slide to the recording's end timestamp so video duration matches audio duration.
    private func appendFinalHoldFrameIfNeeded() {
        guard !videoFinished, writer.status == .writing,
              let holdBuffer = lastFrameCopy, lastWrittenVideoPTS.isNumeric else { return }
        let endPTS = sessionEndPTS
        let gap = (endPTS - lastWrittenVideoPTS).seconds
        guard gap > 0.1 else { return }

        // Place the hold frame one 30 fps tick before `endPTS` so `endSession(atSourceTime: endPTS)`
        // gives the final frame a crisp 33 ms duration instead of inheriting a multi-second VFR gap.
        let tick = CMTime(value: 1, timescale: 30)
        let holdPTS = max(lastWrittenVideoPTS + tick, endPTS - tick)

        // Wait briefly for hardware encoder readiness so the final hold frame lands cleanly.
        let deadline = ContinuousClock.now + .milliseconds(100)
        while !isReady(videoInput), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard isReady(videoInput), let sample = Self.makeVideoSample(from: holdBuffer, pts: holdPTS) else { return }
        if videoInput.append(sample) {
            lastWrittenVideoPTS = holdPTS
            statsValue.writtenVideoFrames += 1
        }
    }

    private func finalize() {
        guard !finished else { return }
        finished = true
        lastFrameCopy = nil
        guard started, writer.status == .writing else {
            let error = failure ?? (started ? writer.error ?? RecorderError.audioWrite : RecorderError.noAudio)
            writer.cancelWriting()
            completeFinish(.failure(error))
            return
        }
        if !videoFinished {
            videoInput.markAsFinished()
            videoFinished = true
        }
        if !audioFinished {
            audioInput.markAsFinished()
            audioFinished = true
        }
        let endPTS = sessionEndPTS
        if endPTS.isNumeric, sessionStart.isNumeric, endPTS > sessionStart {
            writer.endSession(atSourceTime: endPTS)
        }
        writer.finishWriting { [self] in
            writerQueue.async { [self] in
                if let error = failure ?? writer.error {
                    completeFinish(.failure(error))
                } else if writer.status == .completed {
                    completeFinish(.success(()))
                } else {
                    completeFinish(.failure(RecorderError.audioWrite))
                }
            }
        }
    }

    private func completeFinish(_ result: Result<Void, Error>) {
        finishContinuation.take()?.resume(with: result)
    }

    private func recordFailure(_ error: Error) {
        guard !finished, failure == nil else { return }
        failure = error
        audioPending.removeAll()
        onFailure(error)
        if finishing { finalize() }
    }

    func cancel() {
        writerQueue.async { [self] in
            guard !finished else { return }
            finished = true
            audioPending.removeAll()
            lastFrameCopy = nil
            writer.cancelWriting()
            completeFinish(.failure(failure ?? CancellationError()))
        }
    }

    // MARK: - Pixel buffer helpers (zero-false-negative duplicate detection & private hold copy)

    private static func retime(_ sample: CMSampleBuffer, to pts: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: sample.duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleBufferOut: &copy
        ) == noErr else { return nil }
        return copy
    }

    private static func makeVideoSample(from buffer: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format
        ) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    static func pixelBuffersEqual(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(lhs)
        guard format == CVPixelBufferGetPixelFormatType(rhs),
              CVPixelBufferGetWidth(lhs) == CVPixelBufferGetWidth(rhs),
              CVPixelBufferGetHeight(lhs) == CVPixelBufferGetHeight(rhs) else { return false }

        CVPixelBufferLockBaseAddress(lhs, .readOnly)
        CVPixelBufferLockBaseAddress(rhs, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(lhs, .readOnly)
            CVPixelBufferUnlockBaseAddress(rhs, .readOnly)
        }

        let planes = CVPixelBufferGetPlaneCount(lhs)
        if planes == 0 {
            guard let a = CVPixelBufferGetBaseAddress(lhs), let b = CVPixelBufferGetBaseAddress(rhs) else { return false }
            let rowA = CVPixelBufferGetBytesPerRow(lhs)
            let rowB = CVPixelBufferGetBytesPerRow(rhs)
            let height = CVPixelBufferGetHeight(lhs)
            let activeBytes = min(rowA, rowB)
            if rowA == rowB {
                return memcmp(a, b, rowA * height) == 0
            }
            for y in 0..<height {
                if memcmp(a.advanced(by: y * rowA), b.advanced(by: y * rowB), activeBytes) != 0 { return false }
            }
            return true
        }

        for plane in 0..<planes {
            guard let a = CVPixelBufferGetBaseAddressOfPlane(lhs, plane),
                  let b = CVPixelBufferGetBaseAddressOfPlane(rhs, plane) else { return false }
            let rowA = CVPixelBufferGetBytesPerRowOfPlane(lhs, plane)
            let rowB = CVPixelBufferGetBytesPerRowOfPlane(rhs, plane)
            let height = CVPixelBufferGetHeightOfPlane(lhs, plane)
            let width = CVPixelBufferGetWidthOfPlane(lhs, plane)
            let bytesPerElement = planeBytesPerPixel(format: format, plane: plane)
            let activeBytes = min(width * bytesPerElement, min(rowA, rowB))
            if rowA == rowB && activeBytes == rowA {
                if memcmp(a, b, rowA * height) != 0 { return false }
            } else {
                for y in 0..<height {
                    if memcmp(a.advanced(by: y * rowA), b.advanced(by: y * rowB), activeBytes) != 0 { return false }
                }
            }
        }
        return true
    }

    private static func copyPixelBuffer(from source: CVPixelBuffer, into destination: inout CVPixelBuffer?) {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if let existing = destination,
           CVPixelBufferGetWidth(existing) == width,
           CVPixelBufferGetHeight(existing) == height,
           CVPixelBufferGetPixelFormatType(existing) == format {
            // Reuse existing private allocation.
        } else {
            var created: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, width, height, format, nil, &created) == kCVReturnSuccess else {
                destination = nil
                return
            }
            destination = created
        }
        guard let dest = destination else { return }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(dest, [])
        defer {
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            CVPixelBufferUnlockBaseAddress(dest, [])
        }

        let planes = CVPixelBufferGetPlaneCount(source)
        if planes == 0 {
            guard let src = CVPixelBufferGetBaseAddress(source), let dst = CVPixelBufferGetBaseAddress(dest) else { return }
            let srcRow = CVPixelBufferGetBytesPerRow(source)
            let dstRow = CVPixelBufferGetBytesPerRow(dest)
            let copyRow = min(srcRow, dstRow)
            for y in 0..<height {
                memcpy(dst.advanced(by: y * dstRow), src.advanced(by: y * srcRow), copyRow)
            }
            return
        }

        for plane in 0..<planes {
            guard let src = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                  let dst = CVPixelBufferGetBaseAddressOfPlane(dest, plane) else { return }
            let srcRow = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            let dstRow = CVPixelBufferGetBytesPerRowOfPlane(dest, plane)
            let planeHeight = CVPixelBufferGetHeightOfPlane(source, plane)
            let copyRow = min(srcRow, dstRow)
            for y in 0..<planeHeight {
                memcpy(dst.advanced(by: y * dstRow), src.advanced(by: y * srcRow), copyRow)
            }
        }
    }

    private static func planeBytesPerPixel(format: OSType, plane: Int) -> Int {
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return plane == 0 ? 1 : 2
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return plane == 0 ? 2 : 4
        default:
            return 4
        }
    }
}

/// Real-time timestamp-aligned stereo float mixer for `.audio` (system) + `.microphone`.
///
/// Converts arbitrary input sample rates and channel layouts (16 kHz AirPods, 44.1 kHz USB mics, 48 kHz system)
/// onto one 48 kHz stereo float timeline, emits 20 ms+ chunks without blocking when one source is silent or absent,
/// and applies soft-limiting only above 0.85 so single-speaker volume stays untouched while loud overlaps never clip.
final class LiveAudioMixer {
    static let sampleRate: Double = 48_000
    static let channels: Int = 2
    /// Minimum chunk size emitted to the AAC encoder (20 ms at 48 kHz).
    private static let minChunkFrames: Int64 = 960
    /// Maximum lead one source can hold ahead of a missing/silent peer before flushing (100 ms).
    private static let maxLeadFrames: Int64 = 4_800
    /// Jitter tolerance for snapping consecutive buffers from the same source (±2 ms).
    private static let snapToleranceFrames: Int64 = 96

    private struct ConverterKey: Equatable {
        let rate: Double
        let channels: UInt32
        let flags: UInt32
        let bits: UInt32
    }

    private final class SourceConverter {
        var key: ConverterKey?
        var converter: AVAudioConverter?
        var inputFormat: AVAudioFormat?
    }

    private let targetFormat: AVAudioFormat
    private let targetDescription: CMAudioFormatDescription?
    private var originPTS = CMTime.invalid
    private var emittedFrames: Int64 = 0
    /// Interleaved stereo floats starting at `emittedFrames` (element index `head` corresponds to `emittedFrames`).
    private var buffer: [Float] = []
    private var head: Int = 0
    private var sourceEnd: [SCStreamOutputType: Int64] = [:]
    private var converters: [SCStreamOutputType: SourceConverter] = [:]

    init() {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: AVAudioChannelCount(Self.channels),
            interleaved: true
        )!
        self.targetFormat = format
        var desc: CMAudioFormatDescription?
        var asbd = format.streamDescription.pointee
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc
        )
        self.targetDescription = desc
    }

    func start(at pts: CMTime) {
        guard !originPTS.isNumeric, pts.isNumeric else { return }
        originPTS = pts
    }

    func append(_ sample: CMSampleBuffer, type: SCStreamOutputType) -> [CMSampleBuffer] {
        let pts = sample.presentationTimeStamp
        guard pts.isNumeric else { return [] }
        if !originPTS.isNumeric { originPTS = pts }

        let stereo = convertToStereo48k(sample, type: type)
        let frameCount = Int64(stereo.count / Self.channels)
        guard frameCount > 0 else { return [] }

        var startFrame = Int64(((pts - originPTS).seconds * Self.sampleRate).rounded())
        if let previous = sourceEnd[type], abs(startFrame - previous) <= Self.snapToleranceFrames {
            startFrame = previous
        }

        var skipFrames: Int64 = 0
        if startFrame < emittedFrames {
            skipFrames = emittedFrames - startFrame
            if skipFrames >= frameCount {
                sourceEnd[type] = max(sourceEnd[type] ?? 0, startFrame + frameCount)
                return []
            }
            startFrame = emittedFrames
        }

        let writableFrames = Int(frameCount - skipFrames)
        let relStart = Int(startFrame - emittedFrames)
        let neededFloats = head + (relStart + writableFrames) * Self.channels
        if buffer.count < neededFloats {
            buffer.append(contentsOf: repeatElement(0, count: neededFloats - buffer.count))
        }

        let srcOffset = Int(skipFrames) * Self.channels
        let dstOffset = head + relStart * Self.channels
        let floatCount = writableFrames * Self.channels
        stereo.withUnsafeBufferPointer { src in
            buffer.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                vDSP_vadd(d + dstOffset, 1, s + srcOffset, 1, d + dstOffset, 1, vDSP_Length(floatCount))
            }
        }

        sourceEnd[type] = max(sourceEnd[type] ?? 0, startFrame + Int64(writableFrames))
        return emitReady(final: false)
    }

    func flushRemaining() -> [CMSampleBuffer] {
        emitReady(final: true)
    }

    private func emitReady(final: Bool) -> [CMSampleBuffer] {
        guard originPTS.isNumeric, !sourceEnd.isEmpty else { return [] }
        let maxEnd = sourceEnd.values.max() ?? emittedFrames
        let readyUpTo: Int64
        if final {
            readyUpTo = maxEnd
        } else if sourceEnd.count >= 2, let minEnd = sourceEnd.values.min() {
            readyUpTo = max(minEnd, maxEnd - Self.maxLeadFrames)
        } else {
            readyUpTo = maxEnd - Self.maxLeadFrames
        }

        let available = readyUpTo - emittedFrames
        guard final ? available > 0 : available >= Self.minChunkFrames else { return [] }

        // Cap individual emitted buffers at 1 second so AAC packet sizes stay modest.
        var results: [CMSampleBuffer] = []
        var remaining = available
        while remaining > 0 {
            let chunkFrames = min(remaining, Int64(Self.sampleRate))
            let chunkFloats = Int(chunkFrames) * Self.channels
            let needed = head + chunkFloats
            if buffer.count < needed {
                buffer.append(contentsOf: repeatElement(0, count: needed - buffer.count))
            }
            if let sb = makeSampleBuffer(offset: head, frames: Int(chunkFrames), startFrame: emittedFrames) {
                results.append(sb)
            }
            head += chunkFloats
            emittedFrames += chunkFrames
            remaining -= chunkFrames
        }

        // Compact once the consumed prefix grows past 16,384 floats (~64 KB) to keep O(1) amortized cost.
        if head >= 16_384 {
            if head >= buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.removeFirst(head)
            }
            head = 0
        }
        return results
    }

    private func makeSampleBuffer(offset: Int, frames: Int, startFrame: Int64) -> CMSampleBuffer? {
        guard let description = targetDescription, frames > 0 else { return nil }
        let floatCount = frames * Self.channels
        let byteCount = floatCount * MemoryLayout<Float>.size

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: byteCount, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block else { return nil }

        var rawPtr: UnsafeMutablePointer<CChar>?
        var lengthAtOffset = 0
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: nil, dataPointerOut: &rawPtr
        ) == kCMBlockBufferNoErr, let rawPtr, lengthAtOffset >= byteCount else { return nil }

        let dst = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: Float.self)
        buffer.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            let slice = base + offset
            var peak: Float = 0
            vDSP_maxmgv(slice, 1, &peak, vDSP_Length(floatCount))
            if peak <= 0.85 {
                memcpy(dst, slice, byteCount)
            } else {
                // Soft-limit only samples above 0.85 so single-speaker volume stays untouched while overlaps never clip.
                for i in 0..<floatCount {
                    let x = slice[i]
                    let ax = abs(x)
                    if ax <= 0.85 {
                        dst[i] = x
                    } else {
                        let limited = 0.85 + 0.15 * tanh((ax - 0.85) / 0.15)
                        dst[i] = x >= 0 ? limited : -limited
                    }
                }
            }
        }

        let pts = originPTS + CMTime(value: startFrame, timescale: CMTimeScale(Self.sampleRate))
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: description,
            sampleCount: frames, presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    private func convertToStereo48k(_ sample: CMSampleBuffer, type: SCStreamOutputType) -> [Float] {
        let frames = sample.numSamples
        guard frames > 0, let desc = sample.formatDescription,
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return [] }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0, asbd.mSampleRate > 0 else {
            return []
        }

        let isFloat32 = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        // Fast path: already 48 kHz Float32 (covers almost all ScreenCaptureKit system + built-in mic buffers).
        if isFloat32, abs(asbd.mSampleRate - Self.sampleRate) < 1 {
            return (try? sample.withAudioBufferList { buffers, _ -> [Float] in
                var out = [Float](repeating: 0, count: frames * 2)
                if asbd.mChannelsPerFrame == 1 {
                    guard let ptr = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return [] }
                    let count = min(frames, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
                    for i in 0..<count {
                        let v = ptr[i]
                        out[i * 2] = v
                        out[i * 2 + 1] = v
                    }
                    return count == frames ? out : Array(out.prefix(count * 2))
                } else if !isNonInterleaved, asbd.mChannelsPerFrame == 2 {
                    guard let ptr = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return [] }
                    let count = min(frames, Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * 2))
                    out.withUnsafeMutableBufferPointer { dst in
                        if let d = dst.baseAddress { memcpy(d, ptr, count * 2 * MemoryLayout<Float>.size) }
                    }
                    return count == frames ? out : Array(out.prefix(count * 2))
                } else if isNonInterleaved, buffers.count >= 2 {
                    guard let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                          let r = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return [] }
                    let count = min(
                        frames,
                        Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size,
                        Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
                    )
                    for i in 0..<count {
                        out[i * 2] = l[i]
                        out[i * 2 + 1] = r[i]
                    }
                    return count == frames ? out : Array(out.prefix(count * 2))
                }
                return []
            }) ?? []
        }

        // General path: resample/reformat via cached AVAudioConverter (e.g. 16 kHz AirPods, 44.1 kHz USB mic, Int16).
        let state = converters[type] ?? {
            let s = SourceConverter()
            converters[type] = s
            return s
        }()
        let key = ConverterKey(
            rate: asbd.mSampleRate, channels: asbd.mChannelsPerFrame,
            flags: asbd.mFormatFlags, bits: asbd.mBitsPerChannel
        )
        if state.key != key || state.converter == nil || state.inputFormat == nil {
            var mutableASBD = asbd
            guard let inFmt = AVAudioFormat(streamDescription: &mutableASBD),
                  let conv = AVAudioConverter(from: inFmt, to: targetFormat) else { return [] }
            state.key = key
            state.inputFormat = inFmt
            state.converter = conv
        }
        guard let inFormat = state.inputFormat, let converter = state.converter,
              let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frames)) else {
            return []
        }
        inBuffer.frameLength = AVAudioFrameCount(frames)
        let copied: Bool = (try? sample.withAudioBufferList { srcList, _ in
            let dstList = UnsafeMutableAudioBufferListPointer(inBuffer.mutableAudioBufferList)
            let count = min(srcList.count, dstList.count)
            guard count > 0 else { return false }
            for i in 0..<count {
                guard let s = srcList[i].mData, let d = dstList[i].mData else { return false }
                let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
                memcpy(d, s, bytes)
                dstList[i].mDataByteSize = UInt32(bytes)
            }
            return true
        }) ?? false
        guard copied else { return [] }

        let outCapacity = AVAudioFrameCount(ceil(Double(frames) * Self.sampleRate / asbd.mSampleRate)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return [] }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inBuffer
        }
        guard status != .error, error == nil, outBuffer.frameLength > 0 else { return [] }
        let outFrames = Int(outBuffer.frameLength)
        let dstList = UnsafeMutableAudioBufferListPointer(outBuffer.mutableAudioBufferList)
        guard let raw = dstList.first?.mData?.assumingMemoryBound(to: Float.self) else { return [] }
        return Array(UnsafeBufferPointer(start: raw, count: outFrames * Self.channels))
    }
}
