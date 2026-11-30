import AVFoundation
import XCTest
@testable import BetterMeetingApp

final class MCPServerTests: XCTestCase {
    private var root: URL!
    private var clips: URL!

    override func setUp() {
        root = makeTempRoot("MCPServer")
        clips = root.appendingPathComponent(".clips", isDirectory: true)
    }

    override func tearDown() {
        removeTempRoot(root)
    }

    private func tools(audio: @escaping () -> Bool = { false }) -> MeetingTools {
        MeetingTools(root: root, clipsFolder: clips, audioAllowed: audio)
    }

    private func makeMeeting(_ title: String, at date: Date = Date(timeIntervalSince1970: 1_790_000_000),
                             segments: [TranscriptSegment] = [], in folder: URL? = nil) throws -> URL {
        let meeting = try MeetingArtifacts.createDirectory(in: folder ?? root, title: title, recordedAt: date)
        try MeetingArtifacts.write(title: title, recordedAt: date, duration: 30, segments: segments, to: meeting)
        return meeting
    }

    private func call(_ tools: MeetingTools, _ name: String, _ arguments: JSON, audioContent: Bool = true) async throws
        -> (text: String, isError: Bool, content: [JSON]) {
        let result = try await tools.call(name, arguments: arguments, audioContent: audioContent)
        guard case .array(let content)? = result["content"] else { throw ToolError("no content") }
        return (content.first?["text"]?.string ?? "", result["isError"] == true, content)
    }

