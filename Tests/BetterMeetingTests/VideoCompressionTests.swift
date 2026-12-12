import AVFoundation
import CoreMedia
import os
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
        at url: URL, seconds: Int = 4, frameRate: Int32 = 10, size: (Int, Int) = (320, 192),
        videoBitRate: Int = 3_000_000, audioTracks: Int = 1, comment: String? = nil, noise: Bool = true
    ) async throws {
        precondition(seconds > 0 && frameRate > 0)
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
        for _ in 0..<audioTracks {
            writer.add(AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 246_000,
            ]))
        }
        let started = writer.startWriting()
        XCTAssertTrue(started)
        guard started else { throw writer.error ?? AVError(.unknown) }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let tone = try toneBlock()
        let data = try XCTUnwrap(tone.dataBuffer)
        let format = try XCTUnwrap(tone.formatDescription)

        // The writer can block one track until another advances. Feed each ready input in turn.
        var tracks = writer.inputs.map { (input: $0, next: 0, rate: $0 === video ? frameRate : 10) }
        while !tracks.isEmpty {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? AVError(.unknown) }
            var advanced = false
            for i in tracks.indices.reversed() where tracks[i].input.isReadyForMoreMediaData {
                let (input, index, rate) = tracks[i]
                let time = CMTime(value: CMTimeValue(index), timescale: rate)
                let appended: Bool
                if input === video {
                    var buffer: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                    let pixels = try XCTUnwrap(buffer)
                    CVPixelBufferLockBaseAddress(pixels, [])
                    if let base = CVPixelBufferGetBaseAddress(pixels) {
                        let size = CVPixelBufferGetDataSize(pixels)
                        if noise { arc4random_buf(base, size) } else { memset(base, 0x80, size) }
                    }
                    CVPixelBufferUnlockBaseAddress(pixels, [])
                    appended = adaptor.append(pixels, withPresentationTime: time)
                } else {
                    let sample = try CMSampleBuffer(dataBuffer: data, formatDescription: format,
                        numSamples: tone.numSamples, presentationTimeStamp: time, packetDescriptions: [])
                    if index == 0 { XCTAssertTrue(CMSampleBufferDataIsReady(sample)) }
                    appended = input.append(sample)
                }
                guard appended else { throw writer.error ?? AVError(.unknown) }
                advanced = true
                tracks[i].next += 1
                if tracks[i].next == seconds * Int(rate) {
                    input.markAsFinished()
                    tracks.remove(at: i)
                }
            }
            if !advanced { try await Task.sleep(for: .milliseconds(1)) }
        }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    }

    // 100 ms holds 44 complete cycles, so every block can share the same PCM data.
    private static func toneBlock() throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
        let frames: AVAudioFrameCount = 4_800
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for frame in 0..<Int(frames) {
            let value = Int16(8000 * sin(Double(frame) * 2 * .pi * 440 / 48_000))
            samples[frame * 2] = value
            samples[frame * 2 + 1] = value
        }
        return try audioSampleBuffer(buffer)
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

    private func recording(named name: String = "recording.mp4", audioTracks: Int = 1, comment: String? = nil) async throws -> URL {
        let url = folder.appendingPathComponent(name)
        try await SyntheticRecording.make(at: url, audioTracks: audioTracks, comment: comment)
        return url
    }

    private func size(_ url: URL) -> Int64 {
        Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0)
    }

    private func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter(VideoCompressor.isTemporary)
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
            url, settings: cap, encoder: { source, destination, _ in
                try FileManager.default.copyItem(at: source, to: destination)
                return try await VideoCompressor.frameCount(of: destination)
            })
        guard case .skipped(.notSmaller(let before, let after)) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(before, after)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    private func expectVerificationFailure(
        _ expected: String, message: String, sourceTracks: Int = 1, copySeconds: Int = 4, reportedFrames: Int? = nil
    ) async throws {
        let url = try await recording(audioTracks: sourceTracks)
        let bytes = try Data(contentsOf: url)
        do {
            _ = try await VideoCompressor.compress(url, settings: cap, encoder: { _, destination, _ in
                try await SyntheticRecording.make(at: destination, seconds: copySeconds, videoBitRate: 100_000)
                if let reportedFrames { return reportedFrames }
                return try await VideoCompressor.frameCount(of: destination)
            })
            XCTFail(message)
        } catch let error as VideoCompressor.Failure {
            guard case .verification(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains(expected), reason)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(leftovers(), [])
    }

    func testKeepsTheOriginalWhenTheCopyIsTooShort() async throws {
        try await expectVerificationFailure(
            "length", message: "A one second copy of a four second recording must fail.", copySeconds: 1)
    }

    func testKeepsTheOriginalWhenTheCopyLostAnAudioTrack() async throws {
        try await expectVerificationFailure(
            "audio tracks", message: "A copy with one audio track instead of two must fail.", sourceTracks: 2)
    }

    func testKeepsTheOriginalWhenTheFrameCountDiffers() async throws {
        try await expectVerificationFailure(
            "frames", message: "An encoder that miscounts frames must fail.", reportedFrames: 41)
    }

    func testKeepsTheOriginalWhenTheCopyIsTruncated() async throws {
        let url = try await recording()
        let bytes = try Data(contentsOf: url)
        let small = folder.appendingPathComponent("small.mp4")
        try await SyntheticRecording.make(at: small, videoBitRate: 100_000)
        let whole = try Data(contentsOf: small, options: .mappedIfSafe)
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

    private struct Log {
        var calls: [URL] = []
        var running = 0
        var overlapped = false
        var cancels = 0
    }

    private let events = OSAllocatedUnfairLock(initialState: Log())
    private var log: Log { events.withLock { $0 } }

    private func queue(
        delay: Duration = .milliseconds(20), firstDelay: Duration? = nil,
        outcome: VideoCompressor.Outcome = .replaced(before: 100, after: 40)
    ) -> VideoCompression {
        let queue = VideoCompression()
        queue.pollInterval = .milliseconds(10)
        queue.isTranscribed = { _ in true }
        queue.compress = { [events] url in
            let wait = events.withLock { log in
                log.calls.append(url)
                log.running += 1
                if log.running > 1 { log.overlapped = true }
                return log.calls.count == 1 ? firstDelay ?? delay : delay
            }
            defer { events.withLock { $0.running -= 1 } }
            if wait > .zero {
                do { try await Task.sleep(for: wait) } catch {
                    events.withLock { $0.cancels += 1 }
                    throw error
                }
            }
            return outcome
        }
        return queue
    }

    func testAFinishedTranscriptQueuesTheVideoAndTheMarkerGoesWhenTheJobEnds() async throws {
        let folder = try meeting()
        let compression = queue()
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
        let compression = queue()
        compression.isEnabled = { false }
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertFalse(marked(folder))
    }

    func testAnAudioOnlyMeetingHasNoVideoToShrink() async throws {
        let folder = try meeting(file: "recording.mov")
        let compression = queue()
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertFalse(marked(folder))
    }

    func testMeetingsRunOneAtATimeInOrder() async throws {
        let first = try meeting("2026-01-01 10.00.00 — A")
        let second = try meeting("2026-01-02 10.00.00 — B")
        let compression = queue()
        compression.enqueue(first)
        compression.enqueue(second)
        compression.enqueue(first)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.map { $0.deletingLastPathComponent() }, [first, second])
        XCTAssertFalse(log.overlapped)
    }

    func testWaitsWhileTheMacIsRecordingOrTranscribing() async throws {
        let folder = try meeting()
        let compression = queue()
        compression.isBusy = { true }
        compression.enqueue(folder)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(log.calls, [])
        XCTAssertTrue(marked(folder))
        compression.isBusy = { false }
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertFalse(marked(folder))
    }

    func testARunningJobIsCancelledWhenAnotherJobNeedsTheMacAndRunsAgainAfterwards() async throws {
        let folder = try meeting()
        let compression = queue(delay: .zero, firstDelay: .seconds(30))
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        compression.isBusy = { true }
        while log.cancels == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(marked(folder), "A cancelled job keeps its marker.")
        XCTAssertEqual(log.calls.count, 1)
        compression.isBusy = { false }
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls.count, 2)
        XCTAssertFalse(marked(folder))
    }

    func testAMeetingStillTranscribingIsLeftAloneAndFoundAgainAtTheNextLaunch() async throws {
        let folder = try meeting()
        let compression = queue()
        compression.isTranscribed = { _ in false }
        compression.enqueue(folder)
        await compression.waitUntilIdle()
        XCTAssertEqual(log.calls, [])
        XCTAssertTrue(marked(folder))

        let relaunched = queue()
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
        let compression = queue()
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
        let compression = queue()
        compression.isBusy = { true }
        compression.enqueue(folder)
        compression.isEnabled = { false }
        compression.isBusy = { false }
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
        let compression = queue(outcome: .skipped(.notSmaller(before: 100, after: 95)))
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
        model.videoCompression.compress = { [events] url in
            events.withLock { $0.calls.append(url) }
            return .replaced(before: 2, after: 1)
        }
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
        let compression = queue(delay: .seconds(30))
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        compression.isEnabled = { false }
        await compression.waitUntilIdle()
        XCTAssertEqual(log.cancels, 1)
        XCTAssertTrue(marked(folder), "Turning the option back on finds the meeting again.")
    }

    func testARenameDuringAJobMovesTheMarkerAndQueuesTheNewFolder() async throws {
        let folder = try meeting("2026-01-01 10.00.00 — Old")
        let compression = queue(delay: .zero, firstDelay: .seconds(30))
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
        let compression = queue(delay: .milliseconds(300))
        compression.enqueue(folder)
        while log.calls.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let temporary = folder.appendingPathComponent(".video-\(UUID().uuidString).mp4")
        try Data(count: 10).write(to: temporary)
        compression.resume(in: root, delay: .zero) // The option went off and on again while the job ran.
        await compression.waitUntilIdle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: temporary.path), "The running job's file is not removed")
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
