import Accelerate
@preconcurrency import AVFoundation
import Foundation
import os
import WhisperKit

/// Read from the file system because URL resource values can be stale when the file is replaced.
struct AudioStamp: Sendable {
    let size: Int?
    let modified: Date?

    init(of url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        size = (attributes[.size] as? NSNumber)?.intValue
        modified = attributes[.modificationDate] as? Date
    }
}

extension Task where Failure == Error {
    /// Only for work owned by one job. Shared downloads must continue when a job is cancelled.
    func cancellableValue() async throws -> Success {
        try await withTaskCancellationHandler { try await value } onCancel: { cancel() }
    }
}

private struct Waiting<T> {
    var cancelled = false
    var continuation: CheckedContinuation<T, Error>?
}

final class MeetingAudio: Sendable {
    let url: URL
    private let decoder: @Sendable (URL) async throws -> [Float]
    private let decode = OSAllocatedUnfairLock<Task<[Float], Error>?>(initialState: nil)

    /// Decodes with AudioExtractor's track mix, so transcription need not wait for the m4a export.
    init(url: URL, decoder: @escaping @Sendable (URL) async throws -> [Float] = MeetingAudio.decode) {
        self.url = url
        self.decoder = decoder
    }

    /// Cancelling any caller cancels the shared decode for every caller of the job.
    func load() async throws -> [Float] {
        try Task.checkCancellation()
        let url = url
        let decoder = decoder
        let task = decode.withLock { task in
            if let task { return task }
            let started = Task<[Float], Error> { try await decoder(url) }
            task = started
            return started
        }
        let samples = try await task.cancellableValue()
        try Task.checkCancellation()
        return samples
    }

    func discard() {
        decode.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// Audio-only recordings have two independent sources. A retry normally opens audio.m4a,
    /// so look for its original too. Never decode a disabled track or a different-length export.
    func callTracks() async throws -> [Track] {
        let recording: URL
        if url.pathExtension == "mov" {
            recording = url
        } else if url.lastPathComponent == "audio.m4a" {
            recording = MeetingArtifacts.recordingURL(in: url.deletingLastPathComponent())
            guard recording.lastPathComponent == CaptureMode.audioOnly.filename else { return [] }
        } else {
            return []
        }
        let asset = AVURLAsset(url: recording)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 2 else { return [] }
        if recording != url {
            let duration = try await AVURLAsset(url: url).load(.duration).seconds
            guard abs(try await asset.load(.duration).seconds - duration) < 0.5 else { return [] }
        }
        var sources: [Track] = []
        for track in tracks {
            guard try await track.load(.isEnabled) else { return [] }
            let start = try await track.load(.timeRange).start.seconds
            guard start.isFinite else { return [] }
            sources.append(Track(asset: asset, track: track, start: max(0, start)))
        }
        return sources
    }

    struct Track {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let start: Double

        func samples() async throws -> [Float] {
            let seconds = try await track.load(.timeRange).duration.seconds
            return try await MeetingAudio.blocking { isCancelled in
                var samples: [Float] = []
                if seconds.isFinite, seconds > 0 {
                    samples.reserveCapacity((Int(min(seconds, 3_600)) + 1) * WhisperKit.sampleRate)
                }
                try MeetingAudio.readMono(track, in: asset, isCancelled: isCancelled) { samples.append(contentsOf: $0) }
                return samples
            }
        }
    }

    /// ScreenCaptureKit already mixed the microphone into the screen recording.
    /// The separate microphone file can recover speech masked by the other side.
    func screenMicrophone() async throws -> [Float]? {
        guard url.pathExtension == "mp4" || url.lastPathComponent == "audio.m4a" else { return nil }
        let file = url.deletingLastPathComponent().appendingPathComponent(CaptureMode.microphoneFilename)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first,
              try await track.load(.isEnabled) else { return nil }
        return try await Track(asset: asset, track: track, start: 0).samples()
    }

    static func readMono(
        _ track: AVAssetTrack, in asset: AVURLAsset, isCancelled: () -> Bool, consume: (UnsafeBufferPointer<Float>) -> Void
    ) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: WhisperKit.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        guard reader.canAdd(output) else { throw AudioExtractionError.cannotCreateExporter }
        try reader.readAudio(from: output, isCancelled: isCancelled) { list, frames in
            guard let data = list.first?.mData?.assumingMemoryBound(to: Float.self) else {
                throw AudioExtractionError.cannotCreateExporter
            }
            consume(UnsafeBufferPointer(start: data, count: frames))
        }
    }

