import Foundation
import AppKit
import EventKit
import SwiftUI
import UserNotifications
import XCTest
@testable import BetterMeetingApp

final class MeetingCalendarTests: XCTestCase {
    /// These classes write `==` by hand; a new stored field must be compared there too, as a struct's synthesized `==` would.
    func testHandWrittenEqualityCoversEveryStoredField() throws {
        let item = MeetingHistoryItem(title: "Recording", recordedAt: Date(), duration: 30,
                                      folderURL: URL(fileURLWithPath: "/meeting"), needsTranscription: false, titleWasProvided: false)
        XCTAssertEqual(Mirror(reflecting: item).children.count, 9, "Compare the new field in MeetingHistoryItem.==")
        XCTAssertEqual(Mirror(reflecting: try calendarEventFixture()).children.count, 16, "Compare the new field in CalendarEvent.==")
        XCTAssertNotEqual(try calendarEventFixture(), try calendarEventFixture(id: "other"))
        XCTAssertNotEqual(item, MeetingHistoryItem(title: "Recording", recordedAt: item.recordedAt, duration: 30, folderURL: item.folderURL,
                                                  needsTranscription: false, titleWasProvided: false, hasTranscript: true))
    }

    @MainActor
    func testReminderScheduleUpdatesWithoutDuplicatesAndPreservesOtherNotifications() async throws {
        let center = ReminderCenterFixture()
        let reminders = CalendarReminders(center: center)
        let now = Date()
        let event = try calendarEventFixture(date: now.addingTimeInterval(600))
        let unrelated = UNNotificationRequest(identifier: "transcript-ready", content: UNMutableNotificationContent(), trigger: nil)
        center.pending[unrelated.identifier] = unrelated
        reminders.update(events: [event], enabled: false)
        await reminders.task?.value
        XCTAssertEqual(center.authorizationRequests, 0)
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertTrue(reminders.scheduledEvents.isEmpty)

        reminders.update(events: [event], enabled: true)
        await reminders.task?.value
        let request = try XCTUnwrap(center.pending[CalendarReminder.prefix + event.id])
        XCTAssertEqual(request.content.categoryIdentifier, CalendarReminder.categoryID)
        XCTAssertEqual(request.content.body, event.title)
        XCTAssertEqual(request.content.userInfo.count, 2, "Do not put attendee emails into notifications")
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(trigger.nextTriggerDate(), event.scheduledStart)
        XCTAssertFalse(trigger.repeats)
        XCTAssertTrue(CalendarReminder.category.actions[0].options.contains(.authenticationRequired))
        let otherCalendarCopy = try calendarEventFixture(id: "other-calendar-occurrence", date: event.scheduledStart)
        reminders.update(events: [event, otherCalendarCopy], enabled: true)
        await reminders.task?.value
        XCTAssertEqual(center.adds, 1, "Refreshing the menu or selecting another calendar must not duplicate or postpone alerts")
        XCTAssertEqual(reminders.scheduledEvents, [event])

        let moved = try calendarEventFixture(date: now.addingTimeInterval(1200))
        center.delivered = [request]
        reminders.update(events: [moved], enabled: true)
        await reminders.task?.value
        XCTAssertEqual(center.adds, 2)
        XCTAssertTrue(center.delivered.isEmpty)
        XCTAssertTrue(CalendarReminder.matches(try XCTUnwrap(center.pending[request.identifier]), event: moved))
        XCTAssertEqual(reminders.scheduledEvents, [moved])
        reminders.update(events: [], enabled: true)
        await reminders.task?.value
        XCTAssertEqual(Array(center.pending.keys), [unrelated.identifier])
        XCTAssertTrue(reminders.scheduledEvents.isEmpty)
        reminders.update(events: [try calendarEventFixture(date: now.addingTimeInterval(-60))], enabled: true)
        await reminders.task?.value
        XCTAssertEqual(center.adds, 2, "Never replay alerts for a meeting already started")
        center.allowed = false
        reminders.update(events: [event], enabled: true)
        await reminders.task?.value
        XCTAssertNotNil(reminders.message)
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertTrue(reminders.scheduledEvents.isEmpty)
    }

    @MainActor
    func testReminderSummaryCountsOnlyConfirmedAlertsAfterPartialFailure() async throws {
        let center = ReminderCenterFixture()
        let reminders = CalendarReminders(center: center)
        let first = try calendarEventFixture(id: "first")
        let failed = try calendarEventFixture(id: "failed", date: Date().addingTimeInterval(1200))
        center.rejectedIDs = [CalendarReminder.prefix + failed.id]
        reminders.update(events: [first, failed], enabled: true)
        await reminders.task?.value
        XCTAssertEqual(reminders.scheduledEvents, [first])
        XCTAssertNotNil(reminders.message)

        center.rejectedIDs = []
        reminders.update(events: [first, failed], enabled: true)
        await reminders.task?.value
        XCTAssertEqual(reminders.scheduledEvents, [first, failed])
        XCTAssertNil(reminders.message)
        reminders.update(events: [first, failed], enabled: false)
        XCTAssertTrue(reminders.scheduledEvents.isEmpty, "Turning reminders off immediately clears the visible summary")
        await reminders.task?.value
        XCTAssertTrue(center.pending.isEmpty)
    }

