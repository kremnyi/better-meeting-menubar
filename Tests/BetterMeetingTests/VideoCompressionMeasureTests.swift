import AVFoundation
import XCTest
@testable import BetterMeetingApp

/// Encodes real recordings with the app's own encoder at several bitrates, to choose `Settings.videoBitRate`.
/// `BETTER_MEETING_VIDEO_CHECK=<out dir>` with `BETTER_MEETING_VIDEO_CHECK_INPUTS=<a.mp4,b.mp4>` and
/// `BETTER_MEETING_VIDEO_CHECK_KBPS=300,450,600`. Inputs are copies; the encoder never writes beside them.
final class VideoCompressionMeasureTests: XCTestCase {
    func testEncodeCopiesAtSeveralBitRates() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let output = environment["BETTER_MEETING_VIDEO_CHECK"],
              let inputs = environment["BETTER_MEETING_VIDEO_CHECK_INPUTS"] else {
            throw XCTSkip("Set BETTER_MEETING_VIDEO_CHECK and BETTER_MEETING_VIDEO_CHECK_INPUTS to measure.")
        }
        let rates = (environment["BETTER_MEETING_VIDEO_CHECK_KBPS"] ?? "450").split(separator: ",").compactMap { Int($0) }
        let interval = environment["BETTER_MEETING_VIDEO_CHECK_KEYFRAME"].flatMap(Double.init) ?? 5
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for path in inputs.split(separator: ",").map(String.init) {
            let source = URL(fileURLWithPath: path)
            let name = source.deletingPathExtension().lastPathComponent
            for kbps in rates {
                var settings = VideoCompressor.Settings()
                settings.videoBitRate = kbps * 1000
                settings.keyFrameInterval = interval
                let destination = folder.appendingPathComponent("\(name)_vt\(kbps).mp4")
                try? FileManager.default.removeItem(at: destination)
                let started = Date()
                let frames = try await VideoCompressor.transcode(source, destination, settings)
                let seconds = Date().timeIntervalSince(started)
                let size = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64 ?? 0
                let length = try await AVURLAsset(url: source).load(.duration).seconds
                print("MEASURE \(name) \(kbps)k: \(size / 1024) KB, \(frames) frames, \(String(format: "%.1f", seconds)) s encode (\(String(format: "%.1f", length / seconds))x real time)")
            }
        }
    }
}

/// The whole path on a copy of a real recording: the production queue saves a transcript, the app model queues
/// the video, and the compressor replaces the file. `BETTER_MEETING_VIDEO_E2E=<copy of a recording.mp4>`.
@MainActor
final class VideoCompressionRealRecordingTests: XCTestCase {
    func testQueueSavesATranscriptThenTheVideoShrinks() async throws {
        guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_VIDEO_E2E"] else {
            throw XCTSkip("Set BETTER_MEETING_VIDEO_E2E to a copy of a recording.mp4.")
        }
        let (defaults, suite, root) = try makeTempDefaults("VideoEndToEnd")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let settings = SpeechSettings(engine: .whisper, speakerLabels: false)
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Real recording", recordedAt: date)
        try await cacheEnglishTranscript(in: folder, settings: settings, text: "Finished.")
        let recording = folder.appendingPathComponent("recording.mp4")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: recording)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: recording.path)
        let before = (try FileManager.default.attributesOfItem(atPath: recording.path)[.size] as? Int64) ?? 0
        let source = AVURLAsset(url: recording)
        let sourceDuration = try await source.load(.duration).seconds
        let sourceAudio = try await source.loadTracks(withMediaType: .audio).count
        let sourceFrames = try await VideoCompressor.frameCount(of: recording)

        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let started = Date()
        model.processing.enqueue(ProcessingRun(
            folder: folder, recordedAt: date, title: "Real recording", titleWasProvided: true,
            replacing: nil, languages: ["en"], hints: "", settings: settings))
        while let task = model.processing.task { await task.value }
        let transcribed = MeetingArtifacts.meeting(in: folder)
        XCTAssertEqual(transcribed?.needsTranscription, false)
        XCTAssertTrue(VideoCompression.isPending(folder), "The marker is written when the transcript is saved")
        await model.videoCompression.waitUntilIdle()

        let after = (try FileManager.default.attributesOfItem(atPath: recording.path)[.size] as? Int64) ?? 0
        let outcome = try XCTUnwrap(model.videoCompression.outcomes[folder.standardizedFileURL],
                                    "failure: \(model.videoCompression.failures)")
        print("E2E \(outcome) \(before / 1_048_576) MB -> \(after / 1_048_576) MB in \(Int(Date().timeIntervalSince(started))) s")
        XCTAssertEqual(outcome, .replaced(before: before, after: after))
        XCTAssertFalse(VideoCompression.isPending(folder))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: recording.path)[.modificationDate] as? Date, date)
        let result = AVURLAsset(url: recording)
        let resultDuration = try await result.load(.duration).seconds
        XCTAssertEqual(resultDuration, sourceDuration, accuracy: 1.5)
        let resultAudio = try await result.loadTracks(withMediaType: .audio).count
        XCTAssertEqual(resultAudio, sourceAudio)
        let resultFrames = try await VideoCompressor.frameCount(of: recording)
        XCTAssertEqual(resultFrames, sourceFrames)
        let tagged = await VideoCompressor.isCompressed(recording)
        XCTAssertTrue(tagged)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter(VideoCompressor.isTemporary), [])
    }
}