    /// Cancelling resumes the caller at once; the work runs on unobserved unless it polls `isCancelled`.
    static func blocking<T: Sendable>(_ work: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) throws -> T) async throws -> T {
        let state = OSAllocatedUnfairLock(initialState: Waiting<T>())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { waiting in
                    if !waiting.cancelled { waiting.continuation = continuation }
                    return waiting.cancelled
                }
                if cancelled { return continuation.resume(throwing: CancellationError()) }
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result { try work { state.withLock { $0.cancelled } } }
                    state.withLock { $0.continuation.take() }?.resume(with: result)
                }
            }
        } onCancel: {
            state.withLock { waiting in
                waiting.cancelled = true
                return waiting.continuation.take()
            }?.resume(throwing: CancellationError())
        }
    }

    @Sendable private static func decode(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let allTracks = try await asset.loadTracks(withMediaType: .audio)
        // The m4a export leaves out disabled tracks, keeps the source rate, and has at most two channels.
        var tracks: [AVAssetTrack] = []
        var rate = 0.0
        var channels = 1
        for track in allTracks where try await track.load(.isEnabled) {
            tracks.append(track)
            for description in try await track.load(.formatDescriptions) {
                guard let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { continue }
                rate = max(rate, format.mSampleRate)
                channels = max(channels, Int(format.mChannelsPerFrame))
            }
        }
        guard !tracks.isEmpty else { throw AudioExtractionError.cannotCreateExporter }
        let seconds = try await asset.load(.duration).seconds
        let mix = AudioExtractor.mix(for: url, tracks: allTracks)
        let (readTracks, readRate, readChannels) = (tracks, rate > 0 ? rate : 48_000, min(channels, 2))
        return try await blocking { isCancelled in
            try read(asset, tracks: readTracks, mix: mix, rate: readRate, channels: readChannels,
                     seconds: seconds.isFinite ? seconds : 0, isCancelled: isCancelled)
        }
    }

    private static func read(
        _ asset: AVURLAsset, tracks: [AVAssetTrack], mix: AVAudioMix?, rate: Double, channels: Int,
        seconds: Double, isCancelled: @Sendable () -> Bool
    ) throws -> [Float] {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))
        else { throw AudioExtractionError.cannotCreateExporter }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: format.settings)
        output.audioMix = mix
        guard reader.canAdd(output) else { throw AudioExtractionError.cannotCreateExporter }

        let sampleRate = Double(WhisperKit.sampleRate)
        var samples: [Float] = []
        // Grown by appends, the array would briefly hold two copies of a long meeting while reallocating.
        samples.reserveCapacity(Int(seconds * sampleRate) + WhisperKit.sampleRate)
        if rate == sampleRate, channels == 1 {
            try reader.readAudio(from: output, isCancelled: isCancelled) { list, frames in
                guard list.count == 1, let data = list[0].mData?.assumingMemoryBound(to: Float.self)
                else { throw AudioExtractionError.cannotCreateExporter }
                samples.append(contentsOf: UnsafeBufferPointer(start: data, count: frames))
            }
            return samples
        }
        guard let monoFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let outputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let converter = AVAudioConverter(from: monoFormat, to: outputFormat),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: Constants.defaultAudioReadFrameSize),
              let monoData = mono.floatChannelData?[0] else {
            throw AudioExtractionError.cannotCreateExporter
        }
        let maxOutFrames = AVAudioFrameCount((sampleRate * Double(Constants.defaultAudioReadFrameSize) / rate).rounded(.up)) + 16
        guard let resampled = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: maxOutFrames),
              let resampledData = resampled.floatChannelData?[0] else {
            throw AudioExtractionError.cannotCreateExporter
        }
        // WhisperKit resamples each 10-minute window of its m4a decode alone; flush and reset at the same frames.
        let window = AVAudioFramePosition(600 * rate)
        var position: AVAudioFramePosition = 0
        var maxOriginalPeak: Float = 0
        func flush(resetConverter: Bool) throws {
            guard mono.frameLength > 0 else {
                if resetConverter { converter.reset() }
                return
            }
            defer {
                mono.frameLength = 0
                maxOriginalPeak = 0
                if resetConverter { converter.reset() }
            }
            if channels > 1 {
                // Match WhisperKit's AudioProcessor.convertToMono(.sumChannels(nil)) peak preservation.
                var monoPeak: Float = 0
                vDSP_maxmgv(monoData, 1, &monoPeak, vDSP_Length(mono.frameLength))
                var scale = maxOriginalPeak / max(monoPeak, 0.0001)
                vDSP_vsmul(monoData, 1, &scale, monoData, 1, vDSP_Length(mono.frameLength))
            }
            if rate == sampleRate {
                samples.append(contentsOf: UnsafeBufferPointer(start: monoData, count: Int(mono.frameLength)))
                return
            }
            let expected = max(1, (sampleRate * Double(mono.frameLength) / rate).rounded(.toNearestOrEven))
            resampled.frameLength = 0
            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: resampled, error: &conversionError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return mono
            }
            if status == .error, let conversionError { throw conversionError }
            let produced = min(Int(resampled.frameLength), Int(expected))
            if produced > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: resampledData, count: produced))
            }
            // Reset converter between buffers to match WhisperKit's per-chunk resampleAudio behavior.
            converter.reset()
        }
        try reader.readAudio(from: output, isCancelled: isCancelled) { list, frames in
            guard list.count == channels else { throw AudioExtractionError.cannotCreateExporter }
            var offset = 0
            while offset < frames {
                let toWindowEnd = Int(window - position % window)
                let room = Int(mono.frameCapacity - mono.frameLength)
                let count = min(frames - offset, room, toWindowEnd)
                let dst = monoData + Int(mono.frameLength)
                guard let ch0 = list[0].mData?.assumingMemoryBound(to: Float.self) else {
                    throw AudioExtractionError.cannotCreateExporter
                }
                if channels == 1 {
                    dst.update(from: ch0 + offset, count: count)
                } else {
                    var peak: Float = 0
                    vDSP_maxmgv(ch0 + offset, 1, &peak, vDSP_Length(count))
                    if peak > maxOriginalPeak { maxOriginalPeak = peak }
                    dst.update(from: ch0 + offset, count: count)
                    for channel in 1..<channels {
                        guard let source = list[channel].mData?.assumingMemoryBound(to: Float.self) else {
                            throw AudioExtractionError.cannotCreateExporter
                        }
                        vDSP_maxmgv(source + offset, 1, &peak, vDSP_Length(count))
                        if peak > maxOriginalPeak { maxOriginalPeak = peak }
                        vDSP_vadd(dst, 1, source + offset, 1, dst, 1, vDSP_Length(count))
                    }
                }
                mono.frameLength += AVAudioFrameCount(count)
                offset += count
                position += AVAudioFramePosition(count)
                let atWindowEnd = position % window == 0
                if mono.frameLength == mono.frameCapacity || atWindowEnd { try flush(resetConverter: atWindowEnd) }
            }
        }
        try flush(resetConverter: true)
        return samples
    }
}

extension AVAssetReader {
    func readAudio(
        from output: AVAssetReaderOutput, isCancelled: () -> Bool,
        consume: (UnsafeMutableAudioBufferListPointer, Int) throws -> Void
    ) throws {
        output.alwaysCopiesSampleData = false
        add(output)
        guard startReading() else { throw error ?? AudioExtractionError.cannotCreateExporter }
        defer { cancelReading() }
        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled() { throw CancellationError() }
            let frames = buffer.numSamples
            guard frames > 0 else { continue }
            try buffer.withAudioBufferList { list, _ in
                guard list.allSatisfy({ Int($0.mDataByteSize) / MemoryLayout<Float>.size >= frames })
                else { throw AudioExtractionError.cannotCreateExporter }
                try consume(list, frames)
            }
        }
        if status == .failed { throw error ?? AudioExtractionError.cannotCreateExporter }
    }
}
