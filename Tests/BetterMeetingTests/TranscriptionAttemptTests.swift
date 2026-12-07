import AppKit
import XCTest
@testable import BetterMeetingApp

/// A transcription that kills the app leaves its attempt marker behind; these tests guard how the marker is
/// written, how every survivable end takes it back, and how two deaths hold a meeting out of batches.
@MainActor
final class TranscriptionAttemptTests: XCTestCase {
    private let whisper = SpeechSettings(engine: .whisper, speakerLabels: false)

    private func marker(_ folder: URL) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(MeetingArtifacts.attemptMarkerName), encoding: .utf8)
    }

    private func setMarker(_ count: Int, in folder: URL) throws {
        try String(count).write(to: folder.appendingPathComponent(MeetingArtifacts.attemptMarkerName), atomically: true, encoding: .utf8)
    }

    private func recording(in root: URL, _ title: String, unreadable: Bool = true, index: Int = 0) throws -> URL {
        let date = Date(timeIntervalSince1970: 1_788_530_400 - Double(index * 3_600))
        let folder = try MeetingArtifacts.createDirectory(in: root, title: title, recordedAt: date)
        if unreadable { try Data([1]).write(to: folder.appendingPathComponent("audio.m4a")) }
        return folder
    }

    private func run(_ folder: URL, replacing: MeetingHistoryItem? = nil) -> ProcessingRun {
        ProcessingRun(folder: folder, recordedAt: Date(), title: "Meeting", titleWasProvided: true,
                      replacing: replacing, languages: ["en"], hints: "", settings: whisper)
    }

    /// Holds the job inside its model wait, after the marker is written, until `release` runs.
    private func stall(_ model: AppModel, _ folder: URL) async throws -> (job: Task<Void, Never>, release: () async -> Void) {
        model.speechSettings = whisper
        var finish: CheckedContinuation<Void, Never>?
        model.prepareSpeechModel { _ in
            await withCheckedContinuation { finish = $0 }
            try Task.checkCancellation()
        }
        let setup = try XCTUnwrap(model.modelPreparationTask)
        let waiting = expectation(description: "job waits for the model")
        waiting.assertForOverFulfill = false
        let observation = model.processing.$phase.sink { if $0 == .preparingModel { waiting.fulfill() } }
        defer { observation.cancel() }
        model.processing.enqueue(run(folder))
        let job = try XCTUnwrap(model.processing.task)
        await fulfillment(of: [waiting], timeout: 10)
        return (job, {
            for _ in 0..<100 where finish == nil { await Task.yield() }
            finish?.resume()
            _ = await setup.result
        })
    }

    func testMarkerIsWrittenAtJobStartAndRemovedOnCancel() async throws {
        let (defaults, suite, root) = try makeTempDefaults("AttemptCancel")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try recording(in: root, "Cancelled", unreadable: false)
        try await cacheEnglishTranscript(in: folder, settings: whisper, text: "Never saved.")
        let model = makeModel(defaults)
        let (job, release) = try await stall(model, folder)
        XCTAssertEqual(marker(folder), "1", "The marker must exist before the engine runs")
        XCTAssertEqual(model.processing.markedFolder, folder.standardizedFileURL)
        model.refreshHistory()
        await model.historyRefreshTask?.value
        let item = try XCTUnwrap(model.unfinishedRecordings.first)
        XCTAssertEqual(model.appStops(item), 0, "The marker of a running job is not a death")

        model.cancelTranscription()
        await release()
        await job.value
        XCTAssertNil(marker(folder), "A cancelled job ends cleanly")
        XCTAssertNil(model.processing.markedFolder)
    }

    func testMarkerIsRemovedWhenTheJobFails() async throws {
        let (defaults, suite, root) = try makeTempDefaults("AttemptFailure")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try recording(in: root, "Failing")
        let model = makeModel(defaults)
        model.processing.enqueue(run(folder))
        await model.processing.task?.value
        XCTAssertNotNil(model.failedTranscriptionMeeting, "The unreadable audio must fail the job")
        XCTAssertNil(marker(folder), "A failed job ends cleanly and is not a death")
    }

    func testMarkerIsRemovedAndDeathsClearedWhenTheTranscriptIsSaved() async throws {
        let (defaults, suite, root) = try makeTempDefaults("AttemptSuccess")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try recording(in: root, "Saved", unreadable: false)
        try await cacheEnglishTranscript(in: folder, settings: whisper, text: "It worked.")
        try setMarker(2, in: folder)
        let model = makeModel(defaults)
        model.transcriptionLanguages = ["en"]
        model.processing.enqueue(run(folder))
        await model.processing.task?.value
        XCTAssertEqual(MeetingArtifacts.meeting(in: folder)?.needsTranscription, false)
        XCTAssertNil(marker(folder), "A saved transcript clears the deaths")
    }

    func testNormalQuitDuringAJobIsNotACrash() async throws {
        let (defaults, suite, root) = try makeTempDefaults("AttemptQuit")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try recording(in: root, "Quit anyway", unreadable: false)
        try await cacheEnglishTranscript(in: folder, settings: whisper, text: "Never saved.")
        let model = makeModel(defaults)
        let (job, release) = try await stall(model, folder)
        XCTAssertEqual(marker(folder), "1")
        // Setup still runs, so the alert offers Quit Anyway, which ends the process while the job runs.
        model.recording.state = .preparing
        let reply = model.terminationReply { _ in .alertSecondButtonReturn }
        XCTAssertEqual(reply, .terminateNow)
        XCTAssertNil(marker(folder), "A quit the user chose must not count at the next launch")
        model.recording.state = .idle
        model.cancelTranscription()
        await release()
        await job.value
    }

    func testLeftoverMarkerCountsDeathsAndTwoHoldTheMeetingOutOfBatches() async throws {
        let (defaults, suite, root) = try makeTempDefaults("AttemptDeaths")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let once = try recording(in: root, "Died once", index: 0)
        let twice = try recording(in: root, "Died twice", index: 1)
        let clean = try recording(in: root, "Clean", index: 2)
        let saved = try recording(in: root, "Re-transcribed", unreadable: false, index: 3)
        try MeetingArtifacts.write(title: "Re-transcribed", recordedAt: Date(timeIntervalSince1970: 1_788_519_600), duration: 60,
                                   segments: [TranscriptSegment(start: 0, end: 5, text: "Kept.", language: nil)], to: saved)
        try setMarker(1, in: once)
        try setMarker(2, in: twice)
        try setMarker(2, in: saved)
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let finished = try XCTUnwrap(model.transcriptionHistory.first { $0.folderURL.lastPathComponent == saved.lastPathComponent })
        XCTAssertEqual(model.appStops(finished), 0, "Re-transcription deaths must not mark a meeting whose transcript is saved")
        let items = Dictionary(uniqueKeysWithValues: model.unfinishedRecordings.map { ($0.folderURL.lastPathComponent, $0) })
        let died1 = try XCTUnwrap(items[once.lastPathComponent]), died2 = try XCTUnwrap(items[twice.lastPathComponent])
        XCTAssertEqual(model.appStops(died1), 1)
        XCTAssertEqual(model.appStops(died2), 2)
        XCTAssertEqual(model.appStops(try XCTUnwrap(items[clean.lastPathComponent])), 0)
        XCTAssertFalse(model.isHeld(died1), "One death still lets the meeting join a batch")
        XCTAssertTrue(model.isHeld(died2))

        var visited: [URL] = []
        model.transcribeAllRecordings { item in visited.append(item.folderURL); return true }
        await model.processing.task?.value
        XCTAssertEqual(Set(visited.map(\.lastPathComponent)), [once.lastPathComponent, clean.lastPathComponent],
                       "Transcribe all must skip the meeting that stopped the app twice")
        XCTAssertEqual(model.transcribableRecordings.map(\.title).sorted(), ["Clean", "Died once"],
                       "Held meetings leave the batch list")
    }

    func testManualRunOfAHeldMeetingIsAllowedAndOnlySuccessClearsIt() async throws {
        let (defaults, suite, root) = try makeTempDefaults("AttemptManual")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try recording(in: root, "Held")
        try setMarker(2, in: folder)
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let item = try XCTUnwrap(model.unfinishedRecordings.first)
        XCTAssertTrue(model.isHeld(item))

        model.retryTranscription(item)
        XCTAssertTrue(model.processing.isProcessing, "A manual run must start although the meeting is held")
        await model.processing.task?.value
        XCTAssertNotNil(model.failedTranscriptionMeeting, "The unreadable audio fails the manual run")
        XCTAssertEqual(marker(folder), "2", "A failed manual run must leave the meeting held")
        model.refreshHistory()
        await model.historyRefreshTask?.value
        XCTAssertTrue(model.isHeld(try XCTUnwrap(model.unfinishedRecordings.first)))
        XCTAssertTrue(model.transcribableRecordings.isEmpty)
    }

    func testMarkerFileRules() throws {
        let root = makeTempRoot("AttemptFile")
        defer { removeTempRoot(root) }
        XCTAssertEqual(MeetingArtifacts.attempts(in: root), 0)
        XCTAssertEqual(MeetingArtifacts.beginAttempt(in: root), 0)
        XCTAssertEqual(MeetingArtifacts.beginAttempt(in: root), 1, "A start that never ended counts as a death")
        XCTAssertEqual(MeetingArtifacts.attempts(in: root), 2)
        MeetingArtifacts.endAttempt(in: root, deaths: 1, succeeded: false)
        XCTAssertEqual(MeetingArtifacts.attempts(in: root), 1)
        MeetingArtifacts.endAttempt(in: root, deaths: 1, succeeded: true)
        XCTAssertEqual(MeetingArtifacts.attempts(in: root), 0)
        try Data().write(to: root.appendingPathComponent(MeetingArtifacts.attemptMarkerName))
        XCTAssertEqual(MeetingArtifacts.attempts(in: root), 1, "A marker the crash cut short still counts")
    }
}
