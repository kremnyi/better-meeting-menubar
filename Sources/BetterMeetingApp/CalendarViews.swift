import AppKit
import EventKit
import SwiftUI

struct MeetingOptionsView: View {
    @ObservedObject var calendar: CalendarIntegration
    @Binding var detectsMeetings: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Calendar").font(.headline)
            Toggle("Use calendar", isOn: Binding(
                get: { calendar.enabled },
                set: { calendar.setEnabled($0); Task { await calendar.refresh() } }
            ))
            .setting(caption: "Lists upcoming meetings in the menu.")

            Group {
                if calendar.authorization == .fullAccess {
                    Toggle("Show next meeting in the menu bar", isOn: Binding(
                        get: { calendar.menuBarPreview },
                        set: { calendar.setMenuBarPreview($0) }
                    ))
                    .setting()
                    calendarChoices
                } else {
                    accessRequest
                }
                if let error = calendar.errorMessage {
                    ErrorPanel(message: error)
                }
                if calendar.enabled, calendar.hasLoaded || calendar.errorMessage != nil {
                    Text(calendar.diagnosticSummary)
                        .wrappingCaption()
                        .textSelection(.enabled)
                }
            }
            .disabled(!calendar.enabled)
            .opacity(calendar.enabled ? 1 : 0.5)

            Divider()
            Text("Suggest recording").font(.headline)
            CalendarReminderOptionsView(calendar: calendar, reminders: calendar.reminders)
            Toggle("Detect meetings automatically", isOn: $detectsMeetings)
                .setting(help: "Notifies you when another app has used the microphone for half a minute. While you record, it also notifies you when that app stops. Nothing is recorded or stopped on its own.",
                         caption: "Offers to start for calls that aren’t on your calendar, and to stop when the call ends.")
        }
        .toggleStyle(.checkbox)
        .task { await calendar.refresh() }
    }

    @ViewBuilder
    private var calendarChoices: some View {
        Text("Calendars to show").font(.caption).foregroundStyle(.secondary)
        if calendar.isLoading && calendar.calendars.isEmpty && !calendar.hasLoaded {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(0..<3, id: \.self) { _ in
                    calendarToggle("Calendar", account: "Account", isOn: .constant(false))
                }
            }
            .redacted(reason: .placeholder)
            .disabled(true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading calendars")
        } else if calendar.calendars.isEmpty {
            Text("No calendars available. Check that your account is enabled in macOS Calendar.")
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let rows = VStack(alignment: .leading, spacing: 10) {
                ForEach(calendar.calendars) { choice in
                    calendarToggle(choice.title, account: choice.account, isOn: Binding(
                        get: { calendar.selectedIDs.contains(choice.id) },
                        set: { calendar.select(choice.id, enabled: $0); Task { await calendar.refresh() } }
                    ))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if calendar.calendars.count <= 5 {
                rows
            } else {
                ScrollView { rows }.frame(height: 220)
            }
        }
    }

    private func calendarToggle(_ title: String, account: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1).help(title)
                Text(account).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityLabel("\(title), \(account)")
    }

    @ViewBuilder
    private var accessRequest: some View {
        Text(calendar.authorization == .restricted
             ? "Calendar access is restricted by your Mac’s settings or administrator."
             : "macOS requires full calendar access to read events. Better Meeting never edits them.")
            .fixedSize(horizontal: false, vertical: true)
        if calendar.authorization == .notDetermined || calendar.authorization == .writeOnly {
            Button(calendar.requestingAccess ? "Requesting access…" : "Allow calendar access") {
                Task { await calendar.requestAccess() }
            }
            .disabled(calendar.requestingAccess)
        } else {
            Button("Open Calendar Privacy Settings…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
            }
        }
    }
}

private struct CalendarReminderOptionsView: View {
    @ObservedObject var calendar: CalendarIntegration
    @ObservedObject var reminders: CalendarReminders

    var body: some View {
        let reason: LocalizedStringKey? = !calendar.enabled ? "Turn on Use calendar first."
            : calendar.authorization != .fullAccess ? "Allow calendar access first." : nil
        let showSchedule = calendar.notifyAtStart && reason == nil
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("When a calendar meeting starts", isOn: Binding(
                    get: { calendar.notifyAtStart },
                    set: { value in Task { await calendar.setNotifyAtStart(value) } }
                ))
                .disabled(reminders.requestingAccess || reason != nil)
                .setting(help: "Sends a notification with Start recording when a meeting from your selected calendars begins.",
                         caption: reason)
                if showSchedule {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let scheduled = reminders.scheduledEvents.filter { $0.scheduledStart > context.date }
                        if let next = scheduled.first {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(scheduled.count == 1 ? "1 meeting scheduled" : "\(scheduled.count) meetings scheduled")
                                Text("Next: \(next.title) · \(next.relativeStart(at: context.date))")
                                    .lineLimit(2)
                                    .help(next.title)
                            }
                            .toggleCaption()
                        } else if reminders.message == nil {
                            Text("No upcoming reminders scheduled.")
                                .toggleCaption()
                        }
                    }
                }
            }
            if showSchedule, let message = reminders.message {
                Text(message)
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 18)
                HStack {
                    Button("Notification Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                    Button("Retry") { Task { await calendar.setNotifyAtStart(true) } }
                        .disabled(reminders.requestingAccess)
                }
                .padding(.leading, 18)
            }
        }
    }
}

