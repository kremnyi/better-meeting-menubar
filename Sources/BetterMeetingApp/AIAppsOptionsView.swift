import AppKit
import SwiftUI

struct AIAppsOptionsView: View {
    @Binding var allowed: Bool
    var defaults: UserDefaults = .standard
    var executable = Bundle.main.executablePath ?? ""
    @State private var copied = false

    /// A prompt for the AI app itself: it adds the server in its own config. The app's binary is the server.
    static func setupPrompt(executable: String) -> String {
        let quoted = AssistantHandoff.shellQuoted(executable)
        return """
            Add the Better Meeting MCP server to this AI app at user level, so that it works in every project.
            - Name: better-meeting
            - Type: local stdio server
            - Command: \(executable)
            - Arguments: mcp
            Use this app's own way to add an MCP server. In Claude Code, run `claude mcp add --scope user better-meeting -- \(quoted) mcp`. \
            In Codex, run `codex mcp add better-meeting -- \(quoted) mcp`.
            Then tell me to restart the app.
            """
    }

    /// What the page says about the last AI app that used the server.
    static func status(connected: AIAppUse?, read: AIAppUse?, now: Date) -> String {
        func ago(_ date: Date) -> String {
            guard now.timeIntervalSince(date) >= 60 else { return "just now" }
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            return formatter.localizedString(for: date, relativeTo: now)
        }
        if let read { return "\(read.app) last read your meetings \(ago(read.date))." }
        if let connected { return "\(connected.app) connected \(ago(connected.date)) and has not read meetings yet." }
        return "No AI app has connected yet."
    }

    /// The folder the app runs from when it is not an Applications folder. An AI app keeps the path it was given,
    /// so a later move to Applications breaks its setup.
    static func outsideApplications(executable: String) -> String? {
        guard !executable.isEmpty else { return nil }
        let app = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let folder = app.deletingLastPathComponent().path
        let applications = ["/Applications", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        guard !applications.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }) else { return nil }
        return (folder as NSString).abbreviatingWithTildeInPath
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Setup comes first: it is the first step, and the switch below is what makes it work.
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.setupPrompt(executable: executable), forType: .string)
                    copied = true
                    AccessibilityNotification.Announcement("Setup prompt copied").post()
                } label: {
                    Label(copied ? "Copied" : "Copy setup prompt", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
                Text("Paste it into Claude Code or Codex, then restart that app.")
                    .wrappingCaption()
                if let folder = Self.outsideApplications(executable: executable) {
                    Label("Move Better Meeting to Applications first. It now runs from \(folder), and the AI app keeps this path.",
                          systemImage: "exclamationmark.triangle")
                        .wrappingCaption()
                }
            }
            Toggle("Let AI apps read meetings", isOn: $allowed)
                .setting(help: "When this is off, AI apps get an error for every request. A change applies at once.",
                         caption: "Includes meeting audio. The AI app sends what it reads to its own service.")
            TimelineView(.periodic(from: .now, by: 30)) { context in
                // The MCP server is another process; it writes these defaults, so they are read again on each tick.
                Text(Self.status(connected: AIAppUse.last(AIAppUse.connectedKey, in: defaults),
                                 read: AIAppUse.last(AIAppUse.readKey, in: defaults), now: context.date))
                    .wrappingCaption()
            }
        }
    }
}
