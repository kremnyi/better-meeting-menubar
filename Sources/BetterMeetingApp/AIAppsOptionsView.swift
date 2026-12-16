import AppKit
import SwiftUI

struct AIAppsOptionsView: View {
    @Binding var allowed: Bool
    var defaults: UserDefaults = .standard
    var executable = Bundle.main.executablePath ?? ""
    @State private var copied = false
    @Environment(\.colorScheme) private var colorScheme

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

    /// What the page says about the last AI app that used the server, led by the switch state when access is off.
    static func status(connected: AIAppUse?, read: AIAppUse?, now: Date, allowed: Bool = true) -> String {
        let off = "Off. AI apps get an error for every request."
        guard allowed else { return [off, history(connected: connected, read: read, now: now)].compactMap { $0 }.joined(separator: " ") }
        return history(connected: connected, read: read, now: now) ?? "No AI app has connected yet."
    }

    private static func history(connected: AIAppUse?, read: AIAppUse?, now: Date) -> String? {
        func ago(_ date: Date) -> String {
            guard now.timeIntervalSince(date) >= 60 else { return "just now" }
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            return formatter.localizedString(for: date, relativeTo: now)
        }
        if let read { return "\(read.app) last read your meetings \(ago(read.date))." }
        if let connected { return "\(connected.app) connected \(ago(connected.date)) and has not read meetings yet." }
        return nil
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
            // The switch comes first: it is what a later visit checks, and its caption is the disclosure to read before setup.
            Toggle("Let AI apps read meetings", isOn: $allowed)
                .setting(help: "When this is off, AI apps get an error for every request. A change applies at once.",
                         caption: "Includes transcripts, audio, and calendar attendees.\nThe AI app sends what it reads to its own service.")
            VStack(alignment: .leading, spacing: 6) {
                if let folder = Self.outsideApplications(executable: executable) {
                    // Before the button: the AI app keeps the path it is given, so the move must come first.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.attention(colorScheme))
                            .accessibilityLabel("Warning")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Move Better Meeting to Applications before you copy the prompt. The AI app keeps the path it runs from:")
                            Text(folder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                }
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
            }
            Divider()
            TimelineView(.periodic(from: .now, by: 30)) { context in
                // The MCP server is another process; it writes these defaults, so they are read again on each tick.
                Text(Self.status(connected: AIAppUse.last(AIAppUse.connectedKey, in: defaults),
                                 read: AIAppUse.last(AIAppUse.readKey, in: defaults), now: context.date, allowed: allowed))
                    .wrappingCaption()
            }
        }
    }
}
