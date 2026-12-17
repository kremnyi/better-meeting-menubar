import AVFoundation
import Accelerate
import CoreAudio
import CoreGraphics
import CoreMedia
import Foundation
import os
import ScreenCaptureKit

enum CaptureMode {
    case screen, audioOnly
    var filename: String { self == .screen ? "recording.mp4" : "recording.mov" }
    /// ScreenCaptureKit mixes the microphone into the MP4's one audio track, so a screen recording also keeps the
    /// microphone alone here for speech recovery and the You label.
    static let microphoneFilename = "microphone.mov"
}

struct RecordingAudioHealth {
    static let quietMicrophoneTitle = "Microphone is almost silent"
    static let silentMicrophoneTitle = "Microphone sends only silence"
    let microphoneMissing: Bool
    let systemMissing: Bool
    var microphoneQuiet = false
    /// Every sample was exactly zero for the limit: the device or stream delivers nothing, on any microphone type.
    var microphoneSilent = false
    var warning: String? {
        switch (microphoneMissing, systemMissing) {
        case (true, true): "Audio sources stopped sending data"
        case (true, false): "Microphone stopped sending audio"
        case (false, true): "System audio stopped sending data"
        case (false, false):
            microphoneSilent ? Self.silentMicrophoneTitle : microphoneQuiet ? Self.quietMicrophoneTitle : nil
        }
    }
}

@MainActor
final class MeetingRecorder: NSObject, SCStreamDelegate, SCStreamOutput {
    private struct AudioState: Sendable {
        var stream: ObjectIdentifier?
        // Audio-only records both sources here. A screen recording keeps only the separate microphone sidecar here.
        var writer: AudioOnlyRecording?
        // Screen recordings write video + mixed audio directly to a fragmented VFR HEVC MP4.
        var screenWriter: ScreenRecording?
        var levels: [SCStreamOutputType: Level] = [:]
        var detected = false
        /// When the microphone last fell below the meter's floor and stayed there.
        var microphoneQuietSince: ContinuousClock.Instant?
        /// When the microphone's samples last turned exactly zero and stayed so. Any nonzero sample clears it.
        var microphoneSilentSince: ContinuousClock.Instant?
        /// The microphone sent a nonzero sample during this recording.
        var microphoneHeard = false
        /// The microphone was silent past the limit once. Voice processing lets loud speech through now and then, so a
        /// heard frame does not prove the microphone is back; the warning stays until the recording ends.
        var microphoneWasQuiet = false
    }

    private struct Level: Sendable {
        let value: Double
        let time: ContinuousClock.Instant
    }

    var onUnexpectedStop: ((Error?) -> Void)?
    /// A built-in microphone never falls below -60 dBFS in a room, but a call app that opens it with voice processing
    /// lowers what other apps hear by about 35 dB. Other microphones can have a lower floor, so only this one is watched.
    var watchesQuietMicrophone = false
    nonisolated static let quietMicrophoneLimit: Duration = .seconds(10)
    /// A microphone that never sent a nonzero sample is broken or held by another app: a live room is never exact zeros.
    /// The limit only has to outlast a stream that opens silent for a moment. The microphone is not reopened: nothing
    /// shows that `SCStream.updateConfiguration` keeps the recording file intact.
    nonisolated static let silentMicrophoneLimit: Duration = .seconds(10)
    /// After sound, exact zeros can be a noise gate (Krisp, a virtual or USB microphone) while the user listens.
    nonisolated static let silentAfterSoundLimit: Duration = .seconds(300)
    nonisolated var hasDetectedAudio: Bool { audio.withLock { $0.detected } }

