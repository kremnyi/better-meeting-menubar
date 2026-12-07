import AVFoundation
import CoreMedia
import VideoToolbox
import XCTest
@testable import BetterMeetingApp

/// The app's encoder fails without the media engine, so tests that run it skip on a Mac or runner that has none.
func requireHardwareHEVCEncoder() throws {
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
        allocator: nil, width: 320, height: 192, codecType: kCMVideoCodecType_HEVC,
        encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
        imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
        compressionSessionOut: &session)
    if let session { VTCompressionSessionInvalidate(session) }
    try XCTSkipUnless(status == noErr, "No hardware HEVC encoder here")
}

/// Builds small recordings shaped like the ones ScreenCaptureKit writes: one HEVC video track and stereo AAC audio.
enum SyntheticRecording {
    /// Noise frames by default, so the source is far above any bitrate cap and a re-encode has something to remove.
    static func make(
        at url: URL, seconds: Double = 4, frameRate: Int32 = 10, size: (Int, Int) = (320, 192),
        videoBitRate: Int = 3_000_000, audioTracks: Int = 1, comment: String? = nil, noise: Bool = true
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        // ffmpeg writes its comment as an iTunes atom, which only a QuickTime container can hold here.
        let writer = try AVAssetWriter(outputURL: url, fileType: comment == nil ? .mp4 : .mov)
        if let comment {
            let item = AVMutableMetadataItem()
            item.identifier = .iTunesMetadataUserComment
            item.value = comment as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata = [item]
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.0, AVVideoHeightKey: size.1,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: videoBitRate],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.0, kCVPixelBufferHeightKey as String: size.1,
        ])
        writer.add(video)
        var audioInputs: [AVAssetWriterInput] = []
        for _ in 0..<audioTracks {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 246_000,
            ])
            writer.add(input)
            audioInputs.append(input)
        }
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        // A tone through a PCM reader gives sample buffers the AAC inputs can take.
        let tone = url.deletingLastPathComponent().appendingPathComponent("tone-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: tone) }
        try writeTone(to: tone, seconds: seconds)
        let toneAsset = AVURLAsset(url: tone)
        let reader = try AVAssetReader(asset: toneAsset)
        let output = AVAssetReaderTrackOutput(track: try await toneAsset.loadTracks(withMediaType: .audio)[0], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var tones: [CMSampleBuffer] = []
        while let sample = output.copyNextSampleBuffer() { tones.append(sample) }

        // The writer interleaves its inputs, so each one is fed from its own queue as it asks for more.
        let total = Int(seconds * Double(frameRate))
        let queue = DispatchQueue(label: "SyntheticRecording")
        final class Counter: @unchecked Sendable { var value = 0 }
        let frames = Counter()
        let videoDone = AsyncStream<Void>.makeStream()
        nonisolated(unsafe) let pool = adaptor
        video.requestMediaDataWhenReady(on: queue) {
            while video.isReadyForMoreMediaData {
                guard frames.value < total else {
                    video.markAsFinished()
                    videoDone.continuation.finish()
                    return
                }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool.pixelBufferPool!, &buffer)
                let pixels = buffer!
                CVPixelBufferLockBaseAddress(pixels, [])
                if let base = CVPixelBufferGetBaseAddress(pixels) {
                    var generator = SystemRandomNumberGenerator()
                    let words = base.assumingMemoryBound(to: UInt64.self)
                    for index in 0..<CVPixelBufferGetDataSize(pixels) / 8 { words[index] = noise ? generator.next() : 0x8080_8080_8080_8080 }
                }
                CVPixelBufferUnlockBaseAddress(pixels, [])
                pool.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frames.value), timescale: frameRate))
                frames.value += 1
            }
        }
        var audioDone: [AsyncStream<Void>] = []
        for input in audioInputs {
            let done = AsyncStream<Void>.makeStream()
            audioDone.append(done.stream)
            let next = Counter()
            nonisolated(unsafe) let samples = tones
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    guard next.value < samples.count else {
                        input.markAsFinished()
                        done.continuation.finish()
                        return
                    }
                    input.append(samples[next.value])
                    next.value += 1
                }
            }
        }
        for await _ in videoDone.stream {}
        for stream in audioDone { for await _ in stream {} }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    }

    private static func writeTone(to url: URL, seconds: Double) throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let frames = AVAudioFrameCount(seconds * 48_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for frame in 0..<Int(frames) {
            let value = Int16(8000 * sin(Double(frame) * 2 * .pi * 440 / 48_000))
            samples[frame * 2] = value
            samples[frame * 2 + 1] = value
        }
        try file.write(from: buffer)
    }
}