    private func object(_ text: String) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: Data(text.utf8))
    }

    /// The server runs in its own process, so a scan must not roll back a transcript the app is replacing.
    /// `MeetingArtifacts.meeting(in:)` restores the previous files from an uncommitted stage; reading through it fails this test.
    func testReadingNeverRestoresATranscriptTheAppIsReplacing() async throws {
        let folder = try makeMeeting("Weekly sync", segments: [TranscriptSegment(start: 0, end: 2, text: "New text", language: nil)])
        let stage = folder.appendingPathComponent(".transcript-in-progress", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        for name in ["transcript.md", "transcript.json", "metadata.json"] {
            try Data("old".utf8).write(to: stage.appendingPathComponent("previous-" + name))
        }
        let tools = tools()

        _ = try await call(tools, "list_meetings", [:])
        let transcript = try await call(tools, "get_transcript", ["id": .string(folder.lastPathComponent)])
        _ = try tools.transcriptResources()

        XCTAssertTrue(transcript.text.contains("New text"))
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8).contains("New text"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
    }

    /// An id names one folder in the save folder. Without the check, "../secret" reads a meeting outside it.
    func testMeetingIdCannotLeaveTheSaveFolder() async throws {
        let library = root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let outside = try makeMeeting("Secret", segments: [TranscriptSegment(start: 0, end: 1, text: "Private", language: nil)])
        let tools = MeetingTools(root: library, clipsFolder: clips) { true }

        for id in ["../\(outside.lastPathComponent)", ".", ".."] {
            let result = try await call(tools, "get_transcript", ["id": .string(id)])
            XCTAssertTrue(result.isError, id)
            XCTAssertFalse(result.text.contains("Private"), id)
        }
        XCTAssertThrowsError(try tools.readResource("bettermeeting://meeting/..%2F\(outside.lastPathComponent)/transcript.md"))
    }

    /// Audio is off by default: the tools are hidden and refuse to run. The setting is read on each request,
    /// so the app's switch applies without restarting the server.
    func testAudioToolsFollowTheAudioSetting() async throws {
        let folder = try makeMeeting("Call")
        try writeTone(to: folder.appendingPathComponent("audio.m4a"), seconds: 2)
        var allowed = false
        let server = MCPServer(tools: tools { allowed })
        func toolNames() async -> [String] {
            guard case .array(let tools)? = await server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])?["result"]?["tools"]
            else { return [] }
            return tools.compactMap { $0["name"]?.string }
        }

        var names = await toolNames()
        XCTAssertFalse(names.contains("get_audio"))
        XCTAssertFalse(names.contains("get_audio_file"))
        for name in ["get_audio", "get_audio_file"] {
            let refused = try await call(server.tools, name, ["id": .string(folder.lastPathComponent), "from": 0, "to": 1])
            XCTAssertTrue(refused.isError, name)
            XCTAssertTrue(refused.text.contains("Audio access is off"), name)
        }

        allowed = true
        names = await toolNames()
        XCTAssertTrue(names.contains("get_audio"))
        XCTAssertTrue(names.contains("get_audio_file"))
        let file = try await call(server.tools, "get_audio_file", ["id": .string(folder.lastPathComponent)])
        XCTAssertFalse(file.isError, file.text)
    }

    func testProtocolNegotiationAndErrors() async throws {
        let server = MCPServer(tools: tools())
        func initialize(_ version: String) async -> String? {
            await server.handle(["jsonrpc": "2.0", "id": "a", "method": "initialize",
                                 "params": ["protocolVersion": .string(version), "capabilities": [:]]])?["result"]?["protocolVersion"]?.string
        }

        let older = await initialize("2025-03-26")
        XCTAssertEqual(older, "2025-03-26")
        let unknown = await initialize("2099-01-01")
        XCTAssertEqual(unknown, MCPServer.supportedVersions[0])
        let notification = await server.handle(["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertNil(notification)
        let unknownMethod = await server.handle(["jsonrpc": "2.0", "id": 7, "method": "prompts/list"])
        XCTAssertEqual(unknownMethod?["error"]?["code"], -32601)
        XCTAssertEqual(unknownMethod?["id"], 7)
        let unknownTool = await server.handle(["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "delete_meeting"]])
        XCTAssertEqual(unknownTool?["error"]?["code"], -32602)
    }

    /// U+2028 may stand unescaped in a JSON string. Splitting input with `AsyncLineSequence` cut this request in two
    /// and left it without an answer. The last message may also end without a newline.
    func testServeSplitsMessagesOnlyAtNewlines() async throws {
        let input = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"search_meetings\","
            + "\"arguments\":{\"query\":\"launch\u{2028}date\"}}}\r\n\n{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"ping\"}"
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in Data(input.utf8) { continuation.yield(byte) }
            continuation.finish()
        }
        var replies: [JSON] = []

        try await MCPServer.serve(bytes, with: MCPServer(tools: tools())) {
            replies.append(try JSONDecoder().decode(JSON.self, from: $0))
        }

        XCTAssertEqual(replies.map { $0["id"] }, [5, 6])
        XCTAssertEqual(replies.compactMap { $0["error"] }, [])
    }

    /// Ranges keep the header and the lines that the user added under a timecode; a long reply says where to continue.
    func testMarkdownRangeKeepsEditedLinesAndSaysWhereToContinue() {
        let markdown = """
            # Planning
            - Duration: 00:05:00
            ## Transcript
            [00:00:10] Speaker 1: Intro
            [00:01:00] [uk] Speaker 2: Budget
            My note about the budget
            [00:02:00] Speaker 1: Hiring
            [00:03:00] Speaker 1: Wrap up
            """

        XCTAssertEqual(MeetingTools.markdown(markdown, from: 60, to: 90), """
            # Planning
            - Duration: 00:05:00
            ## Transcript
            [00:01:00] [uk] Speaker 2: Budget
            My note about the budget
            """)

        let cut = MeetingTools.markdown(markdown, from: 0, to: .infinity, limit: 100)
        XCTAssertTrue(cut.hasSuffix("Call get_transcript with from \"00:01:00\" to read more.]"), cut)
        XCTAssertFalse(cut.contains("Budget"))

        XCTAssertTrue(MeetingTools.markdown(markdown, from: 600, to: 700).hasSuffix("[No transcript lines in this time range.]"))
    }

    func testTimeArgumentsAcceptSecondsAndTimecodes() throws {
        XCTAssertEqual(try MeetingTools.seconds(75, name: "from"), 75)
        XCTAssertEqual(try MeetingTools.seconds("75.5", name: "from"), 75.5)
        XCTAssertEqual(try MeetingTools.seconds("01:15", name: "from"), 75)
        XCTAssertEqual(try MeetingTools.seconds("01:02:03", name: "from"), 3723)
        for bad: JSON in ["-5", "1:2:3:4", "soon", -1, true] {
            XCTAssertThrowsError(try MeetingTools.seconds(bad, name: "from"), "\(bad)")
        }
    }

    /// Search must find the user's edits in transcript.md and show the matching line with its timecode.
    func testSearchShowsMatchingLinesFromEditedTranscript() async throws {
        let folder = try makeMeeting("Design review", segments: [TranscriptSegment(start: 61, end: 64, text: "Next step", language: nil)])
        _ = try makeMeeting("Other", at: Date(timeIntervalSince1970: 1_780_000_000))
        let file = folder.appendingPathComponent("transcript.md")
        try (try String(contentsOf: file, encoding: .utf8) + "[00:02:05] Speaker 1: The büdget is approved\n")
            .write(to: file, atomically: true, encoding: .utf8)

        let result = try await call(tools(), "search_meetings", ["query": "BUDGET"])
        let found = try object(result.text)

        guard case .array(let meetings)? = found["meetings"] else { return XCTFail(result.text) }
        XCTAssertEqual(found["total"], 1)
        XCTAssertEqual(meetings.first?["id"], .string(folder.lastPathComponent))
        XCTAssertEqual(meetings.first?["matching_lines"], ["[00:02:05] Speaker 1: The büdget is approved"])
    }

    func testListFiltersByDayInclusively() async throws {
        let day = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T12:00:00Z"))
        _ = try makeMeeting("Today", at: day)
        _ = try makeMeeting("Yesterday", at: day.addingTimeInterval(-86_400))
        let localDay = { (date: Date) -> String in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: date)
        }

        let result = try object(try await call(tools(), "list_meetings",
                                               ["since": .string(localDay(day)), "until": .string(localDay(day))]).text)

        XCTAssertEqual(result["total"], 1)
        guard case .array(let meetings)? = result["meetings"] else { return XCTFail("no meetings") }
        XCTAssertEqual(meetings.first?["title"], "Today")
    }

    /// Clips must cover the asked range, stop at the end of the audio, and stay small enough for a tool result.
    func testAudioClipCoversTheRangeAsSmallMonoAudio() async throws {
        let folder = try makeMeeting("Call")
        try writeTone(to: folder.appendingPathComponent("audio.m4a"), seconds: 5)
        let tools = tools { true }
        let id = JSON.string(folder.lastPathComponent)

        let clip = try await call(tools, "get_audio", ["id": id, "from": "1", "to": "00:03"])
        XCTAssertFalse(clip.isError, clip.text)
        let info = try object(clip.text)
        let file = URL(fileURLWithPath: try XCTUnwrap(info["file"]?.string))
        XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL, clips.standardizedFileURL)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        let description = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
        XCTAssertEqual(description.mChannelsPerFrame, 1)
        XCTAssertEqual(description.mSampleRate, 16_000)
        XCTAssertEqual(clip.content.last?["type"], "audio")
        XCTAssertEqual(clip.content.last?["data"]?.string.flatMap { Data(base64Encoded: $0) }, try Data(contentsOf: file))

        // Each AI app runs its own server, so two requests for one range must not write the same file.
        let again = try object(try await call(tools, "get_audio", ["id": id, "from": "1", "to": "00:03"]).text)
        XCTAssertNotEqual(again["file"], info["file"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        let end = try object(try await call(tools, "get_audio", ["id": id, "from": 4, "to": 10]).text)
        XCTAssertEqual(try XCTUnwrap(end["to"]?.number), 5, accuracy: 0.1)

        let tooLong = try await call(tools, "get_audio", ["id": id, "from": 0, "to": 61])
        XCTAssertTrue(tooLong.isError)
        let pastEnd = try await call(tools, "get_audio", ["id": id, "from": 6, "to": 8])
        XCTAssertTrue(pastEnd.isError)
        // Clients on 2024-11-05 do not know audio content, so they get only the file path.
        let older = try await call(tools, "get_audio", ["id": id, "from": 0, "to": 1], audioContent: false)
        XCTAssertEqual(older.content.count, 1)
    }

    func testSetupTextKeepsPathsWithQuotesAndSpaces() throws {
        let path = "/Applications/My \"Better\" Meeting\\.app/Contents/MacOS/BetterMeeting"

        let config = try JSONSerialization.jsonObject(with: Data(AIAppSetup.claudeApp.text(executable: path).utf8)) as? [String: Any]
        let server = (config?["mcpServers"] as? [String: Any])?["better-meeting"] as? [String: Any]
        XCTAssertEqual(server?["command"] as? String, path)
        XCTAssertEqual(server?["args"] as? [String], ["mcp"])
        XCTAssertTrue(AIAppSetup.codex.text(executable: path)
            .contains(#"command = "/Applications/My \"Better\" Meeting\\.app/Contents/MacOS/BetterMeeting""#))

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        let command = AIAppSetup.claudeCode.text(executable: path)
        shell.arguments = ["-f", "-c", "claude() { print -rl -- \"$@\" }; " + command]
        let pipe = Pipe()
        shell.standardOutput = pipe
        try shell.run()
        shell.waitUntilExit()
        let words = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        XCTAssertEqual(words.suffix(2), [path, "mcp"])
    }

    /// The long setup help must wrap inside the fixed 360-point panel, after a copy and with audio on.
    @MainActor
    func testAIAppsPageKeepsThePanelWidth() throws {
        let (defaults, suite, tempRoot) = try makeTempDefaults("MCPOptions")
        defer { removeTempDefaults(defaults, suite: suite, root: tempRoot) }
        let model = makeModel(defaults)
        model.allowsAssistantAudio = true
        XCTAssertTrue(defaults.bool(forKey: MeetingTools.audioAccessKey))

        let view = hostingView(CaptureOptionsView(page: .aiApps), model: model)
        XCTAssertEqual(view.fittingSize.width, 360)
        XCTAssertLessThan(view.fittingSize.height, 740)
        try writePanelPreview(view, name: "options-ai-apps")
    }

    private func writeTone(to url: URL, seconds: Double) throws {
        let rate = 48_000.0
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        ])
        let buffer = try silentBuffer(rate: rate, frames: AVAudioFrameCount(rate * seconds))
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(buffer.frameLength) { samples[index] = 0.3 * sin(Float(index) * 2 * .pi * 440 / Float(rate)) }
        try file.write(from: buffer)
        file.close()
    }
}