    func testUpcomingMeetingTimeDistinguishesFutureOngoingAndTomorrow() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-09T12:00:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let event = try calendarEventFixture(date: now.addingTimeInterval(18 * 60))
        XCTAssertEqual(event.relativeStart(at: now, calendar: calendar), "Starts in 18 min")
        XCTAssertEqual(event.relativeStart(at: event.scheduledStart.addingTimeInterval(-30), calendar: calendar), "Starts in 1 min")
        XCTAssertEqual(event.relativeStart(at: now.addingTimeInterval(-3600), calendar: calendar), "Starts in 1 hr 18 min")
        XCTAssertEqual(event.relativeStart(at: now, calendar: calendar, compact: true), "in 18m")
        // The caption already shows the time range, so only the compact menu-bar text names the end time.
        XCTAssertEqual(event.relativeStart(at: event.scheduledStart, calendar: calendar), "Now")
        XCTAssertTrue(event.relativeStart(at: event.scheduledStart, calendar: calendar, compact: true).hasPrefix("until "))
        XCTAssertEqual(event.relativeStart(at: event.scheduledEnd, calendar: calendar), "Ended")
        let tomorrowText = event.relativeStart(at: now.addingTimeInterval(-86400), calendar: calendar)
        XCTAssertTrue(tomorrowText.hasPrefix("Tomorrow "), "Tomorrow should include the start time")
        let midnight = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-10T00:00:00Z"))
        let afterMidnight = try calendarEventFixture(date: midnight)
        XCTAssertEqual(afterMidnight.relativeStart(at: midnight.addingTimeInterval(-300), calendar: calendar, compact: true), "in 5m",
                       "The menu bar counts down to a meeting just after midnight")
        let halfPastMidnight = try calendarEventFixture(date: midnight.addingTimeInterval(1800))
        XCTAssertEqual(halfPastMidnight.relativeStart(at: midnight.addingTimeInterval(-1800), calendar: calendar, compact: true), "in 60m",
                       "The menu bar's first minute of a meeting an hour away is a countdown, also across midnight")
    }

    func testMeetingEndingAtMidnightShowsTimeRangeWithoutDate() throws {
        let midnight = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())))
        let endsAtMidnight = try calendarEventFixture(date: midnight.addingTimeInterval(-1800))
        XCTAssertEqual(endsAtMidnight.timeRange,
                       endsAtMidnight.scheduledStart.formatted(date: .omitted, time: .shortened) + "–"
                           + midnight.formatted(date: .omitted, time: .shortened))
        let crossesMidnight = try calendarEventFixture(date: midnight.addingTimeInterval(-900))
        XCTAssertTrue(crossesMidnight.timeRange.hasSuffix(midnight.addingTimeInterval(900).formatted(date: .abbreviated, time: .shortened)),
                      "A meeting running past midnight still dates its end")
    }

    func testMenuPreviewPicksActionableMeetingsOnly() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-09-09T12:00:00Z"))
        let tomorrow = try calendarEventFixture(id: "tomorrow", date: now.addingTimeInterval(20 * 3600))
        let laterToday = try calendarEventFixture(id: "later", date: now.addingTimeInterval(2 * 3600))
        let soon = try calendarEventFixture(id: "soon", date: now.addingTimeInterval(30 * 60))
        XCTAssertEqual(MenuBarStatusLabel.actionablePreviewEvent(from: [laterToday, soon], at: now), soon,
                       "Today's meeting within the lead time wins over a distant one")
        XCTAssertNil(MenuBarStatusLabel.actionablePreviewEvent(from: [laterToday, tomorrow], at: now),
                     "Meetings more than an hour out stay out of the menu bar")
        let ongoing = try calendarEventFixture(id: "ongoing", date: now.addingTimeInterval(-600))
        XCTAssertEqual(MenuBarStatusLabel.actionablePreviewEvent(from: [ongoing, soon], at: now), ongoing,
                       "An in-progress meeting outranks the next one")
        let next = try calendarEventFixture(id: "next", date: now.addingTimeInterval(120))
        XCTAssertEqual(MenuBarStatusLabel.actionablePreviewEvent(from: [ongoing, next], at: now), next,
                       "A meeting about to start outranks one under way, as on the record button")
        let block = try calendarEventFixture(id: "block", date: now.addingTimeInterval(-5 * 3600), duration: 8 * 3600)
        let call = try calendarEventFixture(id: "call", date: now.addingTimeInterval(-600))
        XCTAssertEqual(MenuBarStatusLabel.actionablePreviewEvent(from: [block, call], at: now), call,
                       "Of two meetings under way, the one that started last, as on the record button")
        XCTAssertEqual(MenuBarStatusLabel.actionablePreviewEvent(from: [tomorrow], at: now.addingTimeInterval(19 * 3600)), tomorrow,
                       "Tomorrow's meeting appears only in its final hour")
    }

    func testRecordButtonNamesTheMeetingAboutToStart() throws {
        let calendar = Calendar.current
        func at(day: Int = 11, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour, minute: minute)))
        }
        let block = try calendarEventFixture(id: "block", date: at(9), title: "Working block", duration: 8 * 3600)
        let call = try calendarEventFixture(id: "call", date: at(14), title: "Client call")
        XCTAssertEqual(CalendarEvent.imminent(in: [block, call], at: try at(13, 58))?.id, "call",
                       "A call about to start wins over a long block already under way")
        XCTAssertEqual(CalendarEvent.imminent(in: [block, call], at: try at(13, 30))?.id, "block",
                       "With no meeting about to start, the running block is recorded")
        XCTAssertEqual(CalendarEvent.imminent(in: [block, call], at: try at(14, 2))?.id, "call",
                       "Once both run, the meeting that started last is recorded")
        let afterMidnight = try calendarEventFixture(id: "midnight", date: at(day: 12, 0))
        XCTAssertEqual(CalendarEvent.imminent(in: [afterMidnight], at: try at(23, 55))?.id, "midnight",
                       "A meeting just after midnight is recorded from the button before it starts")
    }

    @MainActor
    func testDisablingRemindersWinsAnInFlightNotificationAdd() async throws {
        let center = ReminderCenterFixture()
        let reminders = CalendarReminders(center: center)
        let adding = expectation(description: "notification add started")
        var resume: CheckedContinuation<Void, Never>?
        center.beforeAdd = {
            await withCheckedContinuation { continuation in
                resume = continuation
                adding.fulfill()
            }
        }
        reminders.update(events: [try calendarEventFixture()], enabled: true)
        await fulfillment(of: [adding], timeout: 2)
        reminders.update(events: [], enabled: false)
        resume?.resume()
        await reminders.task?.value
        XCTAssertTrue(center.pending.isEmpty)
        XCTAssertTrue(reminders.scheduledEvents.isEmpty)
    }

    @MainActor
    func testReminderActionsRequireExplicitClickAndCurrentEventWithoutInterruptingCapture() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("ReminderAction")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let reader = CalendarReaderFixture()
        reader.authorizationStatus = .fullAccess
        let event = try calendarEventFixture()
        reader.events = [event]
        let center = ReminderCenterFixture()
        let calendar = CalendarIntegration(defaults: defaults, reader: reader, reminders: CalendarReminders(center: center))
        XCTAssertFalse(calendar.notifyAtStart)
        calendar.setEnabled(true)
        calendar.select(event.providerCalendarId, enabled: true)
        await calendar.setNotifyAtStart(true)
        await calendar.reminders.task?.value
        XCTAssertEqual(center.authorizationRequests, 1)
        XCTAssertTrue(CalendarIntegration(defaults: defaults, reader: reader).notifyAtStart)
        let model = makeModel(defaults)
        model.calendar = calendar
        let delegate = AppDelegate()
        delegate.model = model
        let request = CalendarReminder.request(for: event)
        let presented = await delegate.shouldPresentCalendarReminder(request)
        XCTAssertTrue(presented)
        model.recording.requestCapturePermissions = {}
        model.recording.startCapture = { _, _ in }
        await delegate.handleCalendarReminder(request, action: UNNotificationDefaultActionIdentifier)
        await delegate.handleCalendarReminder(request, action: UNNotificationDismissActionIdentifier)
        XCTAssertEqual(model.state, .idle)
        // Start recording brings the app forward, and its activation refresh supersedes the action's own.
        var activated = false
        reader.beforeReturn = {
            if activated { try? await Task.sleep(for: .milliseconds(50)); return }
            activated = true
            Task { await calendar.refresh() }
            await Task.yield()
        }
        await delegate.handleCalendarReminder(request, action: CalendarReminder.startActionID)
        reader.beforeReturn = nil
        XCTAssertTrue(activated)
        try await waitForStart(of: model)
        XCTAssertEqual(model.state, .recording)
        let folder = try XCTUnwrap(model.recording.activeFolder)
        XCTAssertEqual(try savedOccurrenceID(in: folder), event.id)
        await delegate.handleCalendarReminder(request, action: CalendarReminder.startActionID)
        XCTAssertEqual(model.state, .recording)
        XCTAssertEqual(model.recording.activeFolder, folder, "The action never interrupts an active recording")
        model.fail(AppError.missingRecording)
        await delegate.handleCalendarReminder(request, action: CalendarReminder.startActionID)
        try await waitForStart(of: model)
        XCTAssertEqual(model.state, .recording, "A failed recording must not block Start recording for the next meeting")
        model.fail(AppError.missingRecording)
        reader.events = [try calendarEventFixture(date: Date().addingTimeInterval(1800))]
        await delegate.handleCalendarReminder(request, action: CalendarReminder.startActionID)
        XCTAssertEqual(model.state, .idle, "A moved event must not be recorded through its old alert, and the failed view has no place for the reason")
        XCTAssertNotNil(model.completionMessage, "Start recording from a failed state must say why nothing started")
        model.completionMessage = nil
        await delegate.handleCalendarReminder(request, action: CalendarReminder.startActionID)
        XCTAssertEqual(model.state, .idle)
        XCTAssertNotNil(model.completionMessage)
        await calendar.setNotifyAtStart(false)
        await calendar.reminders.task?.value
        XCTAssertEqual(center.authorizationRequests, 1)
        XCTAssertTrue(center.pending.isEmpty)
    }

    @MainActor
    func testStartingFromACalendarEventSavesItWithTheRecording() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("StartFromEvent")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let event = try calendarEventFixture(id: "started-from-this", date: Date().addingTimeInterval(-1200))
        let reader = CalendarReaderFixture()
        reader.authorizationStatus = .fullAccess
        reader.events = [event]
        let model = makeModel(defaults)
        model.setOutputFolder(root)
        model.calendar = CalendarIntegration(defaults: defaults, reader: reader, reminders: CalendarReminders(center: ReminderCenterFixture()))
        model.calendar.setEnabled(true)
        model.calendar.select(event.providerCalendarId, enabled: true)
        model.recording.requestCapturePermissions = {}
        model.recording.startCapture = { _, _ in }
        model.startRecording(calendarEvent: event)
        try await waitForStart(of: model)
        XCTAssertEqual(model.state, .recording)
        let folder = try XCTUnwrap(model.recording.activeFolder)
        XCTAssertEqual(try savedOccurrenceID(in: folder), "started-from-this")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode(MeetingManifest.self, from: Data(contentsOf: folder.appendingPathComponent("metadata.json")))
        XCTAssertLessThan(abs(saved.recordedAt.timeIntervalSinceNow), 60, "The recording keeps its own start time, not the scheduled one")
        model.recording.stopTimer()
    }

    @MainActor
    func testManualRecordingDoesNotReadTheCalendar() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("ManualStart")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let reader = CalendarReaderFixture()
        reader.authorizationStatus = .fullAccess
        reader.events = [try calendarEventFixture(date: Date().addingTimeInterval(120))]
        let model = makeModel(defaults)
        model.setOutputFolder(root)
        model.calendar = CalendarIntegration(defaults: defaults, reader: reader, reminders: CalendarReminders(center: ReminderCenterFixture()))
        model.calendar.setEnabled(true)
        model.calendar.select("fixture-calendar", enabled: true)
        await model.calendar.refresh()
        let loads = reader.loads
        model.recording.requestCapturePermissions = {}
        model.recording.startCapture = { _, _ in }
        model.startRecording()
        try await waitForStart(of: model)
        let folder = try XCTUnwrap(model.recording.activeFolder)
        XCTAssertEqual(reader.loads, loads, "A manual recording must not read the calendar")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("calendar.json").path),
                       "Only a recording started from a meeting saves calendar data")
        model.recording.stopTimer()
    }

    @MainActor
    func testQuitDuringSetupCancelsStartAndTerminates() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("SetupQuit")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let model = makeModel(defaults)
        model.startRecording(calendarEvent: try calendarEventFixture())
        XCTAssertEqual(model.state, .preparing)
        XCTAssertEqual(model.terminationReply(confirm: { _ in .alertFirstButtonReturn }), .terminateCancel)
        XCTAssertEqual(model.terminationReply(confirm: { _ in .alertSecondButtonReturn }), .terminateNow)

        let failed = makeModel(defaults)
        failed.recording.state = .preparing
        XCTAssertEqual(failed.terminationReply(confirm: { _ in
            failed.recording.state = .failed
            return .alertSecondButtonReturn
        }), .terminateNow, "Quit Anyway must quit when setup fails while the alert is open")

        let active = makeModel(defaults)
        defer { active.recording.stopTimer() }
        let date = Date()
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Started during quit", recordedAt: date)
        let settings = SpeechSettings(engine: .whisper, speakerLabels: false)
        try await cacheEnglishTranscript(in: folder, settings: settings, text: "Save before quitting.")
        active.speechSettings = settings
        active.transcriptionLanguages = ["en"]
        active.recording.activeFolder = folder
        active.recording.state = .preparing
        let stopping = expectation(description: "capture stops before quitting")
        var finishStop: CheckedContinuation<Void, Never>?
        active.recording.stopCapture = {
            await withCheckedContinuation { continuation in
                finishStop = continuation
                stopping.fulfill()
            }
            return Task {}
        }
        XCTAssertEqual(active.terminationReply(confirm: { _ in
            active.recording.didStart(at: date)
            return .alertSecondButtonReturn
        }), .terminateCancel, "A recording that starts while the setup alert is open must finish saving")
        XCTAssertEqual(active.state, .stopping)
        XCTAssertTrue(active.quitWhenFinished)
        active.quitWhenFinished = false // Keep the test runner open when the queue finishes.
        let processing = try XCTUnwrap(active.processing.task)
        await fulfillment(of: [stopping], timeout: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.md").path))
        try XCTUnwrap(finishStop).resume()
        await processing.value
        XCTAssertEqual(active.state, .idle)
        XCTAssertFalse(try XCTUnwrap(MeetingArtifacts.meeting(in: folder)).needsTranscription)
    }

    @MainActor
    func testConcurrentRefreshesSerializeAndCoalesce() async throws {
        let (defaults, suite, root) = try makeTempDefaults("CalendarCoalesce")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let reader = CalendarReaderFixture()
        reader.authorizationStatus = .fullAccess
        let calendar = CalendarIntegration(defaults: defaults, reader: reader)
        calendar.setEnabled(true)
        calendar.select("fixture-calendar", enabled: true)
        reader.events = [try calendarEventFixture()]

        let firstStarted = expectation(description: "first load started")
        var release: CheckedContinuation<Void, Never>?
        reader.beforeReturn = {
            reader.beforeReturn = nil
            firstStarted.fulfill()
            await withCheckedContinuation { release = $0 }
        }
        let first = Task { await calendar.refresh() }
        await fulfillment(of: [firstStarted], timeout: 2)
        let second = Task { await calendar.refresh() }
        await Task.yield()
        XCTAssertEqual(reader.loads, 1, "A refresh while a load is in flight must wait instead of loading in parallel")
        XCTAssertTrue(calendar.events.isEmpty)
        release?.resume()
        await first.value
        await second.value
        XCTAssertEqual(reader.loads, 2, "The waiting refresh loads once after the in-flight load finishes")
        XCTAssertEqual(calendar.events.count, 1)
    }

    private let sidecar = """
    {"schemaVersion":1,"meetingId":"fixture","event":{
      "title":"Portfolio discussion","attendees":[
        {"name":"Alex Example","email":"Alex@Example.com","normalizedEmail":"alex@example.com"},
        {"name":null,"email":null,"normalizedEmail":null}],
      "organizer":{"name":"Host Person","email":"host@organizer.test","normalizedEmail":"host@organizer.test"},
      "providerEventId":null},"match":{"confidence":"high"}}
    """

    func testCalendarSearchIsCaseInsensitiveAndLeavesSidecarIntact() throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let url = root.appendingPathComponent("calendar.json")
        try sidecar.write(to: url, atomically: true, encoding: .utf8)
        let item = MeetingHistoryItem(title: "Recording", recordedAt: Date(), duration: 30,
                                      folderURL: root, needsTranscription: true, titleWasProvided: true)
        for query in ["alex@example.com", "EXAMPLE.COM", "Alex Example", "host@organizer.test", "Portfolio"] {
            XCTAssertEqual(MeetingLibrary().search([item], query: query), [item])
        }
        XCTAssertTrue(MeetingLibrary().search([item], query: "unrelated@example.net").isEmpty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), sidecar)
        try MeetingArtifacts.write(title: "Recording", recordedAt: Date(), duration: 30, segments: [], to: root)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), sidecar, "Transcription must preserve calendar data")
        for invalid in ["{", sidecar.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")] {
            try invalid.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertTrue(MeetingCalendar.searchFields(in: root).isEmpty)
            XCTAssertTrue(MeetingLibrary().search([item], query: "Portfolio").isEmpty)
            XCTAssertEqual(MeetingLibrary().search([item], query: "Recording"), [item], "A bad calendar.json must not hide the meeting")
        }
    }

    @MainActor
    func testUnfinishedMeetingCanBeFoundByAttendee() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingCalendar")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Pending meeting", recordedAt: Date())
        try Data([1]).write(to: folder.appendingPathComponent("audio.m4a"))
        try sidecar.write(to: folder.appendingPathComponent("calendar.json"), atomically: true, encoding: .utf8)
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["Pending meeting"], "Unfinished recordings stay in the list")
        model.historyQuery = "EXAMPLE.COM"
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["Pending meeting"])
        model.historyQuery = ""
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["Pending meeting"], "Clearing the search keeps unfinished recordings visible")
    }

    @MainActor
    func testEventKitOptInSelectionRevocationAndStaleResults() async throws {
        let (defaults, suite, root) = try makeTempDefaults("CalendarOptIn")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let reader = CalendarReaderFixture()
        let center = ReminderCenterFixture()
        let calendar = CalendarIntegration(defaults: defaults, reader: reader, reminders: CalendarReminders(center: center))
        XCTAssertFalse(calendar.enabled, "Calendar access is off until the user turns it on")
        await calendar.refresh()
        XCTAssertEqual(reader.loads, 0)
        XCTAssertEqual(reader.requests, 0)
        XCTAssertTrue(calendar.selectedIDs.isEmpty)
        calendar.setEnabled(true)
        await calendar.refresh()
        XCTAssertEqual(reader.loads, 0, "No access before the explicit permission action")
        await calendar.requestAccess()
        XCTAssertEqual(reader.requests, 1)
        XCTAssertTrue(calendar.events.isEmpty)
        calendar.select("fixture-calendar", enabled: true)
        reader.events = [try calendarEventFixture()]
        await calendar.refresh()
        XCTAssertEqual(calendar.events.count, 1)
        await calendar.setNotifyAtStart(true)
        await calendar.reminders.task?.value
        XCTAssertEqual(center.pending.count, 1)
        calendar.select("fixture-calendar", enabled: false)
        await calendar.reminders.task?.value
        XCTAssertTrue(center.pending.isEmpty, "Deselecting a calendar removes its meeting alerts")
        calendar.select("fixture-calendar", enabled: true)
        await calendar.refresh()
        await calendar.reminders.task?.value
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertEqual(reader.selectedIDs, ["fixture-calendar"])
        XCTAssertEqual(CalendarIntegration(defaults: defaults, reader: reader).selectedIDs, ["fixture-calendar"])
        let selectedEvent = try await calendar.eventForRecording(id: reader.events[0].id)
        XCTAssertEqual(selectedEvent, reader.events[0])

        reader.authorizationStatus = .denied
        await calendar.refresh()
        await calendar.reminders.task?.value
        XCTAssertTrue(center.pending.isEmpty, "Revoked calendar access removes meeting alerts")
        XCTAssertTrue(calendar.events.isEmpty)
        XCTAssertFalse(calendar.hasLoaded)
        XCTAssertNil(calendar.lastSuccessfulRefresh)
        XCTAssertTrue(calendar.diagnosticSummary.contains("access needed"))
        do { _ = try await calendar.eventForRecording(id: "occurrence"); XCTFail("Revoked access must fail") }
        catch { XCTAssertTrue(error is CalendarRecordingError) }

        reader.authorizationStatus = .fullAccess
        reader.beforeReturn = { calendar.setEnabled(false) }
        await calendar.refresh()
        XCTAssertTrue(calendar.events.isEmpty, "A late read must not restore disconnected data")
        let loads = reader.loads
        await calendar.refresh()
        XCTAssertEqual(reader.loads, loads)
        reader.beforeReturn = nil
        calendar.setEnabled(true)
        await calendar.refresh()
        XCTAssertEqual(calendar.events.count, 1)
        calendar.setEnabled(false)
        XCTAssertTrue(calendar.events.isEmpty, "Turning calendar access off clears loaded meetings at once")
    }

    @MainActor
    func testExactOccurrenceOnlyAndPrivateSearchableSnapshot() async throws {
        let (defaults, suite, root) = try makeTempDefaults("CalendarSnapshot")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let event = try calendarEventFixture()
        let reader = CalendarReaderFixture()
        reader.authorizationStatus = .fullAccess
        reader.events = [event]
        let calendar = CalendarIntegration(defaults: defaults, reader: reader)
        calendar.setEnabled(true)
        calendar.select("fixture-calendar", enabled: true)
        do { _ = try await calendar.eventForRecording(id: "same-title-different-occurrence"); XCTFail("Never guess") }
        catch { XCTAssertTrue(error is CalendarRecordingError) }
        let selected = try await calendar.eventForRecording(id: event.id)
        selected.joinURL = URL(string: "https://us02web.zoom.us/j/123456789?pwd=secret")
        let actualStart = event.scheduledStart.addingTimeInterval(90)
        try selected.attach(to: root, recordedAt: actualStart)
        let url = root.appendingPathComponent("calendar.json")
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let link = try XCTUnwrap(json["link"] as? [String: Any])
        XCTAssertEqual(link["method"] as? String, "started_from_calendar_event")
        XCTAssertEqual(link["recordedAtAtLink"] as? String, ISO8601DateFormatter().string(from: actualStart))
        XCTAssertNil(json["match"], "Explicit selection has no matching score")
        XCTAssertEqual((json["event"] as? [String: Any])?["occurrenceId"] as? String, event.id)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("pwd=secret"), "Join links can carry meeting passwords")
        XCTAssertTrue(MeetingCalendar.searchFields(in: root).contains { $0.localizedStandardContains("EXAMPLE.COM") })
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try selected.attach(to: root, recordedAt: Date()))
        XCTAssertEqual(try Data(contentsOf: url), data)
        try MeetingArtifacts.write(title: event.title, recordedAt: actualStart, duration: 60, segments: [], to: root)
        XCTAssertEqual(try Data(contentsOf: url), data, "Transcription preserves the event snapshot")
    }

    func testJoinLinkSkipsHelpAndDialInLinksFromTheSameServices() {
        let google = """
        Join with Google Meet: https://meet.google.com/abc-defg-hij
        Join by phone: https://tel.meet/abc-defg-hij?pin=123
        Learn more about Meet at: https://support.google.com/a/users/answer/9282720
        """
        XCTAssertEqual(CalendarEvent.joinURL(url: nil, location: nil, notes: google)?.absoluteString,
                       "https://meet.google.com/abc-defg-hij")
        let zoom = "Find your local number: https://us02web.zoom.us/u/kabc\nJoin: https://us02web.zoom.us/j/81234567890?pwd=x"
        XCTAssertEqual(CalendarEvent.joinURL(url: nil, location: nil, notes: zoom)?.absoluteString,
                       "https://us02web.zoom.us/j/81234567890?pwd=x")
        let teams = "Need help? https://aka.ms/JoinTeamsMeeting\nhttps://teams.microsoft.com/meetingOptions/?id=1\n"
            + "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0"
        XCTAssertEqual(CalendarEvent.joinURL(url: nil, location: nil, notes: teams)?.absoluteString,
                       "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0")
        XCTAssertEqual(CalendarEvent.joinURL(url: URL(string: "https://example.com/agenda"),
                                             location: "https://acme.zoom.us/j/1", notes: google)?.absoluteString,
                       "https://acme.zoom.us/j/1", "An unrelated event URL does not hide the location's call link")
        XCTAssertNil(CalendarEvent.joinURL(url: URL(string: "https://example.com/agenda"), location: "Room 4",
                                           notes: "Download Zoom: https://zoom.us/download"))
    }

    func testEventKitFiltersUnsuitableEventsWithoutRequestingAccess() {
        let event = EKEvent(eventStore: EKEventStore())
        let now = Date()
        event.title = "Portfolio review"
        event.startDate = now.addingTimeInterval(-60)
        event.endDate = now.addingTimeInterval(1800)
        XCTAssertTrue(CalendarEvent.isRecordable(event, now: now), "Include ongoing events")
        event.isAllDay = true
        XCTAssertFalse(CalendarEvent.isRecordable(event, now: now))
        event.isAllDay = false
        event.endDate = now
        XCTAssertFalse(CalendarEvent.isRecordable(event, now: now))
        event.startDate = now.addingTimeInterval(86_401)
        event.endDate = now.addingTimeInterval(87_000)
        XCTAssertFalse(CalendarEvent.isRecordable(event, now: now))
        event.startDate = now
        event.endDate = now.addingTimeInterval(1800)
        event.title = "Canceled: Portfolio review"
        XCTAssertFalse(CalendarEvent.isRecordable(event, now: now))
    }

    @MainActor
    func testCalendarNativeLayouts() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("CalendarLayout")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let reader = CalendarReaderFixture()
        let notificationCenter = ReminderCenterFixture()
        let calendar = CalendarIntegration(defaults: defaults, reader: reader, reminders: CalendarReminders(center: notificationCenter))
        let model = makeModel(defaults)
        model.calendar = calendar
        model.prepareSpeechModel { _ in }
        try await model.modelPreparationTask?.value
        for state in ["off", "permission", "denied", "empty", "connected", "many-calendars", "notify-on", "notify-denied", "notify-empty", "notify-partial", "long-title"] {
            calendar.setEnabled(state != "off")
            // Past five calendars the list scrolls in a fixed area instead of growing the page.
            reader.calendars = [CalendarChoice(id: "fixture-calendar", title: "Work", account: "Example account")]
                + (state == "many-calendars" ? (1...7).map { CalendarChoice(id: "extra-\($0)", title: "Team \($0)", account: "Example account") } : [])
            calendar.select("fixture-calendar", enabled: false)
            reader.events = []
            notificationCenter.rejectedIDs = []
            reader.authorizationStatus = state == "denied" ? .denied : state == "permission" ? .notDetermined : .fullAccess
            if state == "connected" || state == "many-calendars" || state.hasPrefix("notify-") || state == "long-title" {
                calendar.select("fixture-calendar", enabled: true)
                if state != "notify-empty" {
                    let title = state == "long-title" ? "Portfolio contract and investment discussion with Alexandra and the international product team" : "Portfolio review with Alex"
                    let first = try calendarEventFixture(title: title)
                    // The longest caption: a call service joins the countdown and time range.
                    if state == "long-title" { first.joinURL = URL(string: "https://meet.google.com/abc-defg-hij") }
                    reader.events = [first, try calendarEventFixture(id: "second-occurrence")]
                }
            }
            if state == "notify-partial" { notificationCenter.rejectedIDs = [CalendarReminder.prefix + "second-occurrence"] }
            await calendar.refresh()
            notificationCenter.allowed = state != "notify-denied"
            await calendar.setNotifyAtStart(state.hasPrefix("notify-") || state == "long-title")
            await calendar.reminders.task?.value
            for scheme: ColorScheme in [.light, .dark] {
                let panels: [(String, AnyView)] = [
                    ("options", AnyView(CaptureOptionsView(page: .meetings))),
                    ("menu", AnyView(MenuBarControlView()))
                ]
                for (name, content) in panels {
                    let view = hostingView(content, model: model, scheme: scheme)
                    XCTAssertEqual(view.fittingSize.width, name == "menu" ? 304 : 360)
                    // The tallest state measures 727, so 740 leaves room but still catches an unbounded list.
                    XCTAssertLessThan(view.fittingSize.height, 740)
                    try writePanelPreview(view, name: "calendar-\(name)-\(state)-\(scheme)")
                }
            }
        }
    }

    func testUpcomingLayoutKeepsTodayCappedWithCount() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 11, hour: 12)))
        let ongoing = try calendarEventFixture(id: "ongoing", date: now.addingTimeInterval(-900))
        let first = try calendarEventFixture(id: "first", date: now.addingTimeInterval(3_600))
        let second = try calendarEventFixture(id: "second", date: now.addingTimeInterval(7_200))
        let third = try calendarEventFixture(id: "third", date: now.addingTimeInterval(10_800))
        let fourth = try calendarEventFixture(id: "fourth", date: now.addingTimeInterval(14_400))
        let tomorrow = try calendarEventFixture(id: "tomorrow", date: now.addingTimeInterval(86_400))
        let secondCopy = try calendarEventFixture(id: "second-copy", date: now.addingTimeInterval(7_200))
        let layout = UpcomingMeetingLayout.make(events: [ongoing, first, second, secondCopy, third, fourth, tomorrow], now: now)
        XCTAssertEqual(layout.primary?.id, "ongoing", "An in-progress meeting stays the primary one")
        XCTAssertEqual(layout.compact.map(\.id), ["first", "second"])
        XCTAssertEqual(layout.extraTodayCount, 2, "A meeting on two calendars is counted once")
        XCTAssertNil(layout.tomorrowFirst, "Tomorrow appears only once today is done")

        let block = try calendarEventFixture(id: "block", date: now.addingTimeInterval(-3 * 3600), duration: 8 * 3600)
        let call = try calendarEventFixture(id: "call", date: now.addingTimeInterval(120))
        let withCall = UpcomingMeetingLayout.make(events: [block, call, first], now: now)
        XCTAssertEqual(withCall.primary?.id, "call", "The full row shows the call the record button names, not the block")
        XCTAssertEqual(withCall.compact.map(\.id), ["block", "first"])
        XCTAssertEqual(withCall.extraTodayCount, 0)
    }

    func testUpcomingLayoutFallsBackToTomorrowLineWhenTodayIsDone() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 11, hour: 20)))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 12)))
        let first = try calendarEventFixture(id: "midnight", date: midnight)
        let later = try calendarEventFixture(id: "later", date: midnight.addingTimeInterval(14_400))
        let layout = UpcomingMeetingLayout.make(events: [first, later], now: now)
        XCTAssertNil(layout.primary)
        XCTAssertEqual(layout.tomorrowFirst?.id, "midnight")
    }
}