final class VideoCompressionTests: XCTestCase {
    private var folder: URL!
    private let cap = VideoCompressor.Settings(videoBitRate: 150_000)

    override func setUp() {
        folder = makeTempRoot("VideoCompression")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func recording(
        named name: String = "recording.mp4", seconds: Double = 4, videoBitRate: Int = 3_000_000,
        audioTracks: Int = 1, comment: String? = nil
    ) async throws -> URL {
        let url = folder.appendingPathComponent(name)
        try await SyntheticRecording.make(
            at: url, seconds: seconds, videoBitRate: videoBitRate, audioTracks: audioTracks, comment: comment)
        return url
    }

    private func size(_ url: URL) -> Int64 {
        Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0)
    }

    private func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter(VideoCompressor.isTemporary)
    }

    /// An encoder that lets the test write whatever it wants to the temporary file.
    private func encoder(_ write: @escaping @Sendable (URL, URL) async throws -> Void) -> VideoCompressor.Encoder {
        { source, destination, _ in
            try await write(source, destination)
            return try await VideoCompressor.frameCount(of: destination)
        }
    }

    func testReplacesTheRecordingWithASmallerVerifiedCopy() async throws {
        try requireHardwareHEVCEncoder()
        let url = try await recording(audioTracks: 2)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: url.path)
        let before = size(url)

        let outcome = try await VideoCompressor.compress(url, settings: cap)

        guard case .replaced(let was, let now) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(was, before)
        XCTAssertEqual(now, size(url))
        XCTAssertLessThan(Double(now), Double(before) * 0.85)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, date)
        XCTAssertEqual(attributes[.creationDate] as? Date, date)
        XCTAssertEqual(leftovers(), [])

        let asset = AVURLAsset(url: url)
        let video = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(video.count, 1)
        let naturalSize = try await video[0].load(.naturalSize)
        let frameRate = try await video[0].load(.nominalFrameRate)
        XCTAssertEqual(naturalSize, CGSize(width: 320, height: 192))
        XCTAssertEqual(Double(frameRate), 10, accuracy: 0.5)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2)
        let format = try await audio[0].load(.formatDescriptions)[0]
        let description = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
        XCTAssertEqual(description.mChannelsPerFrame, 2)
        XCTAssertEqual(description.mSampleRate, 48_000)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.3)
        let frames = try await VideoCompressor.frameCount(of: url)
        XCTAssertEqual(frames, 40)
        let tagged = await VideoCompressor.isCompressed(url)
        XCTAssertTrue(tagged)

        // A second run finds the tag and changes nothing.
        let bytes = try Data(contentsOf: url)
        let again = try await VideoCompressor.compress(url, settings: cap)
        XCTAssertEqual(again, .skipped(.alreadyCompressed))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testSkipsAFileTheUserAlreadyReEncodedByHand() async throws {
        let url = try await recording(comment: "bm-reencode-x265-crf24")
        let bytes = try Data(contentsOf: url)
        let tagged = await VideoCompressor.isCompressed(url)
        XCTAssertTrue(tagged)
        let outcome = try await VideoCompressor.compress(url, settings: cap)
        XCTAssertEqual(outcome, .skipped(.alreadyCompressed))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let plain = try await recording(named: "other.mp4")
        let untagged = await VideoCompressor.isCompressed(plain)
        XCTAssertFalse(untagged)
    }

    func testSkipsASourceThatIsAlreadyNearTheTargetBitRate() async throws {
        let url = folder.appendingPathComponent("recording.mp4")
        try await SyntheticRecording.make(at: url, videoBitRate: 100_000, noise: false)
        let bytes = try Data(contentsOf: url)
        let outcome = try await VideoCompressor.compress(url, settings: cap)
        XCTAssertEqual(outcome, .skipped(.lowBitRate))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testSkipsAFileWithoutVideo() async throws {
        let source = try await recording(named: "x.mp4")
        let session = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetAppleM4A))
        let audioOnly = folder.appendingPathComponent("a.m4a")
        try await session.export(to: audioOnly, as: .m4a)
        let outcome = try await VideoCompressor.compress(audioOnly, settings: cap)
        XCTAssertEqual(outcome, .skipped(.noVideo))
    }

    func testKeepsTheOriginalWhenTheCopyIsNotSmallEnough() async throws {
        let url = try await recording()
        let bytes = try Data(contentsOf: url)
        let outcome = try await VideoCompressor.compress(
            url, settings: cap, encoder: encoder { source, destination in
                try FileManager.default.copyItem(at: source, to: destination)
            })
        guard case .skipped(.notSmaller(let before, let after)) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(before, after)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    func testKeepsTheOriginalWhenTheCopyIsTooShort() async throws {
        let url = try await recording()
        let bytes = try Data(contentsOf: url)
        let short = folder.appendingPathComponent("short.mp4")
        try await SyntheticRecording.make(at: short, seconds: 1, videoBitRate: 100_000)
        do {
            _ = try await VideoCompressor.compress(url, settings: cap, encoder: encoder { _, destination in
                try FileManager.default.copyItem(at: short, to: destination)
            })
            XCTFail("A one second copy of a four second recording must fail.")
        } catch let error as VideoCompressor.Failure {
            guard case .verification(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("length"), reason)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    func testKeepsTheOriginalWhenTheCopyLostAnAudioTrack() async throws {
        let url = try await recording(audioTracks: 2)
        let bytes = try Data(contentsOf: url)
        let fewer = folder.appendingPathComponent("fewer.mp4")
        try await SyntheticRecording.make(at: fewer, seconds: 4, videoBitRate: 100_000, audioTracks: 1)
        do {
            _ = try await VideoCompressor.compress(url, settings: cap, encoder: encoder { _, destination in
                try FileManager.default.copyItem(at: fewer, to: destination)
            })
            XCTFail("A copy with one audio track instead of two must fail.")
        } catch let error as VideoCompressor.Failure {
            guard case .verification(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("audio tracks"), reason)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    func testKeepsTheOriginalWhenTheFrameCountDiffers() async throws {
        let url = try await recording()
        let bytes = try Data(contentsOf: url)
        let small = folder.appendingPathComponent("small.mp4")
        try await SyntheticRecording.make(at: small, videoBitRate: 100_000)
        do {
            _ = try await VideoCompressor.compress(url, settings: cap, encoder: { _, destination, _ in
                try FileManager.default.copyItem(at: small, to: destination)
                return 41
            })
            XCTFail("An encoder that miscounts frames must fail.")
        } catch let error as VideoCompressor.Failure {
            guard case .verification(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("frames"), reason)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testKeepsTheOriginalWhenTheCopyIsTruncated() async throws {
        let url = try await recording()
        let bytes = try Data(contentsOf: url)
        let small = folder.appendingPathComponent("small.mp4")
        try await SyntheticRecording.make(at: small, videoBitRate: 100_000)
        let whole = try Data(contentsOf: small)
        do {
            _ = try await VideoCompressor.compress(url, settings: cap, encoder: { _, destination, _ in
                try whole.prefix(whole.count / 2).write(to: destination)
                return 40
            })
            XCTFail("A truncated copy must not pass.")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    func testACancelKeepsTheOriginalAndRemovesTheTemporaryFile() async throws {
        let url = try await recording()
        let bytes = try Data(contentsOf: url)
        do {
            _ = try await VideoCompressor.compress(url, settings: cap, encoder: { _, destination, _ in
                try Data(count: 1000).write(to: destination)
                throw CancellationError()
            })
            XCTFail("The cancel must reach the caller.")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    func testStartRemovesTemporaryFilesAFailedJobLeftBehind() async throws {
        let url = try await recording(comment: VideoCompressor.tag)
        let stale = folder.appendingPathComponent(".video-DEAD.mp4")
        let marker = folder.appendingPathComponent(VideoCompression.pendingMarkerName)
        let audio = folder.appendingPathComponent(".audio-DEAD.m4a")
        for file in [stale, marker, audio] { try Data(count: 10).write(to: file) }
        _ = try await VideoCompressor.compress(url, settings: cap)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "The pending marker is not a temporary file.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path), "Only AudioExtractor removes its own files.")
    }

    /// A cancel that lands while the hardware encoder works must end the job without a crash or a hang, and leave no file.
    /// AVFoundation forbids cancelling the reader and writer under a running pump, so many cancels at many moments run.
    func testCancellingARealEncodeEndsItAndLeavesNoFile() async throws {
        try requireHardwareHEVCEncoder()
        let source = folder.appendingPathComponent("big.mp4")
        try await SyntheticRecording.make(at: source, seconds: 30, frameRate: 30, size: (640, 360), videoBitRate: 6_000_000)
        var cancelled = 0
        for (index, delay) in [0.15, 0.3, 0.45, 0.6, 0.8, 1.0, 1.3, 1.7].enumerated() {
            let destination = folder.appendingPathComponent("cancelled-\(index).mp4")
            let job = Task { try await VideoCompressor.transcode(source, destination, cap) }
            try await Task.sleep(for: .seconds(delay))
            job.cancel()
            let ended = expectation(description: "The encode ended after a cancel at \(delay) s")
            Task { _ = await job.result; ended.fulfill() }
            await fulfillment(of: [ended], timeout: 30)
            if case .success = await job.result { continue } // Finished before the cancel landed.
            cancelled += 1
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "A cancelled encode leaves no file")
        }
        XCTAssertGreaterThanOrEqual(cancelled, 3, "Most cancels must land while the encoder works")
    }
}

@MainActor
final class VideoCompressionQueueTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = makeTempRoot("VideoCompressionQueue")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func meeting(_ name: String = "2026-01-01 10.00.00 — A", file: String = "recording.mp4") throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 100).write(to: folder.appendingPathComponent(file))
        return folder.standardizedFileURL
    }

    private func marked(_ folder: URL) -> Bool { VideoCompression.isPending(folder) }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var starts: [URL] = []
        private var running = 0
        private(set) var overlapped = false
        private var cancelled = 0
        var cancels: Int { lock.withLock { cancelled } }
        func noteCancel() { lock.withLock { cancelled += 1 } }
        var calls: [URL] { lock.withLock { starts } }
        func begin(_ url: URL) { lock.withLock { starts.append(url); running += 1; if running > 1 { overlapped = true } } }
        func end() { lock.withLock { running -= 1 } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    }

    private func queue(
        log: Log = Log(), busy: Flag = Flag(false), outcome: VideoCompressor.Outcome = .replaced(before: 100, after: 40)
    ) -> VideoCompression {
        let queue = VideoCompression()
        queue.pollInterval = .milliseconds(10)
        queue.isBusy = { busy.value }
        queue.isTranscribed = { _ in true }
        queue.compress = { url in
            log.begin(url)
            defer { log.end() }
            try await Task.sleep(for: .milliseconds(20))
            return outcome
        }
        return queue
    }

    func testAFinishedTranscriptQueuesTheVideoAndTheMarkerGoesWhenTheJobEnds() async throws {
        let folder = try meeting()
        let log = Log()
        let compression = queue(log: log)
        compression.enqueue(folder)
        XCTAssertTrue(marked(folder), "The marker is written before the job runs, so a crash resumes it.")
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [folder.appendingPathComponent("recording.mp4")])
        XCTAssertFalse(marked(folder))
        XCTAssertEqual(compression.outcomes[folder], .replaced(before: 100, after: 40))
        XCTAssertTrue(compression.isIdle)
    }

    func testTurnedOffQueuesNothing() async throws {
        let folder = try meeting()
        let log = Log()
        let compression = queue(log: log)
        compression.isEnabled = { false }
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertFalse(marked(folder))
    }

    func testAnAudioOnlyMeetingHasNoVideoToShrink() async throws {
        let folder = try meeting(file: "recording.mov")
        let log = Log()
        let compression = queue(log: log)
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertFalse(marked(folder))
    }

    func testMeetingsRunOneAtATimeInOrder() async throws {
        let first = try meeting("2026-01-01 10.00.00 — A")
        let second = try meeting("2026-01-02 10.00.00 — B")
        let log = Log()
        let compression = queue(log: log)
        compression.enqueue(first)
        compression.enqueue(second)
        compression.enqueue(first)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.map { $0.deletingLastPathComponent() }, [first, second])
        XCTAssertFalse(log.overlapped)
    }

    func testWaitsWhileTheMacIsRecordingOrTranscribing() async throws {
        let folder = try meeting()
        let log = Log()
        let busy = Flag(true)
        let compression = queue(log: log, busy: busy)
        compression.enqueue(folder)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log.calls, [])
        XCTAssertTrue(marked(folder))
        busy.value = false
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertFalse(marked(folder))
    }

    func testARunningJobIsCancelledWhenAnotherJobNeedsTheMacAndRunsAgainAfterwards() async throws {
        let folder = try meeting()
        let busy = Flag(false)
        let log = Log()
        let compression = VideoCompression()
        compression.pollInterval = .milliseconds(10)
        compression.isBusy = { busy.value }
        compression.isTranscribed = { _ in true }
        compression.compress = { url in
            log.begin(url)
            defer { log.end() }
            if log.calls.count == 1 {
                do { try await Task.sleep(for: .seconds(30)) } catch { log.noteCancel(); throw error }
            }
            return .replaced(before: 100, after: 40)
        }
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        busy.value = true
        while log.cancels == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(marked(folder), "A cancelled job keeps its marker.")
        XCTAssertEqual(log.calls.count, 1)
        busy.value = false
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 2)
        XCTAssertFalse(marked(folder))
    }

    func testAMeetingStillTranscribingIsLeftAloneAndFoundAgainAtTheNextLaunch() async throws {
        let folder = try meeting()
        let log = Log()
        let transcribing = Flag(true)
        let compression = queue(log: log)
        compression.isTranscribed = { _ in !transcribing.value }
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertTrue(marked(folder))

        transcribing.value = false
        let relaunched = queue(log: log)
        relaunched.resume(in: root, delay: .zero)
        await relaunched.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertFalse(marked(folder))
    }

    func testTheNextLaunchResumesAJobThatDiedAndCleansItsTemporaryFile() async throws {
        let dead = try meeting("2026-01-01 10.00.00 — A")
        let clean = try meeting("2026-01-02 10.00.00 — B")
        try Data().write(to: dead.appendingPathComponent(VideoCompression.pendingMarkerName))
        let stale = dead.appendingPathComponent(".video-\(UUID().uuidString).mp4")
        try Data(count: 1000).write(to: stale)
        let log = Log()
        let compression = queue(log: log)
        compression.resume(in: root, delay: .zero)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [dead.appendingPathComponent("recording.mp4")], "Only the marked meeting is resumed.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertFalse(marked(dead))
        XCTAssertFalse(marked(clean))
    }

    func testAFailedJobEndsItsMarkerSoItDoesNotRepeatAtEveryLaunch() async throws {
        let folder = try meeting()
        let compression = VideoCompression()
        compression.isTranscribed = { _ in true }
        compression.compress = { _ in throw VideoCompressor.Failure.verification("test") }
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertFalse(marked(folder))
        XCTAssertNotNil(compression.failures[folder])
    }

    func testTurningTheOptionOffStopsTheListWithoutRemovingMarkers() async throws {
        let folder = try meeting()
        let log = Log()
        let enabled = Flag(true)
        let busy = Flag(true)
        let compression = queue(log: log, busy: busy)
        compression.isEnabled = { enabled.value }
        compression.enqueue(folder)
        enabled.value = false
        busy.value = false
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertTrue(marked(folder), "Turning it back on finds the meeting again.")
    }

    func testAReplacedRecordingTellsTheAppToRefreshTheStorageTotal() async throws {
        let folder = try meeting()
        let compression = queue()
        var refreshes = 0
        compression.didReplace = { refreshes += 1 }
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(refreshes, 1)

        let skipped = try meeting("2026-01-02 10.00.00 — B")
        let unchanged = queue(outcome: .skipped(.alreadyCompressed))
        unchanged.didReplace = { refreshes += 1 }
        unchanged.enqueue(skipped)
        await unchanged.waitUntilIdle()
        XCTAssertEqual(refreshes, 1, "A skipped file did not change")
    }

    func testAFileThatCouldNotShrinkIsNotEncodedAgainByALaterTranscript() async throws {
        let folder = try meeting()
        let log = Log()
        let compression = queue(log: log, outcome: .skipped(.notSmaller(before: 100, after: 95)))
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertFalse(marked(folder))
        compression.enqueue(folder) // Re-transcribe saves a transcript again.
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertFalse(marked(folder))
    }

    func testTheOptionIsOnByDefaultAndASavedTranscriptQueuesTheVideo() async throws {
        let (defaults, suite, tempRoot) = try makeTempDefaults("VideoOption")
        defer { removeTempDefaults(defaults, suite: suite, root: tempRoot) }
        let model = makeModel(defaults)
        XCTAssertTrue(model.compressesVideo)
        let log = Log()
        model.videoCompression.compress = { url in log.begin(url); log.end(); return .replaced(before: 2, after: 1) }
        model.videoCompression.isTranscribed = { _ in true }
        let folder = tempRoot.appendingPathComponent("2026-01-01 10.00.00 — A", isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 10).write(to: folder.appendingPathComponent("recording.mp4"))

        model.transcriptSaved(in: folder)
        await model.videoCompression.waitUntilIdle()
        XCTAssertEqual(log.calls, [folder.appendingPathComponent("recording.mp4")])

        model.compressesVideo = false
        XCTAssertEqual(defaults.object(forKey: "compressVideo") as? Bool, false)
        model.transcriptSaved(in: folder)
        await model.videoCompression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1, "Turned off, a saved transcript queues nothing")
        XCTAssertFalse(VideoCompression.isPending(folder))
        XCTAssertFalse(makeModel(defaults).compressesVideo, "The choice is kept")
    }

    func testTurningTheOptionOffDuringAJobCancelsItAndKeepsTheMarker() async throws {
        let folder = try meeting()
        let log = Log()
        let enabled = Flag(true)
        let compression = VideoCompression()
        compression.pollInterval = .milliseconds(10)
        compression.isEnabled = { enabled.value }
        compression.isTranscribed = { _ in true }
        compression.compress = { url in
            log.begin(url)
            defer { log.end() }
            do { try await Task.sleep(for: .seconds(30)) } catch { log.noteCancel(); throw error }
            return .replaced(before: 100, after: 40)
        }
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        enabled.value = false
        await compression.waitUntilIdle()
        XCTAssertEqual(log.cancels, 1)
        XCTAssertTrue(marked(folder), "Turning the option back on finds the meeting again.")
    }

    func testARenameDuringAJobMovesTheMarkerAndQueuesTheNewFolder() async throws {
        let folder = try meeting("2026-01-01 10.00.00 — Old")
        let log = Log()
        let compression = VideoCompression()
        compression.pollInterval = .milliseconds(10)
        compression.isTranscribed = { _ in true }
        compression.compress = { url in
            log.begin(url)
            defer { log.end() }
            if log.calls.count == 1 {
                do { try await Task.sleep(for: .seconds(30)) } catch { log.noteCancel(); throw error }
            }
            return .replaced(before: 100, after: 40)
        }
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        compression.cancelJob(in: folder)
        let renamed = root.appendingPathComponent("2026-01-01 10.00.00 — New", isDirectory: true).standardizedFileURL
        try FileManager.default.moveItem(at: folder, to: renamed)
        compression.requeueIfPending(renamed)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.cancels, 1)
        XCTAssertEqual(log.calls.last, renamed.appendingPathComponent("recording.mp4"))
        XCTAssertFalse(marked(renamed))
        XCTAssertEqual(compression.outcomes[renamed], .replaced(before: 100, after: 40))
    }

    func testResumeLeavesTheRunningMeetingAlone() async throws {
        let folder = try meeting()
        let log = Log()
        let compression = VideoCompression()
        compression.pollInterval = .milliseconds(10)
        compression.isTranscribed = { _ in true }
        compression.compress = { url in
            log.begin(url)
            defer { log.end() }
            try await Task.sleep(for: .milliseconds(300))
            return .replaced(before: 100, after: 40)
        }
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let temporary = folder.appendingPathComponent(".video-\(UUID().uuidString).mp4")
        try Data(count: 10).write(to: temporary)
        compression.resume(in: root, delay: .zero) // The option went off and on again while the job ran.
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path), "The running job's file is not removed")
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1)
    }

    func testTheDefaultGuardsHoldBackAMeetingThatIsNotTranscribedAndLetATranscribedOneThrough() async throws {
        let (defaults, suite, tempRoot) = try makeTempDefaults("VideoGuards")
        defer { removeTempDefaults(defaults, suite: suite, root: tempRoot) }
        let model = makeModel(defaults)
        let folder = try MeetingArtifacts.createDirectory(in: tempRoot, title: "Guards", recordedAt: Date())
        try Data(count: 10).write(to: folder.appendingPathComponent("recording.mp4"))
        let isTranscribed = model.videoCompression.isTranscribed
        XCTAssertFalse(isTranscribed(folder), "A recording with no transcript still needs transcription")

        try MeetingArtifacts.write(
            title: "Guards", recordedAt: Date(), duration: 1, segments: [], titleWasProvided: true,
            speechSettings: SpeechSettings(engine: .whisper, speakerLabels: false), to: folder)
        XCTAssertTrue(isTranscribed(folder))
        _ = MeetingArtifacts.beginAttempt(in: folder)
        XCTAssertFalse(isTranscribed(folder), "A leftover attempt marker means a job is running or died")
        MeetingArtifacts.endAttempt(in: folder, deaths: 0, succeeded: true)

        let isBusy = model.videoCompression.isBusy
        XCTAssertFalse(isBusy())
        model.processing.phase = .transcribing
        XCTAssertTrue(isBusy(), "A transcription job holds compression back")
        model.processing.phase = nil
    }
}
