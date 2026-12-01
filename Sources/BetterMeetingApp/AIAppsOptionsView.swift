import AppKit
import SwiftUI

enum AIAppSetup {
    /// A prompt for the AI app itself: it adds the server in its own config. The app's binary is the server.
    static func prompt(executable: String) -> String {
        let quoted = AssistantHandoff.shellQuoted(executable)
        return """
            Add the Better Meeting MCP server to this AI app at user level, so that it works in every project.
            - Name: better-meeting
            - Type: local stdio server
            - Command: \(executable)
            - Arguments: mcp
            Use this app's own way to add an MCP server. In Claude Code, run `claude mcp add --scope user better-meeting -- \(quoted) mcp`. \
            In Codex, run `codex mcp add better-meeting -- \(quoted) mcp`. \
            In the Claude app, add the server to mcpServers in claude_desktop_config.json.
            Then tell me to restart the app.
            """
    }
}

struct AIAppsOptionsView: View {
    @Binding var allowed: Bool
    var executable = Bundle.main.executablePath ?? ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Claude and Codex can search and read your saved meetings, transcripts and audio through MCP.")
                .wrappingCaption()
            Toggle("Let AI apps read meetings", isOn: $allowed)
                .setting(help: "When this is off, AI apps get an error for every request. A change applies at once.",
                         caption: "This includes audio. Audio holds the voice of everyone in the meeting.")
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AIAppSetup.prompt(executable: executable), forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy setup prompt", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                Text("Paste it into Claude Code, Codex, or the Claude app's Code tab. The AI app adds Better Meeting, then you restart that app.")
                    .wrappingCaption()
            }
            Text("The AI app sends what it reads to its own service. Better Meeting sends nothing itself.")
                .wrappingCaption()
        }
    }
}
