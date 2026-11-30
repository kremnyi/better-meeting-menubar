import AppKit
import SwiftUI

/// How each AI app adds the Better Meeting MCP server. The app's own binary is the server: `BetterMeeting mcp`.
enum AIAppSetup: CaseIterable, Identifiable {
    case claudeCode
    case claudeApp
    case codex

    var id: Self { self }

    var buttonTitle: String {
        switch self {
        case .claudeCode: "Copy Claude Code command"
        case .claudeApp: "Copy Claude app config"
        case .codex: "Copy Codex config"
        }
    }

    var help: String {
        switch self {
        case .claudeCode: "Run the copied command in Terminal."
        case .claudeApp: "In the Claude app, open Settings → Developer → Edit Config, and add this server to mcpServers in claude_desktop_config.json."
        case .codex: "Add the copied lines to ~/.codex/config.toml. The Codex app and Codex CLI both use this file."
        }
    }

    func text(executable: String) -> String {
        switch self {
        case .claudeCode:
            return "claude mcp add --scope user better-meeting -- \(AssistantHandoff.shellQuoted(executable)) mcp"
        case .claudeApp:
            let config: [String: Any] = ["mcpServers": ["better-meeting": ["command": executable, "args": ["mcp"]]]]
            let data = (try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: data, as: UTF8.self)
        case .codex:
            return """
            [mcp_servers.better-meeting]
            command = \(Self.tomlString(executable))
            args = ["mcp"]
            """
        }
    }

    static func tomlString(_ text: String) -> String {
        var escaped = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: escaped += String(format: "\\u%04X", scalar.value)
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }
}

struct AIAppsOptionsView: View {
    @Binding var allowsAudio: Bool
    var executable = Bundle.main.executablePath ?? ""
    @State private var copied: AIAppSetup?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Claude and Codex can search and read your saved meetings through MCP. Add Better Meeting to an AI app, then restart that app.")
                .wrappingCaption()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(AIAppSetup.allCases) { setup in
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(setup.text(executable: executable), forType: .string)
                        copied = setup
                    } label: {
                        Label(copied == setup ? "Copied" : setup.buttonTitle,
                              systemImage: copied == setup ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .help(setup.help)
                }
            }
            if let copied {
                Text(copied.help).wrappingCaption()
            }
            Toggle("Allow audio access", isOn: $allowsAudio)
                .setting(help: "AI apps can get audio clips of up to 60 seconds and the path of the full audio file. Audio holds the voice of everyone in the meeting.",
                         caption: "Restart the AI app after you change this.")
            Text("The AI app sends what it reads to its own service. Better Meeting sends nothing itself.")
                .wrappingCaption()
        }
    }
}
