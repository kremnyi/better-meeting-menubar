import FluidAudio
import SwiftUI
import UserNotifications

/// `BetterMeeting mcp` runs the MCP server on stdin and stdout instead of the menu bar app.
@main
enum BetterMeetingMain {
    static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == "mcp" { MCPServer.run(arguments: Array(arguments.dropFirst())) }
        BetterMeetingApp.main()
    }
}

struct BetterMeetingApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var spinner = MenuBarSpinner()
    @StateObject private var model: AppModel

    init() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        let model = AppModel(defaults: .standard)
        _model = StateObject(wrappedValue: model)
        appDelegate.model = model
        model.calendar.startMonitoring()
        // Core Audio's first default-device query takes ~50 ms; let the first frame draw before it.
        Task { @MainActor in model.meetingDetector.setEnabled(model.detectsMeetings) }
        model.watchInputs()
        model.prepareSpeechModel()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarControlView()
                .environmentObject(model)
                .environmentObject(model.updates)
        } label: {
            MenuBarStatusLabel(
                calendar: model.calendar, spinner: spinner, clock: model.recordingClock,
                state: model.state, processing: model.processing.isProcessing,
                attention: model.needsAttention,
                showRecordingTime: model.menuBarRecordingTime
            )
        }
        .menuBarExtraStyle(.window)
        .onChange(of: model.automaticUpdateChecks, initial: true) { _, enabled in
            model.updates.start(automaticChecks: enabled)
        }
        .onChange(of: model.state) {
            model.updates.resumePendingInstallation()
        }
        .onChange(of: model.processing.isProcessing) {
            model.updates.resumePendingInstallation()
        }
        .onChange(of: model.processing.isProcessing && model.state == .idle && !reduceMotion, initial: true) { _, animate in
            spinner.setAnimating(animate)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?

    func applicationWillFinishLaunching(_ notification: Notification) {
        MeetingNotifications.center?.delegate = self
        MeetingNotifications.center?.setNotificationCategories([
            CalendarReminder.category, MeetingNotifications.transcriptReady, MicrophoneMeeting.category,
            CallEnded.category
        ])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        switch request.content.categoryIdentifier {
        case CalendarReminder.categoryID:
            return await shouldPresentCalendarReminder(request) ? [.banner, .list, .sound] : []
        case MeetingNotifications.audioWarningCategory:
            return await shouldPresentAudioWarning(request) ? [.banner, .list] : []
        case MeetingNotifications.diskWarningCategory:
            return await shouldPresentDiskWarning(request) ? [.banner, .list] : []
        case MicrophoneMeeting.categoryID:
            return await shouldPresentMicrophoneMeeting() ? [.banner, .list, .sound] : []
        case CallEnded.categoryID:
            return await shouldPresentCallEnded(request) ? [.banner, .list, .sound] : []
        default:
            return [.banner, .list]
        }
    }

    /// The recording may have stopped, or another one begun, between posting and presenting.
    func shouldPresentCallEnded(_ request: UNNotificationRequest) -> Bool {
        model?.detectsMeetings == true && model?.state == .recording && model?.recording.id == CallEnded.recording(in: request)
    }

    /// Stops only the recording the offer was posted for, and only by the Stop action; a click just opens the menu.
    func stopCallRecording(_ request: UNNotificationRequest, action: String) {
        guard action == UNNotificationDefaultActionIdentifier || action == CallEnded.stopActionID else { return }
        MeetingNotifications.remove(request.identifier)
        if action == CallEnded.stopActionID, let model, model.state == .recording,
           model.recording.id == CallEnded.recording(in: request) {
            model.recording.finish(stoppingCapture: true)
        }
        showMenu()
    }

    /// The call may have ended, or a recording may have started, between posting and presenting.
    func shouldPresentMicrophoneMeeting() -> Bool {
        model?.detectsMeetings == true && (model?.state == .idle || model?.state == .failed) && model?.processing.isProcessing == false
    }

    func startMicrophoneRecording(action: String) {
        guard action == UNNotificationDefaultActionIdentifier || action == MicrophoneMeeting.startActionID else { return }
        MeetingNotifications.remove(MicrophoneMeeting.requestID)
        if action == MicrophoneMeeting.startActionID, let model, model.state == .idle || model.state == .failed {
            model.startRecording()
        }
        showMenu()
    }

    func shouldPresentAudioWarning(_ request: UNNotificationRequest) -> Bool {
        model?.recording.audioWarning == true && model?.recording.id?.uuidString == request.identifier
            && model?.menuWindow?.isVisible != true
    }

    func shouldPresentDiskWarning(_ request: UNNotificationRequest) -> Bool {
        guard let model, model.state == .recording, let id = model.recording.id else { return false }
        return model.recording.diskSpace?.isLow == true && request.identifier == MeetingNotifications.diskWarningID(id)
            && model.menuWindow?.isVisible != true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        switch request.content.categoryIdentifier {
        case CalendarReminder.categoryID: await handleCalendarReminder(request, action: response.actionIdentifier)
        case MicrophoneMeeting.categoryID: startMicrophoneRecording(action: response.actionIdentifier)
        case CallEnded.categoryID: stopCallRecording(request, action: response.actionIdentifier)
        default: openNotification(request, action: response.actionIdentifier)
        }
    }

    func shouldPresentCalendarReminder(_ request: UNNotificationRequest) async -> Bool {
        guard let model, model.calendar.enabled, model.calendar.notifyAtStart else { return false }
        await model.calendar.refresh()
        return model.calendar.events.contains {
            CalendarReminder.matches(request, event: $0) && $0.scheduledEnd > Date()
                && model.calendar.selectedIDs.contains($0.providerCalendarId)
        }
    }

    func handleCalendarReminder(_ request: UNNotificationRequest, action: String) async {
        guard action == UNNotificationDefaultActionIdentifier || action == CalendarReminder.startActionID,
              let model else { return }
        if action == CalendarReminder.startActionID, model.state == .idle || model.state == .failed {
            do {
                guard model.calendar.notifyAtStart,
                      let id = request.content.userInfo["occurrenceId"] as? String else { throw CalendarRecordingError.eventUnavailable }
                let event = try await model.calendar.eventForRecording(id: id)
                guard CalendarReminder.matches(request, event: event) else { throw CalendarRecordingError.eventUnavailable }
                guard model.state == .idle || model.state == .failed else { return }
                model.startRecording(calendarEvent: event)
            } catch {
                // The failed view shows no completion message; leave it as Start recording would have.
                if model.state == .failed { model.dismissFailure() }
                if model.state == .idle {
                    model.completionMessage = "This meeting changed or is no longer available. Check the upcoming meeting, or start a manual recording."
                }
            }
        }
        showMenu()
    }

    private func showMenu() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = model?.menuWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        clickStatusItem()
    }

    // This app owns one status item. Use its native button without private SwiftUI APIs.
    private func clickStatusItem() {
        var views = NSApp.windows.compactMap(\.contentView)
        while let view = views.popLast() {
            if let button = view as? NSStatusBarButton { button.performClick(nil); return }
            views.append(contentsOf: view.subviews)
        }
    }

    func openNotification(_ request: UNNotificationRequest, action: String = UNNotificationDefaultActionIdentifier) {
        if [MeetingNotifications.audioWarningCategory, MeetingNotifications.diskWarningCategory].contains(request.content.categoryIdentifier) {
            guard action == UNNotificationDefaultActionIdentifier, model?.state == .recording,
                  let id = model?.recording.id else { return }
            let identifier = request.content.categoryIdentifier == MeetingNotifications.diskWarningCategory
                ? MeetingNotifications.diskWarningID(id) : id.uuidString
            if identifier == request.identifier { showMenu() }
            return
        }
        guard let folder = MeetingNotifications.folder(from: request.content) else { return }
        guard request.content.categoryIdentifier == MeetingNotifications.transcriptReadyCategory else {
            if action == UNNotificationDefaultActionIdentifier { NSWorkspace.shared.open(folder) }
            return
        }
        switch action {
        case UNNotificationDefaultActionIdentifier, MeetingNotifications.openTranscriptAction:
            AppModel.openTranscript(in: folder)
        case MeetingNotifications.copyTranscriptAction:
            AppModel.copyTranscriptOrAlert(in: folder)
        case MeetingNotifications.showInFinderAction:
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        default:
            break
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.terminationReply() ?? .terminateNow
    }
}
