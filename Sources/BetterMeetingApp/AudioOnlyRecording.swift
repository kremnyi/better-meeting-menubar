import AVFoundation
import ScreenCaptureKit

/// All writer access is serialized on the capture queue, so samples are appended inline as they arrive.
final class AudioOnlyRecording: @unchecked Sendable {
    private final class Track {
        let input: AVAssetWriterInput
        var pending: [CMSampleBuffer] = []
        var end = CMTime.invalid
        var progressed = ContinuousClock.now
        var finished = false

        init(_ input: AVAssetWriterInput) { self.input = input }
    }

    private let writer: AVAssetWriter
    private let tracks: [SCStreamOutputType: Track]
    private let queue: DispatchQueue
    private var retryScheduled = false
    private var started = false
    private var finishing: Bool { finishContinuation != nil }
    private var finished = false
    private var failure: Error?
    private var finishContinuation: CheckedContinuation<Void, Error>?
    private let onFailure: @Sendable (Error) -> Void
    private let isReady: @Sendable (AVAssetWriterInput) -> Bool
    private let stallLimit: Duration

    init(to url: URL, queue: DispatchQueue, types: [SCStreamOutputType] = [.audio, .microphone],
         isReady: @escaping @Sendable (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData },
         stallLimit: Duration = .seconds(30),
         onFailure: @escaping @Sendable (Error) -> Void) throws {
        self.queue = queue
        self.onFailure = onFailure
        self.isReady = isReady
        self.stallLimit = stallLimit
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        var tracks: [SCStreamOutputType: Track] = [:]
        for type in types {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: type == .microphone ? 1 : 2,
                AVEncoderBitRateKey: type == .microphone ? 48_000 : 64_000
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw RecorderError.audioWrite }
            writer.add(input)
            tracks[type] = Track(input)
        }
        self.tracks = tracks
        guard writer.startWriting() else { throw writer.error ?? RecorderError.audioWrite }
    }

    func append(_ sample: CMSampleBuffer, type: SCStreamOutputType) {
        guard let track = tracks[type] else { return }
        dispatchPrecondition(condition: .onQueue(queue))
        guard !finishing, !finished, failure == nil else { return }
        if !started {
            writer.startSession(atSourceTime: sample.presentationTimeStamp)
            started = true
        }
        // AAC packs a track's buffers back to back, so a source that drops out needs silence to keep its later audio in place.
        let start = sample.presentationTimeStamp
        if track.pending.isEmpty { track.progressed = .now }
        if track.end.isNumeric, start - track.end > CMTime(value: 1, timescale: 20) {
            track.pending += Self.silence(from: track.end, to: start, like: sample)
        }
        track.end = start + sample.duration
        track.pending.append(sample)
        drain()
    }

    /// Pieces of at most one second share one zeroed block, so a long gap does not allocate its full length.
    private static func silence(from start: CMTime, to end: CMTime, like sample: CMSampleBuffer) -> [CMSampleBuffer] {
        guard let format = sample.formatDescription, let description = format.audioStreamBasicDescription,
              description.mFormatID == kAudioFormatLinearPCM else { return [] }
        let rate = Int(description.mSampleRate)
        let buffers = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? Int(description.mChannelsPerFrame) : 1
        let frameBytes = Int(description.mBytesPerFrame) * buffers
        func zeros(_ frames: Int) -> CMBlockBuffer? {
            guard let block = try? CMBlockBuffer(length: frames * frameBytes, flags: .assureMemoryNow),
                  (try? block.fillDataBytes(with: 0)) != nil else { return nil }
            return block
        }
        guard rate > 0, frameBytes > 0, let second = zeros(rate) else { return [] }
        let total = Int(((end - start).seconds * Double(rate)).rounded())
        var pieces: [CMSampleBuffer] = []
        var done = 0
        while done < total {
            let frames = min(rate, total - done)
            guard let data = frames == rate ? second : zeros(frames),
                  let piece = try? CMSampleBuffer(
                      dataBuffer: data, formatDescription: format, numSamples: frames,
                      presentationTimeStamp: start + CMTime(value: CMTimeValue(done), timescale: CMTimeScale(rate)),
                      packetDescriptions: []) else { break }
            pieces.append(piece)
            done += frames
        }
        return pieces
    }

    /// Encoder back-pressure is not a write failure: keep original timestamps and retry without blocking the queue or dropping samples.
    private func drain() {
        guard !finished else { return }
        guard failure == nil else { if finishing { finalize() }; return }
        guard writer.status == .writing else {
            recordFailure(writer.error ?? RecorderError.audioWrite)
            return
        }
        for track in tracks.values where !track.finished {
            var appended = 0
            for buffer in track.pending {
                guard isReady(track.input) else { break }
                guard track.input.append(buffer) else { return recordFailure(writer.error ?? RecorderError.audioWrite) }
                appended += 1
            }
            if appended > 0 {
                track.pending.removeFirst(appended)
                track.progressed = .now
            }
            // A backlog can be old while the encoder is making progress. Time only uninterrupted stalls.
            if !track.pending.isEmpty, track.progressed.duration(to: .now) >= stallLimit {
                return recordFailure(RecorderError.audioStalled)
            }
            // An unused or exhausted track must not stall another track's tail.
            if finishing, track.pending.isEmpty {
                track.input.markAsFinished()
                track.finished = true
            }
        }
        if tracks.values.allSatisfy({ $0.pending.isEmpty }) {
            if finishing { finalize() }
        } else if !retryScheduled {
            retryScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                retryScheduled = false
                drain()
            }
        }
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !finishing, !finished else {
                    continuation.resume(throwing: failure ?? RecorderError.audioWrite)
                    return
                }
                finishContinuation = continuation
                drain()
            }
        }
    }

    private func finalize() {
        guard !finished else { return }
        finished = true
        guard started, writer.status == .writing else {
            // Finishing the inputs of a writer with no session fails it, so its own error would mislead here.
            let error = failure ?? (started ? writer.error ?? RecorderError.audioWrite : RecorderError.noAudio)
            writer.cancelWriting()
            completeFinish(.failure(error))
            return
        }
        for track in tracks.values where !track.finished { track.input.markAsFinished() }
        writer.finishWriting { [self] in
            queue.async { [self] in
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
        for track in tracks.values { track.pending.removeAll() }
        onFailure(error)
        if finishing { finalize() }
    }

    func cancel() {
        queue.async { [self] in
            guard !finished else { return }
            finished = true
            for track in tracks.values { track.pending.removeAll() }
            writer.cancelWriting()
            completeFinish(.failure(failure ?? CancellationError()))
        }
    }
}