    private var stream: SCStream?
    private var captureMode: CaptureMode = .screen
    var isRecording: Bool { stream != nil }
    private var finalizing = false
    private var microphone: AVCaptureDevice?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var stopContinuation: CheckedContinuation<Task<Void, Error>, Error>?
    private var startCaptureTask: Task<Void, Never>?
    private var startTimeoutTask: Task<Void, Never>?
    private var starting = false
    private var captureStopped = false
    private var recordingStarted: ContinuousClock.Instant?
    // A call with no keyboard or mouse input must not let the Mac idle-sleep mid-recording.
    private var sleepActivity: NSObjectProtocol?
    var startCapture: (SCStream) async throws -> Void = { try await $0.startCapture() }
    var stopCapture: (SCStream) async throws -> Void = { try await $0.stopCapture() }
    // Starting capture normally returns within a second. A minute is far beyond that, so only a stalled start times out.
    var callbackTimeout: Duration = .seconds(60)
    // Clean-up waits this long before a second stop attempt, and twice as long before the third.
    var stopRetryDelay: Duration = .seconds(2)
    private static let log = Logger(subsystem: "com.kremnyi.bettermeeting", category: "MeetingRecorder")
    // Fragmented MP4/MOV finishes in milliseconds, while keeping generous headroom for an audio backlog on slow drives.
    private var stopTimeout: Duration {
        callbackTimeout + (recordingStarted.map { $0.duration(to: .now) } ?? .zero) / 4
    }
    // Audio and video buffers stay off the main thread.
    private nonisolated let audio = OSAllocatedUnfairLock(initialState: AudioState())
    nonisolated let audioQueue = DispatchQueue(label: "com.kremnyi.bettermeeting.audio-levels", qos: .userInitiated)
    nonisolated let videoQueue = DispatchQueue(label: "com.kremnyi.bettermeeting.screen-video", qos: .userInitiated)

    nonisolated func audioLevel(microphone: Bool) -> Double {
        let type: SCStreamOutputType = microphone ? .microphone : .audio
        guard let level = audio.withLock({ $0.levels[type] }),
              level.time.duration(to: .now) < .milliseconds(500) else { return 0 }
        return level.value
    }

    func audioHealth(at time: ContinuousClock.Instant = .now) -> RecordingAudioHealth {
        let state = audio.withLock { $0 }
        let missing = { (type: SCStreamOutputType) in
            state.levels[type].map { $0.time.duration(to: time) >= .seconds(10) } ?? true
        }
        return RecordingAudioHealth(
            microphoneMissing: missing(.microphone) || microphone?.isConnected == false,
            systemMissing: missing(.audio),
            microphoneQuiet: watchesQuietMicrophone
                && (state.microphoneWasQuiet || state.microphoneQuietSince.map { $0.duration(to: time) >= Self.quietMicrophoneLimit } == true),
            microphoneSilent: state.microphoneSilentSince.map {
                $0.duration(to: time) >= (state.microphoneHeard ? Self.silentAfterSoundLimit : Self.silentMicrophoneLimit)
            } == true
        )
    }