struct UpcomingMeetingView: View {
    @ObservedObject var calendar: CalendarIntegration
    let configure: () -> Void
    let record: (CalendarEvent) -> Void

    static let prominentRecordLeadTime: TimeInterval = 5 * 60
    private static let calendarURL = URL(string: "ical://")!

    var body: some View {
        Group {
            if calendar.enabled {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Upcoming meetings").font(.callout.weight(.medium))
                        Spacer()
                        Button(action: configure) {
                            Image(systemName: "calendar.badge.clock")
                                .frame(width: 28, height: 24)
                                .contentShape(Rectangle())
                        }
                            .buttonStyle(.borderless)
                            .hoverHighlight(cornerRadius: 6)
                            .accessibilityLabel("Meeting options")
                            .help("Calendars and meeting suggestions")
                    }
                    if calendar.authorization != .fullAccess {
                        Button("Allow calendar access…", action: configure)
                    } else if calendar.isLoading && calendar.events.isEmpty && !calendar.hasLoaded {
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Event title").lineLimit(2)
                                Text("Starts in 5 min · 10:00–11:00").wrappingCaption()
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "record.circle")
                                .font(.system(size: 16))
                                .frame(width: 24, height: 24)
                        }
                        .redacted(reason: .placeholder)
                        .disabled(true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Loading upcoming meetings")
                    } else {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            let now = context.date
                            let layout = UpcomingMeetingLayout.make(events: calendar.events, now: now)
                            if let event = layout.primary {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(alignment: .top, spacing: 8) {
                                        let range = event.timeRange
                                        let relative = event.relativeStart(at: now)
                                        openButton(event, accessibilityLabel: "\(event.title), \(relative), \(range)") { service in
                                            let details = " · " + range + (service.map { " · " + $0 } ?? "")
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(event.title).lineLimit(2)
                                                Text(relative + details).wrappingCaption()
                                            }
                                        }
                                        UpcomingRecordButton(title: event.title) { record(event) }
                                    }
                                    if !layout.compact.isEmpty {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("Later today")
                                                .font(.caption).foregroundStyle(.secondary)
                                            ForEach(layout.compact) { meeting in
                                                let range = meeting.timeRange
                                                openButton(meeting, accessibilityLabel: "\(meeting.title), \(range)") { _ in
                                                    HStack(spacing: 8) {
                                                        Text(range)
                                                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                                        Text(meeting.title).font(.caption).lineLimit(1)
                                                        Spacer(minLength: 0)
                                                    }
                                                }
                                            }
                                        }
                                        .padding(.top, 4)
                                    }
                                    if layout.extraTodayCount > 0 {
                                        Button { NSWorkspace.shared.open(Self.calendarURL) } label: {
                                            Text(Self.moreToday(layout.extraTodayCount))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(MeetingRowButtonStyle())
                                        .help("Open Calendar")
                                        .accessibilityLabel(Self.moreToday(layout.extraTodayCount, spoken: true))
                                        .accessibilityHint("Opens Calendar")
                                    }
                                }
                            } else if !calendar.calendars.contains(where: { calendar.selectedIDs.contains($0.id) }) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("No calendars selected.").wrappingCaption()
                                    Button("Choose calendars…", action: configure)
                                        .buttonStyle(.link)
                                        .controlSize(.small)
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("No more meetings today.")
                                    if let tomorrow = layout.tomorrowFirst {
                                        openButton(tomorrow, accessibilityLabel: "\(tomorrow.title), tomorrow \(tomorrow.timeRange)") { _ in
                                            Text("Tomorrow " + tomorrow.scheduledStart.formatted(date: .omitted, time: .shortened) + " · " + tomorrow.title)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .wrappingCaption()
                            }
                        }
                    }
                }
                .task { await calendar.refresh() }
                Divider()
            }
        }
    }

    private func openButton<Label: View>(_ event: CalendarEvent, accessibilityLabel: LocalizedStringKey,
                                         @ViewBuilder label: (String?) -> Label) -> some View {
        let service = event.joinService
        return Button(action: { NSWorkspace.shared.open(event.joinURL ?? Self.calendarURL) }) { label(service) }
            .buttonStyle(MeetingRowButtonStyle())
            .help((service.map { "Join on " + $0 } ?? "Open Calendar") + " · " + event.title)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(service.map { "Joins the \($0) call in your browser" } ?? "Opens Calendar")
    }

    private static func moreToday(_ count: Int, spoken: Bool = false) -> String {
        "\(count) more" + (spoken ? (count == 1 ? " meeting" : " meetings") : "") + " today"
    }
}

