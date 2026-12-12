import Foundation
import UserNotifications

enum MeetingNotifications {
    static let audioWarningCategory = "recording-audio-warning"
    static let diskWarningCategory = "recording-disk-warning"
    private static let diskStopCategory = "recording-disk-stop"
    static let transcriptReadyCategory = "transcript-ready"
    static let openTranscriptAction = "open-transcript"
    static let copyTranscriptAction = "copy-transcript"
    static let showInFinderAction = "show-in-finder"

    static var transcriptReady: UNNotificationCategory {
        UNNotificationCategory(identifier: transcriptReadyCategory, actions: [
            UNNotificationAction(identifier: openTranscriptAction, title: "Open Transcript", options: [.foreground]),
            UNNotificationAction(identifier: copyTranscriptAction, title: "Copy Transcript", options: []),
            UNNotificationAction(identifier: showInFinderAction, title: "Show in Finder", options: [.foreground])
        ], intentIdentifiers: [])
    }

    // Command-line tests do not have an application identity for notifications.
    static let center: UNUserNotificationCenter? = Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil

    /// macOS keeps the first answer, so every request asks for the same options.
    static let authorizationOptions: UNAuthorizationOptions = [.alert, .sound]

    static func requestPermission() async {
        guard let center, await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: authorizationOptions)
    }

    static func post(title: String, folder: URL, failed: Bool) async {
        guard let content = try? content(title: title, folder: folder, failed: failed) else { return }
        await post(UNNotificationRequest(identifier: folder.path, content: content, trigger: nil))
    }

    static func post(_ request: UNNotificationRequest) async {
        guard let center else { return }
        let status = await center.notificationSettings().authorizationStatus
        let warning = isRecordingWarning(request.content.categoryIdentifier)
        guard status == .authorized || status == .provisional,
              !warning || !Task.isCancelled else { return }
        try? await center.add(request)
        if warning && Task.isCancelled { remove(request.identifier) }
    }

    static func isRecordingWarning(_ category: String) -> Bool {
        category == audioWarningCategory || category == diskWarningCategory
    }

    static func audioWarning(recordingID: UUID, message: String) -> UNNotificationRequest {
        request(recordingID.uuidString, title: "Check your recording", message: message, category: audioWarningCategory)
    }

    static func diskWarningID(_ recordingID: UUID) -> String { recordingID.uuidString + "-disk" }

    static func diskWarning(recordingID: UUID, message: String, stopped: Bool = false) -> UNNotificationRequest {
        // The stop alert must survive cleanup and the foreground check for an active recording.
        let identifier = diskWarningID(recordingID) + (stopped ? "-stopped" : "")
        return request(identifier, title: "Low recording disk space", message: message,
                       category: stopped ? diskStopCategory : diskWarningCategory)
    }

    static func request(_ identifier: String, title: String, message: String, category: String,
                        info: [AnyHashable: Any] = [:], trigger: UNNotificationTrigger? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message
        content.categoryIdentifier = category
        content.userInfo = info
        if !isRecordingWarning(category), category != diskStopCategory { content.sound = .default }
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }

    static func remove(_ identifier: String) {
        center?.removePendingNotificationRequests(withIdentifiers: [identifier])
        center?.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    static func content(title: String, folder: URL, failed: Bool) throws -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = failed ? "Transcription needs attention" : "Transcript ready"
        if !failed { content.categoryIdentifier = transcriptReadyCategory }
        content.body = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? folder.lastPathComponent : title
        // A bookmark follows the folder if the meeting is renamed before the click.
        content.userInfo = ["meetingFolder": try folder.bookmarkData(options: .minimalBookmark)]
        return content
    }

    static func folder(from content: UNNotificationContent) -> URL? {
        guard let bookmark = content.userInfo["meetingFolder"] as? Data else { return nil }
        var stale = false
        guard let folder = try? URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
            bookmarkDataIsStale: &stale
        ), folder.isFileURL,
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              // A bookmark follows a folder into the Trash; a trashed meeting is gone.
              !folder.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }) else { return nil }
        return folder
    }
}