    func requestPermissions() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            _ = CGRequestScreenCaptureAccess()
            throw RecorderError.screenPermissionDenied
        }

        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw RecorderError.microphonePermissionDenied
        }
    }

    func start(
        to outputURL: URL, displayID: CGDirectDisplayID, microphoneID: String,
        resolution: CaptureResolution, quality: CaptureQuality, mode: CaptureMode = .screen
    ) async throws {
        // Overlapping starts would both pass a check on `stream` alone, which is set only after the awaits below.
        guard stream == nil, !starting, startContinuation == nil, startCaptureTask == nil else {
            throw RecorderError.alreadyRecording
        }
        starting = true
        defer { starting = false }
        audio.withLock { $0 = AudioState() }
        guard CGPreflightScreenCaptureAccess() else { throw RecorderError.screenPermissionDenied }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw RecorderError.microphonePermissionDenied
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let captureDisplayID = mode == .audioOnly || displayID == 0 ? CGMainDisplayID() : displayID
        guard let display = content.displays.first(where: { $0.displayID == captureDisplayID }) else {
            throw RecorderError.noDisplay
        }
        let microphone = microphoneID.isEmpty
            ? AVCaptureDevice.default(for: .audio)
            : AVCaptureDevice(uniqueID: microphoneID)
        guard let microphone, microphone.hasMediaType(.audio), microphone.isConnected else {
            throw RecorderError.noMicrophone
        }

        let ownBundleID = Bundle.main.bundleIdentifier
        let filter = SCContentFilter(
            display: display,
            excludingApplications: content.applications.filter { $0.bundleIdentifier == ownBundleID },
            exceptingWindows: []
        )

        let configuration = Self.videoConfiguration(
            sourceSize: CGSize(
                width: filter.contentRect.width * CGFloat(filter.pointPixelScale),
                height: filter.contentRect.height * CGFloat(filter.pointPixelScale)
            ),
            resolution: resolution, quality: quality
        )
        configuration.queueDepth = mode == .screen ? 5 : 3
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.captureMicrophone = true
        configuration.microphoneCaptureDeviceID = microphone.uniqueID

        if mode == .screen {
            // NV12 feeds Apple's hardware HEVC encoder directly with 2.6x less memory bandwidth than BGRA.
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        } else {
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
        }
        watchesQuietMicrophone = microphone.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn)
        let videoSize = CGSize(width: configuration.width, height: configuration.height)
        try await begin(
            SCStream(filter: filter, configuration: configuration, delegate: self),
            to: outputURL, microphone: microphone, mode: mode,
            videoSize: videoSize, frameRate: Float(quality.rawValue)
        )
    }

    func begin(
        _ stream: SCStream, to outputURL: URL, microphone: AVCaptureDevice?, mode: CaptureMode,
        videoSize: CGSize = CGSize(width: 1280, height: 720), frameRate: Float = 10
    ) async throws {
        let streamID = ObjectIdentifier(stream)
        let writer: AudioOnlyRecording?
        let screenWriter: ScreenRecording?
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
        if mode == .screen {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            var screenSettings = ScreenRecording.Settings()
            screenSettings.frameRate = frameRate
            screenWriter = try ScreenRecording(
                to: outputURL,
                width: Int(videoSize.width),
                height: Int(videoSize.height),
                settings: screenSettings
            ) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard self?.stream.map(ObjectIdentifier.init) == streamID else { return }
                    self?.finishCapture(with: error)
                }
            }
            let microphoneURL = outputURL.deletingLastPathComponent().appendingPathComponent(CaptureMode.microphoneFilename)
            // Sidecar failure only loses the You label. It must not stop screen recording.
            writer = try? AudioOnlyRecording(to: microphoneURL, queue: audioQueue, types: [.microphone]) { _ in }
        } else {
            screenWriter = nil
            writer = try AudioOnlyRecording(to: outputURL, queue: audioQueue) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard self?.stream.map(ObjectIdentifier.init) == streamID else { return }
                    self?.finishCapture(with: error)
                }
            }
        }

        audio.withLock { $0 = AudioState(stream: streamID, writer: writer, screenWriter: screenWriter) }
        self.stream = stream
        self.captureMode = mode
        self.microphone = microphone
        if sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Recording a meeting")
        }
        finalizing = false
        captureStopped = false

        try await withCheckedThrowingContinuation { continuation in
            startContinuation = continuation
            startTimeoutTask = Task {
                try? await Task.sleep(for: callbackTimeout)
                guard !Task.isCancelled else { return }
                finishStart(with: .failure(RecorderError.startTimedOut))
            }
            startCaptureTask = Task {
                do {
                    try await startCapture(stream)
                    // A start that timed out can finish late; its result must not settle a later session.
                    if self.stream === stream { finishStart(with: .success(())) }
                } catch {
                    if self.stream === stream { finishStart(with: .failure(error)) }
                }
            }
        }
    }

    static func videoConfiguration(
        sourceSize: CGSize, resolution: CaptureResolution, quality: CaptureQuality
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let scale = min(1, CGFloat(resolution.rawValue) / max(sourceSize.width, sourceSize.height))
        // HEVC and H.264 need even dimensions.
        configuration.width = max(2, Int(sourceSize.width * scale) / 2 * 2)
        configuration.height = max(2, Int(sourceSize.height * scale) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: Int32(quality.rawValue))
        configuration.captureResolution = .best
        return configuration
    }

    /// Returns once capture stops and the next recording can start. The returned task ends when the file is complete.
    func stop() async throws -> Task<Void, Error> {
        // A second stop while one is pending would overwrite, and leak, the first continuation.
        guard let stream, stopContinuation == nil else { throw RecorderError.notRecording }

        return try await withCheckedThrowingContinuation { continuation in
            stopContinuation = continuation
            Task {
                do {
                    captureStopped = true
                    // macOS can stop the stream from its screen-sharing menu just before this stop reaches it.
                    do { try await stopCapture(stream) } catch let error where Self.isAlreadyStopped(error) {}
                    guard stream === self.stream, stopContinuation != nil else { return }
                    if captureMode == .screen {
                        // Capture is stopped, so free the recorder immediately while the fragmented MP4 and
                        // microphone sidecar finish in the returned task.
                        let limit = stopTimeout
                        let (screenWriter, microphoneWriter) = audio.withLock { state in
                            (state.screenWriter.take(), state.writer.take())
                        }
                        let file = finishScreenFiles(screen: screenWriter, microphone: microphoneWriter, timeout: limit)
                        finishStop(with: .success(()), file: file)
                    } else {
                        finalizeWriters(error: nil)
                    }
                } catch {
                    // Clean-up may still need to stop a capture that failed to stop here.
                    guard stream === self.stream, stopContinuation != nil else { return }
                    captureStopped = false
                    // Cancelling the writer would delete the file; finishing it keeps what was recorded.
                    finalizeWriters(error: error)
                }
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let streamID = ObjectIdentifier(stream)
        if type == .screen {
            let (active, screenWriter) = audio.withLock { ($0.stream, $0.screenWriter) }
            guard active == streamID else { return }
            screenWriter?.appendVideo(sampleBuffer)
            return
        }
        guard type == .audio || type == .microphone else { return }
        let now = ContinuousClock.now
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer),
              sampleBuffer.formatDescription != nil else { return }
        // A late sample must never be appended to the next stream's writer.
        let (active, writer, screenWriter, last) = audio.withLock {
            ($0.stream, $0.writer, $0.screenWriter, $0.levels[type]?.time)
        }
        guard active == streamID else { return }
        writer?.append(sampleBuffer, type: type)
        screenWriter?.appendAudio(sampleBuffer, type: type)
        if let last, last.duration(to: now) < .milliseconds(100) { return }
        guard let reading = Self.meterReading(sampleBuffer) else { return }
        recordLevel(reading.level, type: type, at: now, digitalSilence: reading.digitalSilence, stream: streamID)
    }

    /// `digitalSilence` is separate from a level of 0 because a quiet microphone (below -60 dBFS) also meters 0.
    nonisolated func recordLevel(
        _ level: Double, type: SCStreamOutputType, at time: ContinuousClock.Instant, digitalSilence: Bool = false,
        stream: ObjectIdentifier? = nil
    ) {
        audio.withLock { state in
            if let stream, state.stream != stream { return }
            state.levels[type] = Level(value: level, time: time)
            state.detected = state.detected || level > 0
            if type == .microphone {
                state.microphoneSilentSince = digitalSilence ? state.microphoneSilentSince ?? time : nil
                state.microphoneHeard = state.microphoneHeard || !digitalSilence
                // Exact zeros are their own fault. Counting them as quiet would also arm the quiet warning for the rest of the recording.
                if digitalSilence { state.microphoneQuietSince = nil; return }
                if level > 0, let since = state.microphoneQuietSince, since.duration(to: time) >= Self.quietMicrophoneLimit {
                    state.microphoneWasQuiet = true
                }
                state.microphoneQuietSince = level > 0 ? nil : state.microphoneQuietSince ?? time
            }
        }
    }

    nonisolated static func meterReading(_ sampleBuffer: CMSampleBuffer) -> (level: Double, digitalSilence: Bool)? {
        let frames = sampleBuffer.numSamples
        guard frames > 0, let description = sampleBuffer.formatDescription,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { return nil }
        return try? sampleBuffer.withAudioBufferList(body: { buffers, _ in
            meterLevel(buffers, format: format, frames: frames)
        })
    }

    /// Interleaved channels share one buffer with a channel-count stride; non-interleaved channels each have their own.
    nonisolated static func meterLevel(
        _ buffers: UnsafeMutableAudioBufferListPointer, format: AudioStreamBasicDescription, frames: Int
    ) -> (level: Double, digitalSilence: Bool) {
        let channels = Int(format.mChannelsPerFrame)
        let bytes = Int(format.mBitsPerChannel) / 8
        let flags = format.mFormatFlags
        let isFloat = flags & kAudioFormatFlagIsFloat != 0
        let isInteger = flags & kAudioFormatFlagIsSignedInteger != 0
        guard channels > 0, format.mFormatID == kAudioFormatLinearPCM,
              isFloat ? bytes == 4 : isInteger && (bytes == 2 || bytes == 4) else { return (0, false) }
        let nonInterleaved = flags & kAudioFormatFlagIsNonInterleaved != 0
        let stride = nonInterleaved ? 1 : channels
        var peakRMS: Float = 0
        var samples: [Float] = []
        for channel in 0..<channels {
            let index = nonInterleaved ? channel : 0
            guard index < buffers.count, let data = buffers[index].mData else { return (0, false) }
            let count = min(frames, Int(buffers[index].mDataByteSize) / (bytes * stride))
            guard count > 0 else { continue }
            let offset = nonInterleaved ? 0 : channel
            let length = vDSP_Length(count)
            var rms: Float = 0
            if isFloat {
                vDSP_rmsqv(data.assumingMemoryBound(to: Float.self) + offset, vDSP_Stride(stride), &rms, length)
            } else {
                if samples.count < count { samples = [Float](repeating: 0, count: count) }
                let scale: Float
                if bytes == 2 {
                    vDSP_vflt16(data.assumingMemoryBound(to: Int16.self) + offset, vDSP_Stride(stride), &samples, 1, length)
                    scale = 32768
                } else {
                    vDSP_vflt32(data.assumingMemoryBound(to: Int32.self) + offset, vDSP_Stride(stride), &samples, 1, length)
                    scale = 2147483648
                }
                vDSP_rmsqv(samples, 1, &rms, length)
                rms /= scale
            }
            peakRMS = max(peakRMS, rms)
        }
        guard peakRMS.isFinite, peakRMS > 0 else { return (0, peakRMS == 0) }
        return (min(1, max(0, (20 * log10(Double(peakRMS)) + 60) / 60)), false)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            guard stream === self.stream else { return }
            captureStopped = true
            let nsError = error as NSError
            let code = SCStreamError.Code(rawValue: nsError.code)
            let wasStoppedIntentionally = nsError.domain == SCStreamErrorDomain
                && (code == .userStopped || code == .systemStoppedStream)
            if wasStoppedIntentionally, startContinuation == nil {
                if stopContinuation == nil { finishCapture(with: nil) }
            } else {
                finishCapture(with: error)
            }
        }
    }

    private func finishCapture(with error: Error?) {
        if let error, startContinuation != nil {
            finishStart(with: .failure(error))
        } else {
            finalizeWriters(error: error)
        }
    }

    private func settleStop(with error: Error?) {
        if stopContinuation != nil {
            finishStop(with: error.map { .failure($0) } ?? .success(()))
        } else if stream != nil {
            cleanUp()
            onUnexpectedStop?(error)
        }
    }

    private func finishScreenFiles(
        screen: ScreenRecording?, microphone: AudioOnlyRecording?, timeout: Duration
    ) -> Task<Void, Error> {
        let audioQueue = self.audioQueue
        let videoQueue = self.videoQueue
        return Task {
            let work = Task {
                await withCheckedContinuation { continuation in videoQueue.async { continuation.resume() } }
                await withCheckedContinuation { continuation in audioQueue.async { continuation.resume() } }
                if let microphone { try? await microphone.finish() }
                if let screen { try await screen.finish() }
            }
            switch await Self.wait(for: work, atMost: timeout) {
            case .success: return
            case .failure(let error): throw error
            case nil: throw RecorderError.stopTimedOut
            }
        }
    }

    private func finalizeWriters(error: Error?) {
        guard !finalizing else { return }
        let (writer, screenWriter) = audio.withLock { ($0.writer, $0.screenWriter) }
        guard writer != nil || screenWriter != nil else {
            settleStop(with: error)
            return
        }
        finalizing = true
        Task {
            if error != nil, !captureStopped, let stream {
                captureStopped = true
                // Clean-up retries a stop that failed here.
                do { try await stopCapture(stream) } catch { captureStopped = Self.isAlreadyStopped(error) }
            }
            // Capture queues can still hold their last buffers when capture ends. A writer or queue that never
            // answers must not hold the stop forever.
            let finishTask = Task { [audioQueue, videoQueue] in
                await withCheckedContinuation { continuation in
                    videoQueue.async { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    audioQueue.async { continuation.resume() }
                }
                if let screenWriter {
                    // Sidecar failure only loses the You label; never override the primary video result.
                    if let writer { try? await writer.finish() }
                    try await screenWriter.finish()
                } else if let writer {
                    try await writer.finish()
                }
            }
            var failure = error
            switch await Self.wait(for: finishTask, atMost: stopTimeout) {
            case .success: break
            case .failure(let writeError): failure = failure ?? writeError
            case nil:
                failure = failure ?? RecorderError.stopTimedOut
                // cleanUp would cancel the writers and delete the file; the late finish keeps what was recorded.
                audio.withLock { state in
                    state.writer = nil
                    state.screenWriter = nil
                }
            }
            settleStop(with: failure)
        }
    }

    private func finishStart(with result: Result<Void, Error>) {
        guard let continuation = startContinuation.take() else { return }
        startTimeoutTask.take()?.cancel()
        switch result {
        case .success: recordingStarted = .now
        case .failure: cleanUp()
        }
        continuation.resume(with: result)
    }

    private func finishStop(with result: Result<Void, Error>, file: Task<Void, Error> = Task {}) {
        guard let continuation = stopContinuation.take() else { return }
        cleanUp()
        continuation.resume(with: result.map { file })
    }

    private func cleanUp() {
        let previousStream = captureStopped ? nil : stream
        let (writer, screenWriter) = audio.withLock { state in
            state.stream = nil
            state.levels.removeAll()
            return (state.writer.take(), state.screenWriter.take())
        }
        writer?.cancel()
        screenWriter?.cancel()
        captureStopped = false
        recordingStarted = nil
        startTimeoutTask.take()?.cancel()
        stream = nil
        microphone = nil
        if let activity = sleepActivity.take() { ProcessInfo.processInfo.endActivity(activity) }
        let startTask = startCaptureTask.take()
        guard let previousStream else { return }
        // Settle the start task first so stopCapture never overlaps a still-in-flight startCapture when a start
        // timeout or an early output or writer failure triggers cleanUp. A stream that reported its own stop is skipped.
        // A startCapture that never returns must not keep the stream running, so the wait is bounded. A start that
        // outlives the wait can still begin capture after the stop, so the stream is stopped again when that start ends.
        Task { [stopCapture, callbackTimeout, stopRetryDelay] in
            var startStillRunning = false
            if let startTask { startStillRunning = await Self.wait(for: startTask, atMost: callbackTimeout) == nil }
            await Self.stop(previousStream, with: stopCapture, retryDelay: stopRetryDelay)
            guard startStillRunning, let startTask else { return }
            await startTask.value
            await Self.stop(previousStream, with: stopCapture, retryDelay: stopRetryDelay)
        }
    }

    /// Nothing tracks a stream after clean-up, so a failed stop would leave it capturing: the stop is tried three times.
    /// A stream that is already stopped counts as stopped.
    private static func stop(
        _ stream: SCStream, with stopCapture: (SCStream) async throws -> Void, retryDelay: Duration
    ) async {
        for attempt in 1...3 {
            do {
                try await stopCapture(stream)
                return
            } catch {
                if isAlreadyStopped(error) { return }
                guard attempt < 3 else { return log.error("Capture did not stop: \(error as NSError, privacy: .public)") }
                try? await Task.sleep(for: retryDelay * attempt)
            }
        }
    }

    /// ScreenCaptureKit's answer to a stop of a stream that is not running.
    private static func isAlreadyStopped(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.attemptToStopStreamState.rawValue
    }

    /// A timeout releases the caller but leaves the writer free to finish the recording.
    private static func wait<Failure: Error>(for task: Task<Void, Failure>, atMost limit: Duration) async -> Result<Void, Failure>? {
        await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            let timer = Task {
                try? await Task.sleep(for: limit)
                pending.withLock { $0.take() }?.resume(returning: nil)
            }
            Task {
                let result = await task.result
                pending.withLock { $0.take() }?.resume(returning: result)
                timer.cancel()
            }
        }
    }
}

