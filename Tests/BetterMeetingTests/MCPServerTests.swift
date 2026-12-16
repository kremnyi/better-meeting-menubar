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

    private func tools(allowed: @escaping () -> Bool = { true }) -> MeetingTools {
        MeetingTools(root: root, clipsFolder: clips, allowed: allowed)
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
    /// The switch is read on each request: turning it off stops a running server at once, for every tool and
    /// resource, and turning it on again needs no restart.
    func testAccessSwitchStopsEveryReadAtOnce() async throws {
        let folder = try makeMeeting("Call", segments: [TranscriptSegment(start: 0, end: 1, text: "Hello", language: nil)])
        try writeTone(to: folder.appendingPathComponent("audio.m4a"), seconds: 2)
        let id: JSON = .string(folder.lastPathComponent)
        var allowed = false
        let server = MCPServer(tools: tools { allowed })
        let calls: [(String, JSON)] = [
            ("list_meetings", [:]), ("search_meetings", ["query": "Hello"]), ("get_meeting", ["id": id]),
            ("get_transcript", ["id": id]), ("get_audio", ["id": id, "from": 0, "to": 1]), ("get_audio_file", ["id": id]),
        ]
        func resources() async -> JSON? {
            await server.handle(["jsonrpc": "2.0", "id": 1, "method": "resources/list"])?["result"]?["resources"]
        }
        let uri = JSON.string(MeetingTools.resourceURI(of: try XCTUnwrap(MeetingArtifacts.savedMeeting(in: folder))))
        func readResource() async -> JSON? {
            await server.handle(["jsonrpc": "2.0", "id": 2, "method": "resources/read", "params": ["uri": uri]])
        }

        for (name, arguments) in calls {
            let refused = try await call(server.tools, name, arguments)
            XCTAssertTrue(refused.isError, name)
            XCTAssertEqual(refused.text, MeetingTools.accessOffMessage, name)
        }
        let hiddenResources = await resources()
        XCTAssertEqual(hiddenResources, [])
        let refusedRead = await readResource()
        XCTAssertNil(refusedRead?["result"])
        XCTAssertNotNil(refusedRead?["error"])

        allowed = true
        for (name, arguments) in calls {
            let result = try await call(server.tools, name, arguments)
            XCTAssertFalse(result.isError, "\(name): \(result.text)")
        }
        guard case .array(let listed)? = await resources() else { return XCTFail("No resources") }
        XCTAssertEqual(listed.count, 1)
        let read = await readResource()
        XCTAssertNotNil(read?["result"])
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
    func testMarkdownRangeKeepsEditedLinesAndSaysWhereToContinue() throws {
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

        // An edited part longer than one reply must not send the AI app back to the same timecode forever.
        let pasted = "# Notes\n[00:00:05] Short\n[00:00:10] " + String(repeating: "word ", count: 100)
            + "\nMore of the same paste\n[00:00:20] After"
        let first = MeetingTools.markdown(pasted, from: 10, to: .infinity, limit: 100)
        XCTAssertTrue(first.contains("[00:00:10] word"), first)
        XCTAssertTrue(first.hasSuffix("Call get_transcript with from \"00:00:20\" to read more.]"), first)
        XCTAssertTrue(MeetingTools.markdown(pasted, from: 20, to: .infinity, limit: 100).hasSuffix("[00:00:20] After"))

        let edited = "[00:00:10] A\n" + String(repeating: "note ", count: 40) + "\n[00:00:20] Next"
        let page = MeetingTools.markdown(edited, from: 10, to: .infinity, limit: 80, turns: true)
        XCTAssertTrue(page.hasSuffix("with from \"00:00:20\" to read more.]"), page)

        let fractional = "[00:00:10.1] One\n[00:00:10.5] Two"
        let cutAtFraction = MeetingTools.markdown(fractional, from: 10, to: .infinity, limit: 22)
        XCTAssertTrue(cutAtFraction.hasSuffix("with from \"10.5\" to read more.]"), cutAtFraction)
        XCTAssertEqual(MeetingTools.markdown(fractional, from: 10.5, to: .infinity, limit: 22), "[00:00:10.5] Two")
        let rows = [10.1, 10.504].map { TranscriptSegment(start: $0, end: $0 + 0.1, text: "OK", language: nil) }
        let chunk = MeetingTools.segments(rows, id: "call", from: 10, to: .infinity, limit: 90)
        XCTAssertEqual(chunk["next_from"]?.number, 10.504)
        let edge = [TranscriptSegment(start: 10.1, end: 10.2, text: "OK", language: nil),
                    TranscriptSegment(start: 10.504, end: 10.504, text: "OK", language: nil)]
        let edgeFrom = try XCTUnwrap(MeetingTools.segments(edge, id: "call", from: 10, to: .infinity, limit: 90)["next_from"]?.number)
        XCTAssertEqual(MeetingTools.segments(edge, id: "call", from: edgeFrom, to: .infinity, limit: 90)["segments"],
                       .array([.object(["start": .double(10.5), "end": .double(10.5), "text": "OK"])]),
                       "A page must not skip a zero-length line at its edge")
    }

    /// One line per segment repeats the timecode and speaker every few words; turns must join only a speaker's own
    /// consecutive lines, keep edited lines apart, and keep a timecode at least each minute so a range can still start there.
    func testTurnsJoinASpeakersLinesAndKeepEditsApart() {
        let markdown = """
            ## Transcript
            [00:00:10] [uk] Speaker 1: Hello.
            [00:00:12] [uk] Speaker 1: Shall we start?
            [00:00:14] Speaker 2: Yes.
            My note
            [00:00:20] Speaker 2: The budget.
            [00:00:25] Speaker 2: It is approved.
            [00:01:30] Speaker 2: Later point.
            [00:01:31] No speaker.
            [00:01:32] Also none.
            [00:01:40] Anna: Names typed in by hand.
            [00:01:41] Bob: Stay apart.
            [00:01:42] Bob: But Bob's lines join.
            """
        XCTAssertEqual(MeetingTools.markdown(markdown, from: 0, to: .infinity, turns: true), """
            ## Transcript
            [00:00:10] [uk] Speaker 1: Hello. Shall we start?
            [00:00:14] Speaker 2: Yes.
            My note
            [00:00:20] Speaker 2: The budget. It is approved.
            [00:01:30] Speaker 2: Later point.
            [00:01:31] No speaker. Also none.
            [00:01:40] Anna: Names typed in by hand.
            [00:01:41] Bob: Stay apart. But Bob's lines join.
            """)
        let crlf = "[00:00:10] Hello.\r\n[00:00:12] Ready?\r\n"
        XCTAssertEqual(MeetingTools.markdown(crlf, from: 0, to: .infinity, turns: true), "[00:00:10] Hello. Ready?\r\n")
    }

    /// A turn keeps only its first timecode, so a range that starts inside a turn must still get the turn's later lines.
    func testTranscriptRangeKeepsLinesInsideATurnThatStartedEarlier() async throws {
        let folder = try makeMeeting("Call", segments: [50, 55, 65, 75].map {
            TranscriptSegment(start: $0, end: $0 + 2, text: "Line at \(Int($0))", language: nil, speaker: 0)
        })
        let id = JSON.string(folder.lastPathComponent)
        let text = try await call(tools(), "get_transcript", ["id": id, "from": "00:01:00", "to": "00:01:10"]).text
        XCTAssertTrue(text.contains("[00:01:05] Speaker 1: Line at 65"), text)
        XCTAssertFalse(text.contains("Line at 55"), text)
        XCTAssertFalse(text.contains("Line at 75"), text)
    }

    func testDatesAcceptDayNamesAndTimeAgo() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T15:00:00Z"))
        let startOfToday = Calendar.current.startOfDay(for: now)
        XCTAssertEqual(try MeetingTools.date("today", name: "since", endOfDay: false, now: now), startOfToday)
        XCTAssertEqual(try MeetingTools.date("Yesterday", name: "since", endOfDay: false, now: now), startOfToday.addingTimeInterval(-86_400))
        XCTAssertEqual(try MeetingTools.date("yesterday", name: "until", endOfDay: true, now: now), startOfToday.addingTimeInterval(-0.001))
        XCTAssertEqual(try MeetingTools.date("7d", name: "since", endOfDay: false, now: now), now.addingTimeInterval(-7 * 86_400))
        XCTAssertEqual(try MeetingTools.date("36h", name: "since", endOfDay: false, now: now), now.addingTimeInterval(-36 * 3_600))
        XCTAssertEqual(try MeetingTools.date("2026-11-30T09:00:00Z", name: "since", endOfDay: false, now: now),
                       ISO8601DateFormatter().date(from: "2026-11-30T09:00:00Z"))
        for bad: JSON in ["soon", "-3d", "d", 5] {
            XCTAssertThrowsError(try MeetingTools.date(bad, name: "since", endOfDay: false, now: now), "\(bad)")
        }
    }

    /// Lists and searches grow with every meeting; past the AI app's limit for a tool result, it cuts or refuses the reply.
    func testLongListsAndSearchesFitInOneReply() async throws {
        for index in 0..<12 {
            _ = try makeMeeting("Budget review \(index)", at: Date(timeIntervalSince1970: 1_790_000_000 + Double(index) * 3_600),
                                segments: [TranscriptSegment(start: 0, end: 2, text: "The budget is approved", language: nil)])
        }
        let tools = MeetingTools(root: root, clipsFolder: clips, textLimit: 1_500) { true }

        for (name, arguments) in [("list_meetings", ["limit": 50]), ("search_meetings", ["query": "budget", "limit": 50])] as [(String, JSON)] {
            let result = try object(try await call(tools, name, arguments).text)
            guard case .array(let meetings)? = result["meetings"] else { return XCTFail(name) }
            XCTAssertEqual(result["total"], 12, name)
            XCTAssertEqual(result["truncated"], true, name)
            XCTAssertFalse(meetings.isEmpty, name)
            XCTAssertLessThan(meetings.count, 12, name)
            XCTAssertLessThanOrEqual(JSON.array(meetings).encoded().count, 1_500, name)
        }

        // A transcript read as a resource is cut like get_transcript, and says where to continue.
        let long = try makeMeeting("Long call", segments: (0..<200).map {
            TranscriptSegment(start: Double($0) * 5, end: Double($0) * 5 + 4, text: "Line \($0) of a long meeting", language: nil)
        })
        let resource = try tools.readResource(MeetingTools.resourceURI(of: try XCTUnwrap(MeetingArtifacts.meeting(in: long))))
        let text = try XCTUnwrap(resource["text"]?.string)
        XCTAssertLessThanOrEqual(text.count, 1_700)
        XCTAssertTrue(text.contains("get_transcript"), text)
    }

    func testTimeArgumentsAcceptSecondsAndTimecodes() throws {
        XCTAssertEqual(try MeetingTools.seconds(75, name: "from"), 75)
        XCTAssertEqual(try MeetingTools.seconds("75.5", name: "from"), 75.5)
        XCTAssertEqual(try MeetingTools.seconds("01:15", name: "from"), 75)
        XCTAssertEqual(try MeetingTools.seconds("01:02:03", name: "from"), 3723)
        XCTAssertEqual(MeetingTools.timecode(atStartOf: "[ 01:15.5 ] Edited"), 75.5)
        for bad: JSON in ["", "-5", "1:2:3:4", "1e308:00", "soon", -1, true] {
            XCTAssertThrowsError(try MeetingTools.seconds(bad, name: "from"), "\(bad)")
        }
    }

    /// Search must find the user's edits in transcript.md and show each passage with its timecode, best passage first.
    func testSearchShowsPassagesWithTimecodesFromEditedTranscript() async throws {
        let folder = try makeMeeting("Design review", segments: [TranscriptSegment(start: 61, end: 64, text: "Next step", language: nil)])
        _ = try makeMeeting("Other", at: Date(timeIntervalSince1970: 1_780_000_000))
        let file = folder.appendingPathComponent("transcript.md")
        try (try String(contentsOf: file, encoding: .utf8)
            + "[00:01:30] Speaker 1: The budget was late\n[00:02:05] Speaker 1: The büdget and the schedule are approved\n")
            .write(to: file, atomically: true, encoding: .utf8)

        let result = try await call(tools(), "search_meetings", ["query": "BUDGET schedules"])
        let found = try object(result.text)

        guard case .array(let meetings)? = found["meetings"] else { return XCTFail(result.text) }
        XCTAssertEqual(found["total"], 1)
        XCTAssertEqual(meetings.first?["id"], .string(folder.lastPathComponent))
        XCTAssertEqual(meetings.first?["matching_passages"], [
            ["time": "00:02:05", "text": "Speaker 1: The büdget and the schedule are approved"],
            ["time": "00:01:30", "text": "Speaker 1: The budget was late"],
        ])
    }

    /// An agent reads the first result first, so the best meeting must come first and the passages must stay short.
    func testSearchReturnsMeetingsBestFirstWithAtMostThreeShortPassages() async throws {
        let late = Date(timeIntervalSince1970: 1_791_000_000)
        _ = try makeMeeting("Weekly", at: late, segments: [TranscriptSegment(start: 5, end: 9, text: "We talked about the roadmap", language: nil)])
        let titled = try makeMeeting("Roadmap", segments: (0..<8).map {
            TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 5, text: "roadmap " + String(repeating: "x", count: 400), language: nil)
        })

        let found = try object(try await call(tools(), "search_meetings", ["query": "roadmap"]).text)

        guard case .array(let meetings)? = found["meetings"], case .array(let passages)? = meetings.first?["matching_passages"] else {
            return XCTFail("no meetings")
        }
        XCTAssertEqual(meetings.first?["id"], .string(titled.lastPathComponent), "The older meeting with the word in its title ranks first")
        XCTAssertEqual(passages.count, 3)
        XCTAssertTrue(passages.allSatisfy { ($0["text"]?.string?.count ?? 999) <= 200 && $0["time"]?.string?.count == 8 })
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
        let tools = tools()
        let id = JSON.string(folder.lastPathComponent)
        // Clips older than a day are deleted when the next clip is made; newer ones stay.
        try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        let stale = clips.appendingPathComponent("stale.m4a"), recent = clips.appendingPathComponent("recent.m4a")
        try Data([1]).write(to: stale)
        try Data([1]).write(to: recent)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)], ofItemAtPath: stale.path)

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
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))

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

    /// The prompt goes to an AI app that runs its commands in a shell, so a path with quotes, a backslash and
    /// spaces must reach the server command as one argument.
    /// Options → AI apps shows which app connected and which last read meetings. A request the switch refuses is not a read.
    @MainActor
    func testConnectionAndReadsAreLoggedForTheAIAppsPage() async throws {
        let (log, suite, tempRoot) = try makeTempDefaults("MCPUseLog")
        defer { removeTempDefaults(log, suite: suite, root: tempRoot) }
        _ = try makeMeeting("Call", segments: [TranscriptSegment(start: 0, end: 1, text: "Hello", language: nil)])
        var allowed = false
        let server = MCPServer(tools: tools { allowed }, log: log)
        _ = await server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                 "params": ["protocolVersion": "2025-06-18", "clientInfo": ["name": "claude-code", "version": "2"]]])
        XCTAssertEqual(AIAppUse.last(AIAppUse.connectedKey, in: log)?.app, "Claude Code")
        let list: JSON = ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_meetings"]]
        _ = await server.handle(list)
        XCTAssertNil(AIAppUse.last(AIAppUse.readKey, in: log), "A refused request is not a read")
        XCTAssertEqual(AIAppsOptionsView.status(connected: AIAppUse.last(AIAppUse.connectedKey, in: log), read: nil, now: Date()),
                       "Claude Code connected just now and has not read meetings yet.")

        allowed = true
        _ = await server.handle(list)
        let read = try XCTUnwrap(AIAppUse.last(AIAppUse.readKey, in: log))
        XCTAssertEqual(read.app, "Claude Code")
        XCTAssertEqual(AIAppsOptionsView.status(connected: nil, read: read, now: read.date.addingTimeInterval(7_200)),
                       "Claude Code last read your meetings 2 hours ago.")
        XCTAssertEqual(AIAppsOptionsView.status(connected: nil, read: read, now: read.date.addingTimeInterval(7_200), allowed: false),
                       "Off. AI apps get an error for every request. Claude Code last read your meetings 2 hours ago.")
        XCTAssertEqual(AIAppsOptionsView.status(connected: nil, read: nil, now: Date(), allowed: false),
                       "Off. AI apps get an error for every request.")
    }

    func testSetupPromptKeepsPathsWithQuotesAndSpaces() throws {
        let path = "/Applications/My \"Better\" Meeting\\.app/Contents/MacOS/BetterMeeting"
        let prompt = AIAppsOptionsView.setupPrompt(executable: path)
        XCTAssertTrue(prompt.contains("- Command: \(path)\n"))

        for tool in ["claude", "codex"] {
            let command = try XCTUnwrap(prompt.components(separatedBy: "`").first { $0.hasPrefix(tool + " mcp add") })
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
            shell.arguments = ["-f", "-c", "\(tool)() { print -rl -- \"$@\" }; " + command]
            let pipe = Pipe()
            shell.standardOutput = pipe
            try shell.run()
            shell.waitUntilExit()
            let words = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
            XCTAssertEqual(words.suffix(3), ["--", path, "mcp"], tool)
        }
    }

    /// The switch is off for a new install and saves its change; the page wraps inside the fixed 360-point panel.
    @MainActor
    func testAIAppsPageKeepsThePanelWidth() throws {
        let (defaults, suite, tempRoot) = try makeTempDefaults("MCPOptions")
        defer { removeTempDefaults(defaults, suite: suite, root: tempRoot) }
        let model = makeModel(defaults)
        XCTAssertFalse(model.allowsAIApps)
        XCTAssertFalse(MeetingTools.isAllowed(in: defaults))
        model.allowsAIApps = true
        XCTAssertTrue(MeetingTools.isAllowed(in: defaults))
        XCTAssertTrue(makeModel(defaults).allowsAIApps)
        model.allowsAIApps = false
        XCTAssertFalse(MeetingTools.isAllowed(in: defaults))
        XCTAssertFalse(makeModel(defaults).allowsAIApps)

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
