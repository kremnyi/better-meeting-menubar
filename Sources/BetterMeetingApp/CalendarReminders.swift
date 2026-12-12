import Combine
import Foundation
import UserNotifications

enum CalendarReminder {
    static let categoryID = "calendar-meeting-start"
    static let startActionID = "start-calendar-recording"
    static let prefix = "calendar-start:"

    static let category = UNNotificationCategory.recordingAction(categoryID, action: startActionID, title: "Start recording")

    static func request(for event: CalendarEvent) -> UNNotificationRequest {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: event.scheduledStart)
        return MeetingNotifications.request(
            prefix + event.id, title: "Meeting starting", message: event.title, category: categoryID,
            info: ["occurrenceId": event.id, "scheduledStart": event.scheduledStart.timeIntervalSince1970],
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }

    static func matches(_ request: UNNotificationRequest, event: CalendarEvent) -> Bool {
        request.content.categoryIdentifier == categoryID
            && request.identifier == prefix + event.id
            && request.content.userInfo["occurrenceId"] as? String == event.id
            && request.content.userInfo["scheduledStart"] as? Double == event.scheduledStart.timeIntervalSince1970
    }
}

@MainActor
protocol CalendarReminderCenter {
    func calendarAccess(request: Bool) async throws -> Bool
    func pendingNotificationRequests() async -> [UNNotificationRequest]
    func calendarDeliveredRequests() async -> [UNNotificationRequest]
    func add(_ request: UNNotificationRequest) async throws
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: CalendarReminderCenter {
    func calendarAccess(request: Bool) async throws -> Bool {
        if request { _ = try await requestAuthorization(options: MeetingNotifications.authorizationOptions) }
        let settings = await notificationSettings()
        return (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
            && settings.alertSetting == .enabled
    }

    func calendarDeliveredRequests() async -> [UNNotificationRequest] {
        await deliveredNotifications().map(\.request)
    }
}

@MainActor
final class CalendarReminders: ObservableObject {
    @Published private(set) var message: String?
    @Published private(set) var requestingAccess = false
    @Published private(set) var scheduledEvents: [CalendarEvent] = []
    private let center: (any CalendarReminderCenter)?
    private var nextUpdate: (events: [CalendarEvent], enabled: Bool, now: Date)?
    private(set) var task: Task<Void, Never>?

    init(center: (any CalendarReminderCenter)? = MeetingNotifications.center) { self.center = center }

    func authorize() async {
        guard !requestingAccess else { return }
        requestingAccess = true
        defer { requestingAccess = false }
        do {
            let allowed = try await center?.calendarAccess(request: true) ?? false
            message = allowed ? nil : "Allow notifications for Better Meeting in System Settings."
        } catch {
            message = "Couldn’t request notifications. Check System Settings and try again."
        }
    }

    func update(events: [CalendarEvent], enabled: Bool, now: Date = Date()) {
        if !enabled, !scheduledEvents.isEmpty { scheduledEvents = [] }
        nextUpdate = (events, enabled, now)
        guard task == nil else { return }
        // Serialize OS mutations: disabling must remove even an add that was already in flight.
        task = Task {
            while let update = nextUpdate.take() {
                await reconcile(events: update.events, enabled: update.enabled, now: update.now)
            }
            task = nil
        }
    }

    private func reconcile(events: [CalendarEvent], enabled: Bool, now: Date) async {
        guard let center else {
            scheduledEvents = []
            message = enabled ? "Notifications are unavailable." : nil
            return
        }
        let allowed = enabled ? (try? await center.calendarAccess(request: false)) == true : false
        var failure: String? = !enabled || allowed ? nil : "Allow notifications for Better Meeting in System Settings."
        let valid = allowed ? CalendarEvent.withoutDuplicates(events.filter { $0.scheduledEnd > now }) : []
        let byID = Dictionary(valid.map { (CalendarReminder.prefix + $0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = await center.pendingNotificationRequests().filter { $0.identifier.hasPrefix(CalendarReminder.prefix) }
        let delivered = await center.calendarDeliveredRequests().filter { $0.identifier.hasPrefix(CalendarReminder.prefix) }
        guard nextUpdate == nil else { return }
        func current(_ request: UNNotificationRequest) -> CalendarEvent? {
            guard let event = byID[request.identifier], CalendarReminder.matches(request, event: event) else { return nil }
            return event
        }
        center.removePendingNotificationRequests(withIdentifiers: pending.filter { current($0) == nil }.map(\.identifier))
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter { current($0) == nil }.map(\.identifier))
        let scheduled = Dictionary(pending.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        for event in valid where event.scheduledStart > max(now, Date()) {
            guard nextUpdate == nil else { return }
            if let request = scheduled[CalendarReminder.prefix + event.id],
               CalendarReminder.matches(request, event: event), request.content.body == event.title { continue }
            do { try await center.add(CalendarReminder.request(for: event)) }
            catch { failure = "Some meeting notifications couldn’t be scheduled. Try again." }
        }
        let confirmed: [CalendarEvent] = valid.isEmpty ? [] : await center.pendingNotificationRequests().compactMap(current)
        guard nextUpdate == nil else { return }
        let future = max(now, Date())
        scheduledEvents = confirmed.filter { $0.scheduledStart > future }
            .sorted { ($0.scheduledStart, $0.id) < ($1.scheduledStart, $1.id) }
        message = failure
    }
}
