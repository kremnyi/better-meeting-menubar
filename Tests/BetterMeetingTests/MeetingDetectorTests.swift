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
        /// Calls to `apps()`, one per sample of the end watch.
        private(set) var samples = 0

        func apps() -> [String] {
            samples += 1
            return holders
        }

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
        var nextPost: XCTestExpectation?
    }

    private func makeDetector(busy: @escaping () -> Bool = { false })
        -> (detector: MeetingDetector, microphone: MicrophoneFixture, notifications: NotificationFixture) {
        let microphone = MicrophoneFixture()
        let notifications = NotificationFixture()
        let detector = MeetingDetector(
            source: microphone, isBusy: busy,
            post: { request in
                notifications.posted.append(request)
                notifications.nextPost?.fulfill()
            },
            remove: { notifications.removed.append($0) }
        )
        detector.delay = 0.01
        return (detector, microphone, notifications)
    }

    private func checkSuggestion(_ notifications: NotificationFixture, expected: Bool = true, _ trigger: () -> Void) async {
        let suggestion = expectation(description: expected ? "suggested" : "no suggestion")
        suggestion.isInverted = !expected
        notifications.nextPost = suggestion
        trigger()
        await fulfillment(of: [suggestion], timeout: expected ? 2 : 0.3)
    }

    func testOneSuggestionPerCallOnTheMicrophone() async throws {
        let (detector, microphone, notifications) = makeDetector()
        detector.setEnabled(true)
        XCTAssertEqual(microphone.started, 1)

        await checkSuggestion(notifications) {
            microphone.send(true)
            microphone.send(true) // A second report of the same call must not queue another suggestion.
        }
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
        detector.setEnabled(true)
        microphone.holders = ["ru.keepcoder.Telegram"]
        await checkSuggestion(notifications, expected: false) { microphone.send(true) }
        microphone.send(false)

        microphone.holders = ["us.zoom.xos"]
        await checkSuggestion(notifications) { microphone.send(true) }
        XCTAssertEqual(notifications.posted.first?.content.body, "Zoom is using the microphone. Record the call?")
    }

    func testEndingTheCallWithdrawsTheSuggestionAndArmsTheNext() async throws {
        let (detector, microphone, notifications) = makeDetector()
        detector.setEnabled(true)
        await checkSuggestion(notifications) { microphone.send(true) }

        microphone.send(false)
        XCTAssertEqual(notifications.removed, [MicrophoneMeeting.requestID])

        await checkSuggestion(notifications) { microphone.send(true) }
        XCTAssertEqual(notifications.posted.count, 2)
    }

    func testNothingIsSuggestedWhileTheAppItselfRecords() async throws {
        var recording = true
        let (detector, microphone, notifications) = makeDetector(busy: { recording })
        detector.setEnabled(true)

        await checkSuggestion(notifications, expected: false) { microphone.send(true) }
        XCTAssertTrue(notifications.posted.isEmpty)

        recording = false
        microphone.send(false)
        await checkSuggestion(notifications) { microphone.send(true) }
    }

    func testCallStartedWhileBusyIsSuggestedOnceTheAppIsFree() async throws {
        var transcribing = true
        let (detector, microphone, notifications) = makeDetector(busy: { transcribing })
        detector.busyRecheckInterval = 0.01
        detector.setEnabled(true)

        await checkSuggestion(notifications, expected: false) { microphone.send(true) }
        XCTAssertTrue(notifications.posted.isEmpty)

        // Core Audio reports only changes, so no new microphone event follows.
        await checkSuggestion(notifications) { transcribing = false }
        XCTAssertEqual(notifications.posted.count, 1)
    }

    func testACallTheUserRecordsIsNotSuggestedAfterTheRecording() async throws {
        var busy = false
        let (detector, microphone, notifications) = makeDetector(busy: { busy })
        detector.busyRecheckInterval = 0.01
        detector.setEnabled(true)
        await checkSuggestion(notifications) { microphone.send(true) }

        busy = true
        detector.ownRecordingStarted(onWatchedMicrophone: true)
        XCTAssertEqual(notifications.removed, [MicrophoneMeeting.requestID])
        await checkSuggestion(notifications, expected: false) { busy = false }
        XCTAssertEqual(notifications.posted.count, 1)

        microphone.send(false)
        await checkSuggestion(notifications) { microphone.send(true) }
    }

    func testRecordingOnAnotherMicrophoneLeavesTheNextCallArmed() async throws {
        let model = try temporaryModel("DetectorMicrophone")
        let (detector, microphone, notifications) = makeDetector(busy: { [unowned model] in model.isCapturing })
        model.meetingDetector = detector
        model.detectsMeetings = true
        defer { model.detectsMeetings = false }

        // A recording on the watched default input goes idle there when it ends, so its call is not offered again.
        model.selectedMicrophoneID = ""
        model.recording.didStart(at: Date())
        model.fail(AppError.missingRecording) // Stop the synthetic recording timer; no capture was started.
        await checkSuggestion(notifications, expected: false) { microphone.send(true) }
        microphone.send(false)

        // The default input never goes idle for a recording on another microphone, so the next call must still be offered.
        model.selectedMicrophoneID = "not-the-default-microphone"
        model.recording.didStart(at: Date())
        model.fail(AppError.missingRecording)
        await checkSuggestion(notifications) { microphone.send(true) }
        XCTAssertEqual(notifications.posted.count, 1)
    }

    func testTurningDetectionOffStopsWatchingAndWithdraws() async throws {
        let (detector, microphone, notifications) = makeDetector()
        detector.setEnabled(true)
        await checkSuggestion(notifications) { microphone.send(true) }

        detector.setEnabled(false)
        XCTAssertEqual(microphone.stopped, 1)
        XCTAssertEqual(notifications.removed, [MicrophoneMeeting.requestID])
        microphone.send(true)
        XCTAssertEqual(notifications.posted.count, 1, "A stopped detector ignores the microphone")
    }

    func testOnlyTheStartActionRecordsAndTheBannerNeedsTheSetting() async throws {
        _ = NSApplication.shared
        let (defaults, _) = try temporaryDefaults("MeetingDetection")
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

    // MARK: Call end

    private let origin = SuspendingClock.now
    private func at(_ seconds: Double) -> SuspendingClock.Instant { origin.advanced(by: .seconds(seconds)) }
    private func makeWatch() -> CallEndWatch { CallEndWatch(grace: .seconds(10), maxGap: .seconds(11)) }

    /// With no app seen on the microphone, nothing can leave.
    func testWatchIsArmedOnlyAfterAnAppHeldTheMicrophone() {
        var watch = makeWatch()
        for second in stride(from: 0.0, through: 60, by: 3) {
            XCTAssertNil(watch.observe([], at: at(second)))
        }
    }

    /// A voice note or dictation during a recording is no call; a call app arms the watch sooner.
    func testOnlyAnAppThatHeldTheMicrophoneLongEnoughArmsTheWatch() {
        let hold = { (apps: [String]) -> Duration in .seconds(apps.contains(where: CallApps.isCall) ? 5 : 30) }
        var note = CallEndWatch(grace: .seconds(10), maxGap: .seconds(11), hold: hold)
        for second in stride(from: 0.0, through: 6, by: 3) { _ = note.observe(["ru.keepcoder.Telegram"], at: at(second)) }
        for second in stride(from: 9.0, through: 60, by: 3) {
            XCTAssertNil(note.observe([], at: at(second)), "A 6-second voice note must not offer")
        }
        var call = CallEndWatch(grace: .seconds(10), maxGap: .seconds(11), hold: hold)
        for second in stride(from: 0.0, through: 6, by: 3) { _ = call.observe(["us.zoom.xos"], at: at(second)) }
        XCTAssertNil(call.observe([], at: at(9)))
        XCTAssertEqual(call.observe([], at: at(19)), .offer(apps: ["us.zoom.xos"]))
    }

    func testAppleServicesAreNotCallsButFaceTimeAndSafariAre() {
        XCTAssertTrue(CallApps.isSystem("com.apple.replayd"))
        XCTAssertTrue(CallApps.isSystem("com.apple.assistantd"))
        XCTAssertFalse(CallApps.isSystem("com.apple.FaceTime"))
        XCTAssertFalse(CallApps.isSystem("com.apple.WebKit.GPU"))
        XCTAssertFalse(CallApps.isSystem("us.zoom.xos"))
    }

    func testOffersOnceAfterTheGraceAndNamesTheApps() {
        var watch = makeWatch()
        XCTAssertNil(watch.observe(["us.zoom.xos"], at: at(0)))
        XCTAssertNil(watch.observe([], at: at(3)))
        XCTAssertNil(watch.observe([], at: at(9)), "Less than the grace has passed")
        XCTAssertNil(watch.observe([], at: at(12.9)))
        XCTAssertEqual(watch.observe([], at: at(13)), .offer(apps: ["us.zoom.xos"]))
        XCTAssertNil(watch.observe([], at: at(16)), "One offer per call")
    }

    func testAShortDropDoesNotOfferAndRestartsTheGrace() {
        var watch = makeWatch()
        _ = watch.observe(["us.zoom.xos"], at: at(0))
        XCTAssertNil(watch.observe([], at: at(3)))
        XCTAssertNil(watch.observe([], at: at(9)))
        XCTAssertNil(watch.observe(["us.zoom.xos"], at: at(12)), "The call came back")
        XCTAssertNil(watch.observe([], at: at(15)))
        XCTAssertNil(watch.observe([], at: at(21)), "The drop is counted from its own start")
        XCTAssertNotNil(watch.observe([], at: at(25)))
    }

    func testReturningAppWithdrawsTheOfferAndTheNextEndOffersAgain() {
        var watch = makeWatch()
        _ = watch.observe(["us.zoom.xos"], at: at(0))
        _ = watch.observe([], at: at(3))
        XCTAssertNotNil(watch.observe([], at: at(13)))
        XCTAssertEqual(watch.observe(["us.zoom.xos"], at: at(16)), .withdraw)
        XCTAssertNil(watch.observe(["us.zoom.xos"], at: at(19)))
        _ = watch.observe([], at: at(22))
        XCTAssertEqual(watch.observe([], at: at(32)), .offer(apps: ["us.zoom.xos"]))
    }

    /// A stalled loop (or a Mac that slept) leaves one off sample and a long gap; that is no ten seconds off.
    func testAStalledLoopDoesNotCountAsTimeOff() {
        var watch = makeWatch()
        _ = watch.observe(["us.zoom.xos"], at: at(0))
        XCTAssertNil(watch.observe([], at: at(3)))
        XCTAssertNil(watch.observe([], at: at(300)), "The gap restarts the grace")
        XCTAssertNil(watch.observe([], at: at(303)))
        XCTAssertNotNil(watch.observe([], at: at(310)))
    }

    private func offerToStop(_ recording: UUID) async -> (MeetingDetector, MicrophoneFixture, NotificationFixture) {
        let (detector, microphone, notifications) = makeDetector()
        detector.endPollInterval = 0.01
        detector.endGrace = 0.1
        detector.setEnabled(true)
        let offered = expectation(description: "offered")
        notifications.nextPost = offered
        microphone.holders = ["us.zoom.xos"]
        detector.watchCallEnd(recordingID: recording)
        // Three samples at least one poll interval apart outlast the hold even on a slow CI runner.
        await waitUntil { microphone.samples >= 3 }
        XCTAssertGreaterThanOrEqual(microphone.samples, 3, "The end watch must sample the call app")
        XCTAssertTrue(notifications.posted.isEmpty, "The call is still on")
        microphone.holders = []
        await fulfillment(of: [offered], timeout: 10)
        return (detector, microphone, notifications)
    }

    func testDetectorOffersToStopOnceWithTheRecordingID() async throws {
        let recording = UUID()
        let (detector, _, notifications) = await offerToStop(recording)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(notifications.posted.count, 1)
        let request = try XCTUnwrap(notifications.posted.first)
        XCTAssertEqual(request.content.categoryIdentifier, CallEnded.categoryID)
        XCTAssertEqual(CallEnded.recording(in: request), recording)
        XCTAssertEqual(request.content.body, "Zoom stopped using the microphone. Stop recording?")
        detector.recordingEnded()
    }

    func testStoppingTheRecordingWithdrawsTheOfferAndStopsWatching() async throws {
        let recording = UUID()
        let (detector, microphone, notifications) = await offerToStop(recording)

        detector.recordingEnded()
        XCTAssertEqual(notifications.removed, [CallEnded.requestID(recording)])
        microphone.holders = ["us.zoom.xos"]
        try await Task.sleep(for: .milliseconds(50))
        microphone.holders = []
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(notifications.posted.count, 1, "Nothing watches after the recording")
    }

    func testReturningAppWithdrawsTheOfferInTheDetector() async throws {
        let recording = UUID()
        let (detector, microphone, notifications) = await offerToStop(recording)
        microphone.holders = ["us.zoom.xos"]
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(notifications.removed, [CallEnded.requestID(recording)])
        detector.recordingEnded()
    }

    func testDisabledDetectorDoesNotWatchTheCallEnd() async throws {
        let (detector, microphone, notifications) = makeDetector()
        detector.endPollInterval = 0.01
        detector.endGrace = 0.05
        microphone.holders = ["us.zoom.xos"]
        detector.watchCallEnd(recordingID: UUID())
        try await Task.sleep(for: .milliseconds(30))
        microphone.holders = []
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(notifications.posted.isEmpty)
    }

    /// The action stops the recording it was posted for; an older offer must not stop the next recording.
    func testStopActionStopsOnlyTheRecordingItWasPostedFor() async throws {
        _ = NSApplication.shared
        let model = try temporaryModel("CallEnded")
        let delegate = AppDelegate()
        delegate.model = model
        model.recording.requestCapturePermissions = {}
        model.recording.startCapture = { _, _ in }
        model.recording.stopCapture = { Task {} }
        model.startRecording()
        try await waitForStart(of: model)
        let current = try XCTUnwrap(model.recording.id)

        let stale = CallEnded.request(recording: UUID(), app: nil)
        let own = CallEnded.request(recording: current, app: "Zoom")
        delegate.stopCallRecording(own, action: UNNotificationDefaultActionIdentifier)
        delegate.stopCallRecording(own, action: UNNotificationDismissActionIdentifier)
        delegate.stopCallRecording(stale, action: CallEnded.stopActionID)
        XCTAssertEqual(model.state, .recording, "Only the Stop action for this recording stops it")
        XCTAssertEqual(CallEnded.category.actions.map(\.identifier), [CallEnded.stopActionID])

        model.detectsMeetings = true
        XCTAssertTrue(delegate.shouldPresentCallEnded(own))
        XCTAssertFalse(delegate.shouldPresentCallEnded(stale))
        model.detectsMeetings = false
        delegate.stopCallRecording(own, action: CallEnded.stopActionID)
        XCTAssertNotEqual(model.state, .recording)
    }
}
