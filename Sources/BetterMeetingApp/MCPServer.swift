import Foundation

/// A JSON value in an MCP message.
enum JSON: Codable, Equatable, Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: JSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSON)...) { self = .object(Dictionary(elements) { $1 }) }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSON].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    subscript(key: String) -> JSON? {
        if case .object(let fields) = self { fields[key] } else { nil }
    }

    var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    var number: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    var bool: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    /// Compact JSON with sorted keys, for messages and tool text.
    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }
}

/// A JSON-RPC error that goes back to the client.
struct MCPError: Error, Equatable {
    let code: Int
    let message: String

    static func invalidParams(_ message: String) -> MCPError { MCPError(code: -32602, message: message) }
}

/// The last AI app that connected to the server, and the last one that read meetings, for Options → AI apps.
/// The server process writes them; the menu bar app reads them from the same defaults.
struct AIAppUse: Equatable {
    static let connectedKey = "mcpLastConnection"
    static let readKey = "mcpLastRead"

    let app: String
    let date: Date

    static func record(_ app: String, at date: Date = Date(), as key: String, in defaults: UserDefaults) {
        defaults.set(["app": app, "date": date], forKey: key)
    }

    static func last(_ key: String, in defaults: UserDefaults) -> AIAppUse? {
        guard let fields = defaults.dictionary(forKey: key), let app = fields["app"] as? String,
              let date = fields["date"] as? Date else { return nil }
        return AIAppUse(app: app, date: date)
    }

    /// The name the client gives in `initialize`, with common clients spelled as their apps.
    static func name(of clientInfo: JSON?) -> String {
        switch clientInfo?["title"]?.string ?? clientInfo?["name"]?.string ?? "" {
        case "": "An AI app"
        case "claude-code": "Claude Code"
        case "codex-mcp-client": "Codex"
        case "claude-ai": "Claude"
        case let name: name
        }
    }
}

/// The MCP server: JSON-RPC 2.0, one message per line on stdin and stdout. It only reads the meeting folders.
final class MCPServer {
    /// Newest first. Audio content in a tool result needs 2025-03-26 or newer.
    static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    let tools: MeetingTools
    /// Where connections and reads are logged for Options → AI apps; nil keeps no log.
    let log: UserDefaults?
    private(set) var protocolVersion = supportedVersions[0]
    private var client = AIAppUse.name(of: nil)

    init(tools: MeetingTools, log: UserDefaults? = nil) {
        self.tools = tools
        self.log = log
    }

    /// Only a read the switch allows is logged, so the page never shows a refused request as a read.
    private func logRead() {
        guard let log, tools.allowed() else { return }
        AIAppUse.record(client, as: AIAppUse.readKey, in: log)
    }

    /// The reply to one message, or nil for a notification or a response.
    func handle(_ message: JSON) async -> JSON? {
        guard case .object(let fields) = message else {
            return Self.error(id: .null, MCPError(code: -32600, message: "Invalid request"))
        }
        guard let method = fields["method"]?.string else {
            // A response to a server request; this server sends none, so there is nothing to answer.
            return fields["result"] != nil || fields["error"] != nil
                ? nil : Self.error(id: fields["id"] ?? .null, MCPError(code: -32600, message: "Invalid request"))
        }
        guard let id = fields["id"] else { return nil }
        do {
            return ["jsonrpc": "2.0", "id": id, "result": try await result(for: method, params: fields["params"] ?? [:])]
        } catch let error as MCPError {
            return Self.error(id: id, error)
        } catch {
            return Self.error(id: id, MCPError(code: -32603, message: error.localizedDescription))
        }
    }

    private func result(for method: String, params: JSON) async throws -> JSON {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string ?? ""
            protocolVersion = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
            client = AIAppUse.name(of: params["clientInfo"])
            if let log { AIAppUse.record(client, as: AIAppUse.connectedKey, in: log) }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            return [
                "protocolVersion": .string(protocolVersion),
                "capabilities": ["tools": ["listChanged": false], "resources": ["listChanged": false]],
                "serverInfo": ["name": "better-meeting", "title": "Better Meeting", "version": .string(version)],
                "instructions": .string(MeetingTools.instructions),
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": .array(tools.definitions())]
        case "tools/call":
            guard let name = params["name"]?.string else { throw MCPError.invalidParams("Give the tool name.") }
            logRead()
            return try await tools.call(name, arguments: params["arguments"] ?? [:], audioContent: protocolVersion >= "2025-03-26")
        case "resources/list":
            return ["resources": .array(try tools.transcriptResources())]
        case "resources/templates/list":
            return ["resourceTemplates": []]
        case "resources/read":
            guard let uri = params["uri"]?.string else { throw MCPError.invalidParams("Give the resource URI.") }
            logRead()
            return ["contents": [try tools.readResource(uri)]]
        default:
            throw MCPError(code: -32601, message: "Method not found: \(method)")
        }
    }

    static func error(id: JSON, _ error: MCPError) -> JSON {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(error.code), "message": .string(error.message)]]
    }

    /// Serves one client until stdin closes. `--root <folder>` reads another save folder.
    static func run(arguments: [String]) -> Never {
        var root: URL?
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            switch argument {
            case "--root":
                guard let path = remaining.popFirst() else { fail("--root needs a folder path.") }
                root = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            default:
                fail("Unknown argument \(argument). Use: BetterMeeting mcp [--root <folder>]")
            }
        }
        // A client that quits must not stop this process with SIGPIPE before stdin closes.
        signal(SIGPIPE, SIG_IGN)
        let tools = MeetingTools(root: root ?? AppModel.savedOutputRoot(in: .standard)) {
            MeetingTools.isAllowed(in: .standard)
        }
        Task {
            try? await serve(FileHandle.standardInput.bytes, with: MCPServer(tools: tools, log: .standard)) {
                try FileHandle.standardOutput.write(contentsOf: $0)
            }
            exit(0)
        }
        dispatchMain()
    }

    /// Answers each message until the input ends. A message ends only at a "\n" byte: `AsyncLineSequence` also
    /// splits at U+2028 and U+2029, which may stand unescaped in a JSON string.
    static func serve<Bytes: AsyncSequence>(_ bytes: Bytes, with server: MCPServer,
                                            write: (Data) throws -> Void) async throws where Bytes.Element == UInt8 {
        var line = Data()
        func answer() async throws {
            defer { line.removeAll(keepingCapacity: true) }
            guard line.contains(where: { ![9, 10, 13, 32].contains($0) }) else { return }
            let reply: JSON?
            if let message = try? JSONDecoder().decode(JSON.self, from: line) {
                reply = await server.handle(message)
            } else {
                reply = error(id: .null, MCPError(code: -32700, message: "Parse error"))
            }
            if let reply { try write(reply.encoded() + Data("\n".utf8)) }
        }
        for try await byte in bytes {
            if byte == UInt8(ascii: "\n") { try await answer() } else { line.append(byte) }
        }
        try await answer()
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(64)
    }
}