enum CaptureResolution: Int, CaseIterable {
    case pixels1280 = 1280
    case pixels1440 = 1440
    case pixels1920 = 1920
    case pixels2560 = 2560

    var label: String { "\(rawValue) px" }
}

enum CaptureQuality: Int, CaseIterable {
    case compact = 5
    case standard = 10
    case smooth = 30

    // shortcut: use frame rate presets; custom bitrate needs a different recording pipeline.
    var label: String {
        switch self {
        case .compact: "Compact · 5 fps"
        case .standard: "Standard · 10 fps"
        case .smooth: "Smooth · 30 fps"
        }
    }
}

enum RecorderError: String, LocalizedError {
    case alreadyRecording = "A meeting is already being recorded."
    case notRecording = "There is no active recording to stop."
    case screenPermissionDenied = "Enable screen access for Better Meeting in System Settings, then restart the app."
    case microphonePermissionDenied = "Enable Better Meeting in System Settings → Privacy & Security → Microphone, then try again."
    case noDisplay = "The selected display is unavailable. Choose a connected display in Options."
    case noMicrophone = "The selected microphone is unavailable. Choose a connected microphone in Options."
    case startTimedOut = "The recording did not start. Try again."
    case stopTimedOut = "The recording did not finish saving in time. Check the meeting folder for the file."
    case audioStalled = "The audio encoder could not keep up with the recording. Close other busy apps or check the recording drive, then retry. Any saved audio remains in the meeting folder."
    case noAudio = "No audio was captured before the recording stopped."
    case audioWrite = "Audio could not be saved. Check the recording drive and retry. Any saved audio remains in the meeting folder."

    var errorDescription: String? { rawValue }
}