@MainActor
final class CalendarReaderFixture: CalendarReading {
    var authorizationStatus: EKAuthorizationStatus = .notDetermined
    var requests = 0
    var loads = 0
    var selectedIDs: Set<String> = []
    var events: [CalendarEvent] = []
    var calendars = [CalendarChoice(id: "fixture-calendar", title: "Work", account: "Example account")]
    var beforeReturn: (() async -> Void)?

    func requestAccess() async throws {
        requests += 1
        authorizationStatus = .fullAccess
    }

    func load(selectedIDs: Set<String>, now: Date) async -> CalendarSnapshot {
        loads += 1
        self.selectedIDs = selectedIDs
        await beforeReturn?()
        return CalendarSnapshot(
            calendars: calendars,
            events: events.filter { selectedIDs.contains($0.providerCalendarId) }
        )
    }
}

/// Waits for a start with stubbed capture to leave Preparing, for at most five seconds.
@MainActor
func waitForStart(of model: AppModel) async throws {
    for _ in 0..<500 where model.state == .preparing { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertNotEqual(model.state, .preparing, "The recording never finished starting")
}

func savedOccurrenceID(in folder: URL) throws -> String? {
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("calendar.json"))) as? [String: Any]
    return (saved?["event"] as? [String: Any])?["occurrenceId"] as? String
}