private struct UpcomingRecordButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "record.circle")
                .font(.system(size: 16))
                .foregroundStyle(hovering
                    ? AnyShapeStyle(colorScheme == .dark ? Color.signalCoralBright : Color.signalCoral)
                    : AnyShapeStyle(.primary))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = $0 }
        .onDisappear { hovering = false }
        .accessibilityLabel("Record this meeting: \(title)")
        .help("Record this meeting")
    }
}

/// The negative padding lets the hover highlight bleed past the text without moving it.
struct MeetingRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .padding(.horizontal, MeetingHistorySection.hoverInset)
            .padding(.vertical, 3)
            .hoverHighlight(cornerRadius: 6, pressed: configuration.isPressed)
            .padding(.horizontal, -MeetingHistorySection.hoverInset)
            .padding(.vertical, -3)
    }
}

/// The event window stays 24 hours because reminders and the menu-bar preview depend on it.
struct UpcomingMeetingLayout {
    let primary: CalendarEvent?
    let compact: [CalendarEvent]
    let extraTodayCount: Int
    let tomorrowFirst: CalendarEvent?

    static let compactLimit = 2

    static func make(events: [CalendarEvent], now: Date) -> UpcomingMeetingLayout {
        let calendar = Calendar.current
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        var today = CalendarEvent.withoutDuplicates(events.lazy.filter { $0.scheduledStart < tomorrowStart })
        let tomorrowFirst = today.isEmpty ? events.first : nil
        // The full row shows the meeting the record button names, so the two never disagree.
        let primary = CalendarEvent.imminent(in: events, at: now) ?? today.first
        today.removeAll { $0 === primary }
        let compact = Array(today.prefix(compactLimit))
        return UpcomingMeetingLayout(
            primary: primary,
            compact: compact,
            extraTodayCount: today.count - compact.count,
            tomorrowFirst: tomorrowFirst
        )
    }
}

extension CalendarEvent {
    private struct Invite: Hashable {
        let title: String
        let start, end: Date
    }

    /// One meeting invited to two selected calendars arrives twice; the menu lists it once.
    static func withoutDuplicates(_ events: some Sequence<CalendarEvent>) -> [CalendarEvent] {
        var seen = Set<Invite>()
        return events.filter {
            seen.insert(Invite(title: $0.title, start: $0.scheduledStart, end: $0.scheduledEnd)).inserted
        }
    }

    /// The event the large record button names: the earliest one starting within the lead time,
    /// so a call wins over a long block already under way, and tomorrow's first meeting counts
    /// near midnight. Otherwise the running event that started last.
    static func imminent(in events: [CalendarEvent], at now: Date) -> CalendarEvent? {
        // Both extrema retain the first equal start, so duplicate invites cannot change the winner.
        let starting = events.lazy.filter {
            $0.scheduledStart > now
                && $0.scheduledStart.timeIntervalSince(now) <= UpcomingMeetingView.prominentRecordLeadTime
        }
        if let next = starting.min(by: { $0.scheduledStart < $1.scheduledStart }) { return next }
        return events.lazy
            .filter { $0.scheduledStart <= now && now < $0.scheduledEnd }
            .max { $0.scheduledStart < $1.scheduledStart }
    }

    func relativeStart(at now: Date, calendar: Calendar = .current, compact: Bool = false) -> String {
        if scheduledEnd <= now { return "Ended" }
        if scheduledStart <= now { return compact ? "until " + scheduledEnd.formatted(date: .omitted, time: .shortened) : "Now" }
        let minutes = Int(ceil(scheduledStart.timeIntervalSince(now) / 60))
        // The menu bar shows only the final hour, so a meeting just after midnight still reads as a countdown.
        if compact, minutes <= 60 { return "in \(minutes)m" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: calendar.startOfDay(for: scheduledStart)).day
        if days == 1 { return "Tomorrow " + scheduledStart.formatted(date: .omitted, time: .shortened) }
        if days != 0 { return scheduledStart.formatted(date: .abbreviated, time: .omitted) }
        let remainder = minutes % 60
        if minutes < 60 { return "Starts in \(minutes) min" }
        return "Starts in \(minutes / 60) hr" + (remainder == 0 ? "" : " \(remainder) min")
    }

    var timeRange: String {
        // A meeting ending exactly at midnight still belongs to its day: "23:30–0:00", not a dated end.
        let sameDay = Calendar.current.isDate(scheduledStart, inSameDayAs: scheduledEnd.addingTimeInterval(-1))
        return scheduledStart.formatted(date: .omitted, time: .shortened) + "–"
            + scheduledEnd.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
    }
}
