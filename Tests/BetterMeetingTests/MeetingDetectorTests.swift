import AppKit
import UserNotifications
import XCTest
@testable import BetterMeetingApp

@MainActor
final class MeetingDetectorTests: XCTestCase {
    private final class MicrophoneFixture: MicrophoneUse {
        private(set) var started = 0
        private(set) var stopped = 0
        private var report: ((Bool) -> Void)?
        var holders: [String] = []

        func apps() -> [String] { holders }

        func start(_ onChange: @escaping (Bool) -> Void) {
            started += 1
            report = onChange
        }

        func stop() {
            stopped += 1
            report = nil
        }

        func send(_ inUse: Bool) { report?(inUse) }
    }

    private final class NotificationFixture {
        var posted: [UNNotificationRequest] = []
        var removed: [String] = []
        var onPost: (() -> Void)?
    }

    private func makeDetector(busy: @escaping () -> Bool = { false })
        -> (detector: MeetingDetector, microphone: MicrophoneFixture, notifications: NotificationFixture) {
        let microphone = MicrophoneFixture()
        let notifications = NotificationFixture()
        let detector = MeetingDetector(
            source: microphone, isBusy: busy,
            post: { request in
                notifications.posted.append(request)
                notifications.onPost?()
            },
            remove: { notifications.removed.append($0) }
        )
        detector.delay = 0.01
        return (detector, microphone, notifications)
    }

    func testOneSuggestionPerCallOnTheMicrophone() async throws {
        let (detector, microphone, notifications) = makeDetector()
        let suggested = expectation(description: "suggested")
        notifications.onPost = { suggested.fulfill() }
        detector.setEnabled(true)
        XCTAssertEqual(microphone.started, 1)

        microphone.send(true)
        microphone.send(true) // A second report of the same call must not queue another suggestion.
        await fulfillment(of: [suggested], timeout: 2)
        XCTAssertEqual(notifications.posted.count, 1)
        let request = try XCTUnwrap(notifications.posted.first)
        XCTAssertEqual(request.identifier, MicrophoneMeeting.requestID)
        XCTAssertEqual(request.content.categoryIdentifier, MicrophoneMeeting.categoryID)

        microphone.send(true)
        XCTAssertEqual(notifications.posted.count, 1, "The suggestion stands until the call ends")
    }