func calendarEventFixture(id: String = "occurrence", date: Date = Date().addingTimeInterval(600), title: String = "Portfolio review with Alex",
                          duration: TimeInterval = 1800) throws -> CalendarEvent {
    let iso = ISO8601DateFormatter()
    let json = """
    {"calendarKey":"eventkit:fixture","providerCalendarId":"fixture-calendar","providerEventId":"item",
     "externalIdentifier":"external","calendarTitle":"Work","title":"\(title)",
     "scheduledStart":"\(iso.string(from: date))","scheduledEnd":"\(iso.string(from: date.addingTimeInterval(duration)))",
     "recurrenceId":"\(iso.string(from: date))","timeZone":"Europe/Warsaw","sourceUpdatedAt":null,
     "attendees":[{"name":"Alex Example","email":"Alex@example.com","normalizedEmail":"alex@example.com","responseStatus":"accepted"}],
     "organizer":null,"eventId":"event","occurrenceId":"\(id)"}
    """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(CalendarEvent.self, from: Data(json.utf8))
}

@MainActor
final class ReminderCenterFixture: CalendarReminderCenter {
    var allowed = true
    var authorizationRequests = 0
    var pending: [String: UNNotificationRequest] = [:]
    var delivered: [UNNotificationRequest] = []
    var adds = 0
    var beforeAdd: (() async -> Void)?
    var rejectedIDs: Set<String> = []

    func calendarAccess(request: Bool) async throws -> Bool {
        if request { authorizationRequests += 1 }
        return allowed
    }
    func pendingNotificationRequests() async -> [UNNotificationRequest] { Array(pending.values) }
    func calendarDeliveredRequests() async -> [UNNotificationRequest] { delivered }
    func add(_ request: UNNotificationRequest) async throws {
        await beforeAdd?()
        if rejectedIDs.contains(request.identifier) { throw NSError(domain: "ReminderFixture", code: 1) }
        adds += 1
        pending[request.identifier] = request
    }
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for id in identifiers { pending.removeValue(forKey: id) }
    }
    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        delivered.removeAll { identifiers.contains($0.identifier) }
    }
}