    /// A call app on the microphone is offered sooner than an unknown app, and the offer names it. A messenger also
    /// records voice notes, so it waits the full delay.
    func testKnownCallAppIsOfferedSoonerByName() async throws {
        let (detector, microphone, notifications) = makeDetector()
        detector.delay = 10
        detector.callAppDelay = 0.01
        let quiet = expectation(description: "a voice note is not offered early")
        quiet.isInverted = true
        notifications.onPost = { quiet.fulfill() }
        detector.setEnabled(true)
        microphone.holders = ["ru.keepcoder.Telegram"]
        microphone.send(true)
        await fulfillment(of: [quiet], timeout: 0.3)
        microphone.send(false)

        let suggested = expectation(description: "suggested")
        notifications.onPost = { suggested.fulfill() }
        microphone.holders = ["us.zoom.xos"]
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)
        XCTAssertEqual(notifications.posted.first?.content.body, "Zoom is using the microphone. Record the call?")
    }

    func testEndingTheCallWithdrawsTheSuggestionAndArmsTheNext() async throws {
        let (detector, microphone, notifications) = makeDetector()
        var suggested = expectation(description: "first call")
        notifications.onPost = { suggested.fulfill() }
        detector.setEnabled(true)
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)

        microphone.send(false)
        XCTAssertEqual(notifications.removed, [MicrophoneMeeting.requestID])

        suggested = expectation(description: "second call")
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)
        XCTAssertEqual(notifications.posted.count, 2)
    }

    func testNothingIsSuggestedWhileTheAppItselfRecords() async throws {
        var recording = true
        let (detector, microphone, notifications) = makeDetector(busy: { recording })
        let quiet = expectation(description: "no suggestion")
        quiet.isInverted = true
        notifications.onPost = { quiet.fulfill() }
        detector.setEnabled(true)

        microphone.send(true)
        await fulfillment(of: [quiet], timeout: 0.3)
        XCTAssertTrue(notifications.posted.isEmpty)

        recording = false
        let suggested = expectation(description: "suggested")
        notifications.onPost = { suggested.fulfill() }
        microphone.send(false)
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)
    }

    func testCallStartedWhileBusyIsSuggestedOnceTheAppIsFree() async throws {
        var transcribing = true
        let (detector, microphone, notifications) = makeDetector(busy: { transcribing })
        detector.busyRecheckInterval = 0.01
        let quiet = expectation(description: "no suggestion while busy")
        quiet.isInverted = true
        notifications.onPost = { quiet.fulfill() }
        detector.setEnabled(true)

        microphone.send(true)
        await fulfillment(of: [quiet], timeout: 0.3)
        XCTAssertTrue(notifications.posted.isEmpty)

        let suggested = expectation(description: "suggested after the transcription")
        notifications.onPost = { suggested.fulfill() }
        transcribing = false // Core Audio reports only changes, so no new microphone event follows.
        await fulfillment(of: [suggested], timeout: 2)
        XCTAssertEqual(notifications.posted.count, 1)
    }

    func testACallTheUserRecordsIsNotSuggestedAfterTheRecording() async throws {
        var busy = false
        let (detector, microphone, notifications) = makeDetector(busy: { busy })
        detector.busyRecheckInterval = 0.01
        detector.setEnabled(true)
        let suggested = expectation(description: "suggested")
        notifications.onPost = { suggested.fulfill() }
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)

        busy = true
        detector.ownRecordingStarted(onWatchedMicrophone: true)
        XCTAssertEqual(notifications.removed, [MicrophoneMeeting.requestID])
        let quiet = expectation(description: "no second suggestion")
        quiet.isInverted = true
        notifications.onPost = { quiet.fulfill() }
        busy = false
        await fulfillment(of: [quiet], timeout: 0.3)
        XCTAssertEqual(notifications.posted.count, 1)

        microphone.send(false)
        microphone.send(true)
        let next = expectation(description: "next call suggested")
        notifications.onPost = { next.fulfill() }
        await fulfillment(of: [next], timeout: 2)
    }

    func testRecordingOnAnotherMicrophoneLeavesTheNextCallArmed() async throws {
        let (defaults, suite, root) = try makeTempDefaults("DetectorMicrophone")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let model = makeModel(defaults)
        let (detector, microphone, notifications) = makeDetector(busy: { [unowned model] in model.isCapturing })
        model.meetingDetector = detector
        model.detectsMeetings = true
        defer { model.detectsMeetings = false }

        // A recording on the watched default input goes idle there when it ends, so its call is not offered again.
        model.selectedMicrophoneID = ""
        model.recording.didStart(at: Date())
        model.fail(AppError.missingRecording) // Stop the synthetic recording timer; no capture was started.
        let quiet = expectation(description: "the recorded call is not suggested")
        quiet.isInverted = true
        notifications.onPost = { quiet.fulfill() }
        microphone.send(true)
        await fulfillment(of: [quiet], timeout: 0.3)
        microphone.send(false)

        // The default input never goes idle for a recording on another microphone, so the next call must still be offered.
        model.selectedMicrophoneID = "not-the-default-microphone"
        model.recording.didStart(at: Date())
        model.fail(AppError.missingRecording)
        let suggested = expectation(description: "next call suggested")
        notifications.onPost = { suggested.fulfill() }
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)
        XCTAssertEqual(notifications.posted.count, 1)
    }

    func testTurningDetectionOffStopsWatchingAndWithdraws() async throws {
        let (detector, microphone, notifications) = makeDetector()
        let suggested = expectation(description: "suggested")
        notifications.onPost = { suggested.fulfill() }
        detector.setEnabled(true)
        microphone.send(true)
        await fulfillment(of: [suggested], timeout: 2)

        detector.setEnabled(false)
        XCTAssertEqual(microphone.stopped, 1)
        XCTAssertEqual(notifications.removed, [MicrophoneMeeting.requestID])
        microphone.send(true)
        XCTAssertEqual(notifications.posted.count, 1, "A stopped detector ignores the microphone")
    }

    func testOnlyTheStartActionRecordsAndTheBannerNeedsTheSetting() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("MeetingDetection")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let model = makeModel(defaults)
        let delegate = AppDelegate()
        delegate.model = model

        XCTAssertFalse(model.detectsMeetings, "Detection is off until it is switched on")
        XCTAssertFalse(delegate.shouldPresentMicrophoneMeeting())

        model.recording.requestCapturePermissions = {}
        model.recording.startCapture = { _, _ in }
        delegate.startMicrophoneRecording(action: UNNotificationDefaultActionIdentifier)
        delegate.startMicrophoneRecording(action: UNNotificationDismissActionIdentifier)
        XCTAssertEqual(model.state, .idle, "Opening or dismissing the notification must not record")

        XCTAssertEqual(MicrophoneMeeting.category.actions.first?.identifier, MicrophoneMeeting.startActionID)
        XCTAssertTrue(MicrophoneMeeting.category.actions[0].options.contains(.foreground))
        XCTAssertTrue(MicrophoneMeeting.category.actions[0].options.contains(.authenticationRequired))

        model.detectsMeetings = true
        XCTAssertTrue(delegate.shouldPresentMicrophoneMeeting())
        XCTAssertTrue(makeModel(defaults).detectsMeetings, "The setting is remembered")
        delegate.startMicrophoneRecording(action: MicrophoneMeeting.startActionID)
        try await waitForStart(of: model)
        XCTAssertEqual(model.state, .recording, "Start recording records")
        XCTAssertNotNil(model.recording.activeFolder)
        XCTAssertFalse(delegate.shouldPresentMicrophoneMeeting(), "A recording is already under way")
        model.recording.state = .failed
        XCTAssertTrue(delegate.shouldPresentMicrophoneMeeting(), "A failed recording must not hide the next call")
        model.detectsMeetings = false
    }
}
