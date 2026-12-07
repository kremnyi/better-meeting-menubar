import AVFoundation
import Foundation

/// A tool failure that the AI app sees as the tool result, so the model can correct its request.
struct ToolError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// The MCP tools and resources. They only read the meeting folders and never repair or change them.
struct MeetingTools {
    /// The Options → AI apps switch. The server reads it on each request, so a change applies at once.
    static let accessKey = "mcpAccess"
    static let accessOffMessage = "Better Meeting does not let AI apps read meetings now. Turn on Better Meeting → Options → AI apps → Let AI apps read meetings."
    static let maxClipSeconds: TimeInterval = 60
    /// About 20,000 tokens, below the tool output limit of common clients.
    static let maxTextCharacters = 80_000
    static let defaultClipsFolder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Better Meeting/MCP clips", isDirectory: true)

    static let instructions = """
        Better Meeting saves meeting recordings and transcripts on this Mac. Find meetings with list_meetings or \
        search_meetings; each result has an id. Read a transcript with get_transcript. Transcript lines start with a \
        timecode like [00:12:34]. get_audio returns up to 60 seconds of audio for a time range. \
        In transcripts, You is the person who recorded the meeting. Speaker 1, Speaker 2, and so on are the other \
        voices, numbered again in each meeting, so they are not names and do not match across meetings. A name in \
        place of a label was typed in by the user.
        """

    let root: URL
    let clipsFolder: URL
    /// The longest text in one reply.
    let textLimit: Int
    let allowed: () -> Bool
    /// Kept between calls so a search reuses the transcript index while the files stay the same.
    private let library = MeetingLibrary()

    init(root: URL, clipsFolder: URL = Self.defaultClipsFolder, textLimit: Int = Self.maxTextCharacters,
         allowed: @escaping () -> Bool) {
        self.root = root
        self.clipsFolder = clipsFolder
        self.textLimit = textLimit
        self.allowed = allowed
    }

    /// Off by default: the user turns it on in Options → AI apps.
    static func isAllowed(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: accessKey) as? Bool ?? false
    }

    // MARK: Definitions

    func definitions() -> [JSON] {
        let id: JSON = ["type": "string", "description": "The meeting id from list_meetings or search_meetings."]
        let time = { (text: String) -> JSON in
            ["type": "string", "description": .string(text + " Seconds, such as \"75\", or a time, such as \"00:01:15\".")]
        }
        return [
            Self.tool("list_meetings", title: "List meetings",
                      description: "Lists saved meetings, newest first, with title, date, duration, and calendar event.",
                      properties: [
                          "since": ["type": "string", "description": .string("Only meetings on or after this date, such as 2026-11-01, "
                              + "2026-11-01T09:00:00Z, today, yesterday, or a time ago such as 7d or 36h.")],
                          "until": ["type": "string", "description": "Only meetings on or before this date, such as 2026-11-30, today, or yesterday."],
                          "limit": ["type": "integer", "minimum": 1, "maximum": 500, "description": "Most meetings to return. The default is 50."],
                      ]),
            Self.tool("search_meetings", title: "Search meetings",
                      description: "Finds meetings by title, transcript, or calendar event (title, attendees), best match first. "
                          + "Word endings and small typos do not matter. Put the text in quotes to require the exact phrase. "
                          + "Each result shows up to 3 matching transcript passages with their timecodes; "
                          + "read around one with get_transcript from and to.",
                      properties: [
                          "query": ["type": "string", "description": "The words or phrase to find. Case, accents, and word endings do not matter."],
                          "limit": ["type": "integer", "minimum": 1, "maximum": 100, "description": "Most meetings to return. The default is 20."],
                      ], required: ["query"]),
            Self.tool("get_meeting", title: "Get meeting details",
                      description: "Returns a meeting's saved metadata, calendar event, and file list.",
                      properties: ["id": id], required: ["id"]),
            Self.tool("get_transcript", title: "Get transcript",
                      description: "Returns a meeting transcript. Markdown is transcript.md, with the user's edits; "
                          + "a speaker's consecutive lines are joined into one turn. "
                          + "Segments are timed JSON from transcript.json, without the user's edits. "
                          + "Long transcripts are cut at about 80,000 characters; the reply says where to continue.",
                      properties: [
                          "id": id,
                          "format": ["type": "string", "enum": ["markdown", "segments"], "description": "The default is markdown."],
                          "from": time("Start of the time range."),
                          "to": time("End of the time range."),
                          "turns": ["type": "boolean", "description": "Markdown only. Set to false to get one line per transcript segment. The default is true."],
                      ], required: ["id"]),
            Self.tool("get_audio", title: "Get audio clip",
                      description: "Returns up to 60 seconds of a meeting's audio as an M4A clip (16 kHz mono; microphone and system audio mixed), "
                          + "and the clip's file path on this Mac.",
                      properties: [
                          "id": id,
                          "from": time("Start of the clip."),
                          "to": time("End of the clip, at most 60 seconds after from."),
                          "include_audio_data": ["type": "boolean", "description": "Set to false to get only the file path. The default is true."],
                      ], required: ["id", "from", "to"]),
            Self.tool("get_audio_file", title: "Get audio file",
                      description: "Returns the path, size, and duration of a meeting's full audio file on this Mac, without the audio data.",
                      properties: ["id": id], required: ["id"]),
        ]
    }

    private static func tool(_ name: String, title: String, description: String,
                             properties: [String: JSON], required: [String] = []) -> JSON {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": ["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) })],
            "annotations": ["readOnlyHint": true, "openWorldHint": false],
        ]
    }

    // MARK: Calls

    /// A `tools/call` result. A bad request or a failed read is a tool result with `isError`, not a protocol error.
    func call(_ name: String, arguments: JSON, audioContent: Bool) async throws -> JSON {
        do {
            guard allowed() else { throw ToolError(Self.accessOffMessage) }
            let content: [JSON]
            switch name {
            case "list_meetings": content = [Self.text(try listMeetings(arguments))]
            case "search_meetings": content = [Self.text(try searchMeetings(arguments))]
            case "get_meeting": content = [Self.text(try meetingDetails(arguments))]
            case "get_transcript": content = [try transcript(arguments)]
            case "get_audio": content = try await audioClip(arguments, audioContent: audioContent)
            case "get_audio_file": content = [Self.text(try await audioFile(arguments))]
            default: throw MCPError.invalidParams("Unknown tool: \(name)")
            }
            return ["content": .array(content)]
        } catch let error as MCPError {
            throw error
        } catch {
            let message = (error as? ToolError)?.message ?? error.localizedDescription
            return ["content": [["type": "text", "text": .string(message)]], "isError": true]
        }
    }

    func listMeetings(_ arguments: JSON) throws -> JSON {
        let since = try Self.date(arguments["since"], name: "since", endOfDay: false)
        let until = try Self.date(arguments["until"], name: "until", endOfDay: true)
        let limit = try Self.limit(arguments["limit"], default: 50, maximum: 500)
        let matches = try meetings().filter { meeting in
            since.map { meeting.recordedAt >= $0 } ?? true && until.map { meeting.recordedAt <= $0 } ?? true
        }
        return fitting(matches.prefix(limit).map(summary), total: matches.count,
                       note: "Ask with since and until, or with a smaller limit.")
    }

    func searchMeetings(_ arguments: JSON) throws -> JSON {
        guard let query = arguments["query"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            throw ToolError("Give the text to find in query.")
        }
        let limit = try Self.limit(arguments["limit"], default: 20, maximum: 100)
        let found = library.ranked(try meetings(), query: query)
        let matches = found.meetings
        let results: [JSON] = matches.prefix(limit).map { meeting in
            let markdown = (try? String(contentsOf: meeting.folderURL.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? ""
            // A few short passages keep the reply small; get_transcript with from and to reads the rest.
            let passages = found.query.map { MeetingSearch.passages(in: markdown, matching: $0, limit: 3) } ?? []
            guard case .object(var fields) = summary(meeting) else { return [:] }
            fields["matching_passages"] = .array(passages.map { passage in
                var entry: [String: JSON] = ["text": .string(String(passage.text.prefix(200)))]
                entry["time"] = passage.time.map { .string(Timecode.string($0)) }
                return .object(entry)
            })
            return .object(fields)
        }
        return fitting(results, total: matches.count, note: "Ask with a smaller limit or a more exact query.")
    }

    /// Keeps the meetings that fit in one reply, so a long list does not pass the AI app's limit for a tool result.
    private func fitting(_ meetings: [JSON], total: Int, note: String) -> JSON {
        var kept: [JSON] = []
        var size = 0
        for meeting in meetings {
            size += meeting.encoded().count + 1
            if size > textLimit {
                return ["total": .int(total), "meetings": .array(kept), "truncated": true,
                        "note": .string("Only \(kept.count) meetings fit in one reply. " + note)]
            }
            kept.append(meeting)
        }
        return ["total": .int(total), "meetings": .array(kept)]
    }

    func meetingDetails(_ arguments: JSON) throws -> JSON {
        let meeting = try findMeeting(arguments)
        guard case .object(var fields) = summary(meeting) else { return [:] }
        let folder = meeting.folderURL
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        fields["files"] = .array(names.filter { !$0.hasPrefix(".") }.sorted().map { name in
            let values = try? folder.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            return values?.isDirectory == true
                ? ["name": .string(name), "folder": true]
                : ["name": .string(name), "bytes": .int(values?.fileSize ?? 0)]
        })
        for (key, file) in [("metadata", "metadata.json"), ("calendar", "calendar.json")] {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(file)),
               let value = try? JSONDecoder().decode(JSON.self, from: data) {
                fields[key] = value
            }
        }
        return .object(fields)
    }

    func transcript(_ arguments: JSON) throws -> JSON {
        let meeting = try findMeeting(arguments)
        let from = try Self.seconds(arguments["from"], name: "from") ?? 0
        let to = try Self.seconds(arguments["to"], name: "to") ?? .infinity
        guard to >= from else { throw ToolError("to must be after from.") }
        switch arguments["format"]?.string ?? "markdown" {
        case "markdown":
            guard let markdown = try? String(contentsOf: meeting.folderURL.appendingPathComponent("transcript.md"), encoding: .utf8) else {
                throw ToolError("This meeting has no transcript yet.")
            }
            // Cut the range first: a turn keeps only its first timecode, so a turn that starts before `from` would drop its later lines.
            let text = Self.markdown(markdown, from: from, to: to, limit: textLimit)
            return ["type": "text", "text": .string(arguments["turns"]?.bool == false ? text : Self.turns(text))]
        case "segments":
            guard let data = try? Data(contentsOf: meeting.folderURL.appendingPathComponent("transcript.json")),
                  let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data) else {
                throw ToolError("This meeting has no transcript yet.")
            }
            return Self.text(Self.segments(segments, id: Self.id(of: meeting), from: from, to: to, limit: textLimit))
        default:
            throw ToolError("format must be markdown or segments.")
        }
    }

    /// Keeps the header and the lines in the range. A line without a timecode, such as an edited paragraph,
    /// belongs to the timecode above it.
    static func markdown(_ text: String, from: TimeInterval, to: TimeInterval, limit: Int = maxTextCharacters) -> String {
        let lines = text.components(separatedBy: "\n")
        var output: [String] = []
        var size = 0
        var current: TimeInterval?
        var timedLines = 0
        var cut: TimeInterval??
        for (index, line) in lines.enumerated() {
            if let time = timecode(atStartOf: line) { current = time }
            if let current, current < from || current > to { continue }
            if size + line.utf16.count + 1 > limit {
                if timedLines == 0, let time = current {
                    // One timed part is longer than a reply. Send its start and continue at the next timecode,
                    // or a request from this timecode would get the same cut again.
                    output.append(String(line.prefix(max(0, limit - size - 4))) + " […]")
                    cut = .some(lines[(index + 1)...].lazy.compactMap(timecode(atStartOf:)).first { $0 > time && $0 <= to })
                } else {
                    cut = .some(current)
                }
                break
            }
            output.append(line)
            size += line.utf16.count + 1
            if current != nil { timedLines += 1 }
        }
        if case .some(let time) = cut {
            output.append(time.map {
                "\n[Cut at \(Timecode.string($0)) to keep the reply short. Call get_transcript with from \"\(Timecode.string($0))\" to read more.]"
            } ?? "\n[Cut to keep the reply short.]")
        } else if timedLines == 0, from > 0 || to < .infinity {
            output.append("\n[No transcript lines in this time range.]")
        }
        return output.joined(separator: "\n")
    }

    /// The longest turn, so a monologue still has timecodes to cut and continue at.
    static let maxTurnSeconds: TimeInterval = 60
    static let maxTurnCharacters = 1_000

    /// Joins a speaker's consecutive transcript lines into one line at the first line's timecode. A line per segment repeats
    /// the timecode, language, and speaker every few words; turns cut 13% of the characters in real transcripts. Edited lines that do
    /// not start with a timecode end a turn and stay as they are.
    static func turns(_ text: String) -> String {
        var output: [String] = []
        var turn: (start: TimeInterval, speaker: String?, length: Int)?
        for line in text.components(separatedBy: "\n") {
            guard let time = timecode(atStartOf: line), let close = line.firstIndex(of: "]") else {
                turn = nil
                output.append(line)
                continue
            }
            var body = line[line.index(after: close)...].drop(while: { $0 == " " })
            // A language tag such as "[uk]" names the segment's language; the turn keeps its first one.
            if body.hasPrefix("["), let end = body.firstIndex(of: "]"), body.distance(from: body.startIndex, to: end) <= 6 {
                body = body[body.index(after: end)...].drop(while: { $0 == " " })
            }
            let speaker = speakerLabel(atStartOf: body)
            let words = speaker.map { body.dropFirst($0.count + 1).drop(while: { $0 == " " }) } ?? body
            if let current = turn, current.speaker == speaker, time - current.start <= maxTurnSeconds,
               current.length + words.count < maxTurnCharacters, !words.isEmpty, let last = output.indices.last {
                output[last] += " " + words
                turn?.length += words.count + 1
            } else {
                output.append(line)
                turn = (time, speaker, line.count)
            }
        }
        return output.joined(separator: "\n")
    }

    /// The name before the first colon: "Speaker 2" or "You" as the app writes them, or a name the user typed in.
    private static func speakerLabel(atStartOf text: Substring) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let label = text[..<colon]
        guard label.count <= 40, (1...3).contains(label.split(separator: " ").count) else { return nil }
        return String(label)
    }

    static func segments(_ segments: [TranscriptSegment], id: String, from: TimeInterval, to: TimeInterval,
                         limit: Int = maxTextCharacters) -> JSON {
        var items: [JSON] = []
        var size = 0
        var nextFrom: TimeInterval?
        for segment in segments where segment.end > from && segment.start <= to {
            let length = segment.text.utf16.count + 80
            if size + length > limit {
                nextFrom = segment.start
                break
            }
            var item: [String: JSON] = [
                "start": .double(rounded(segment.start)), "end": .double(rounded(segment.end)), "text": .string(segment.text),
            ]
            item["language"] = segment.language.map { .string($0) }
            item["speaker"] = segment.speakerLabel.map { .string($0) }
            items.append(.object(item))
            size += length
        }
        var result: [String: JSON] = ["id": .string(id), "segments": .array(items)]
        if let nextFrom {
            result["truncated"] = true
            result["next_from"] = .double(rounded(nextFrom))
        }
        return .object(result)
    }

    // MARK: Audio

    func audioClip(_ arguments: JSON, audioContent: Bool) async throws -> [JSON] {
        let meeting = try findMeeting(arguments)
        guard let from = try Self.seconds(arguments["from"], name: "from"),
              let to = try Self.seconds(arguments["to"], name: "to") else {
            throw ToolError("Give from and to for the clip.")
        }
        guard to > from else { throw ToolError("to must be after from.") }
        guard to - from <= Self.maxClipSeconds else {
            throw ToolError("A clip can be up to 60 seconds long. Ask for a shorter range, or use get_audio_file for the whole recording.")
        }
        let source = try audioSource(of: meeting)
        let fm = FileManager.default
        try fm.createDirectory(at: clipsFolder, withIntermediateDirectories: true)
        removeOldClips()
        // Each AI app runs its own server; a unique name keeps two requests for one range from sharing a file.
        let output = clipsFolder.appendingPathComponent(
            "\(Self.id(of: meeting)) \(Self.fileStamp(from))-\(Self.fileStamp(to)) \(UUID().uuidString.prefix(8)).m4a")
        let end: TimeInterval
        do {
            end = try await Self.exportClip(from: source, start: from, end: to, to: output)
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
        var content: [JSON] = [Self.text([
            "id": .string(Self.id(of: meeting)),
            "from": .double(Self.rounded(from)),
            "to": .double(Self.rounded(end)),
            "duration_seconds": .double(Self.rounded(end - from)),
            "file": .string(output.path),
            "mime_type": "audio/mp4",
        ])]
        if audioContent, arguments["include_audio_data"]?.bool != false {
            content.append(["type": "audio", "data": .string(try Data(contentsOf: output).base64EncodedString()), "mimeType": "audio/mp4"])
        }
        return content
    }

    func audioFile(_ arguments: JSON) async throws -> JSON {
        let meeting = try findMeeting(arguments)
        let source = try audioSource(of: meeting)
        let (_, tracks, duration) = try await Self.audioTracks(of: source)
        let types = ["m4a": "audio/mp4", "mp4": "video/mp4", "mov": "video/quicktime"]
        return [
            "id": .string(Self.id(of: meeting)),
            "file": .string(source.path),
            "bytes": .int((try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0),
            "duration_seconds": .double(Self.rounded(duration)),
            "audio_tracks": .int(tracks.count),
            "mime_type": .string(types[source.pathExtension] ?? "application/octet-stream"),
        ]
    }

    /// The extracted audio is smaller and faster to read than the screen recording.
    private func audioSource(of meeting: MeetingHistoryItem) throws -> URL {
        let names = ["audio.m4a"] + MeetingArtifacts.mediaFilenames.filter { $0 != "audio.m4a" }
        guard let url = names.lazy.map(meeting.folderURL.appendingPathComponent)
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw ToolError("This meeting has no audio file.")
        }
        return url
    }

    private static func audioTracks(of source: URL) async throws -> (AVURLAsset, [AVAssetTrack], TimeInterval) {
        let asset = AVURLAsset(url: source)
        do {
            return (asset, try await asset.loadTracks(withMediaType: .audio), try await asset.load(.duration).seconds)
        } catch {
            throw ToolError("The audio file cannot be read. If the meeting is still recording or processing, try again when it is done.")
        }
    }

    /// 16 kHz mono AAC at 32 kbps keeps speech clear and a 60-second clip near 240 KB, small enough for a tool result.
    static let clipSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
    ]

    /// Returns the end of the clip, which is earlier than `end` when the audio ends first.
    static func exportClip(from source: URL, start: TimeInterval, end: TimeInterval, to output: URL) async throws -> TimeInterval {
        let (asset, tracks, duration) = try await audioTracks(of: source)
        guard !tracks.isEmpty else { throw ToolError("The recording has no audio.") }
        guard start < duration else {
            throw ToolError("The audio is \(Timecode.string(duration)) long. Start the clip before that.")
        }
        let end = min(end, duration)
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                end: CMTime(seconds: end, preferredTimescale: 48_000))
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let samples = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        samples.audioMix = AudioExtractor.mix(for: source, tracks: tracks)
        reader.add(samples)
        let writer = try AVAssetWriter(outputURL: output, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: clipSettings)
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? ToolError("The audio clip cannot be made from this recording.")
        }
        writer.startSession(atSourceTime: range.start)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "Better Meeting MCP clip")) {
                while !done, input.isReadyForMoreMediaData {
                    if let buffer = samples.copyNextSampleBuffer(), input.append(buffer) { continue }
                    done = true
                    input.markAsFinished()
                    if reader.status == .reading { reader.cancelReading() }
                    if let error = reader.status == .failed ? reader.error : writer.status == .failed ? writer.error : nil {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? ToolError("The audio clip cannot be made from this recording.")
        }
        return end
    }

    /// Clips are for one conversation; a day later they only use disk space.
    private func removeOldClips(olderThan age: TimeInterval = 86_400) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: clipsFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < Date().addingTimeInterval(-age) { try? fm.removeItem(at: file) }
        }
    }

    // MARK: Resources

    static let resourcePrefix = "bettermeeting://meeting/"

    func transcriptResources() throws -> [JSON] {
        guard allowed() else { return [] }
        return try meetings().filter(\.hasTranscript).map { meeting in
            [
                "uri": .string(Self.resourceURI(of: meeting)),
                "name": .string(Self.id(of: meeting)),
                "title": .string(meeting.title),
                "description": .string("Transcript of the meeting on \(Self.iso(meeting.recordedAt))"),
                "mimeType": "text/markdown",
            ]
        }
    }

    func readResource(_ uri: String) throws -> JSON {
        guard allowed() else { throw MCPError(code: -32001, message: Self.accessOffMessage) }
        let suffix = "/transcript.md"
        guard uri.hasPrefix(Self.resourcePrefix), uri.hasSuffix(suffix),
              let id = String(uri.dropFirst(Self.resourcePrefix.count).dropLast(suffix.count)).removingPercentEncoding,
              let meeting = try? findMeeting(["id": .string(id)]),
              let text = try? String(contentsOf: meeting.folderURL.appendingPathComponent("transcript.md"), encoding: .utf8) else {
            throw MCPError(code: -32002, message: "Resource not found: \(uri)")
        }
        return ["uri": .string(uri), "mimeType": "text/markdown", "text": .string(Self.markdown(text, from: 0, to: .infinity, limit: textLimit))]
    }

    static func resourceURI(of meeting: MeetingHistoryItem) -> String {
        // ASCII only: `.alphanumerics` would leave non-Latin titles unencoded.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return resourcePrefix + (id(of: meeting).addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + "/transcript.md"
    }

    // MARK: Meetings

    /// Reads without `MeetingArtifacts.meeting(in:)`, which can restore transcript files while the app writes them.
    func meetings() throws -> [MeetingHistoryItem] {
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        } catch {
            throw ToolError("The meeting folder \(root.path) cannot be read.")
        }
        return folders.compactMap { MeetingArtifacts.savedMeeting(in: $0) }.sorted { $0.recordedAt > $1.recordedAt }
    }

    private func findMeeting(_ arguments: JSON) throws -> MeetingHistoryItem {
        guard let id = arguments["id"]?.string, !id.isEmpty else {
            throw ToolError("Give the meeting id from list_meetings or search_meetings.")
        }
        // An id is one folder name in the save folder, never a path out of it.
        guard !id.contains("/"), !id.hasPrefix("."),
              let meeting = MeetingArtifacts.savedMeeting(in: root.appendingPathComponent(id, isDirectory: true)) else {
            throw ToolError("No meeting has the id \(id). Get ids from list_meetings or search_meetings.")
        }
        return meeting
    }

    private func summary(_ meeting: MeetingHistoryItem) -> JSON {
        var fields: [String: JSON] = [
            "id": .string(Self.id(of: meeting)),
            "title": .string(meeting.title),
            "recorded_at": .string(Self.iso(meeting.recordedAt)),
            "duration_seconds": .int(Int(meeting.duration.rounded())),
            "transcribed": .bool(!meeting.needsTranscription),
            "has_audio": .bool(MeetingArtifacts.hasMedia(in: meeting.folderURL)),
        ]
        fields["calendar_event"] = MeetingCalendar.searchFields(in: meeting.folderURL).first.map { .string($0) }
        return .object(fields)
    }

    // MARK: Values

    static func id(of meeting: MeetingHistoryItem) -> String { meeting.folderURL.lastPathComponent }

    static func text(_ value: JSON) -> JSON {
        ["type": "text", "text": .string(String(decoding: value.encoded(), as: UTF8.self))]
    }

    /// Seconds as a number or a string, or a time such as "1:15" or "01:02:03".
    static func seconds(_ value: JSON?, name: String) throws -> TimeInterval? {
        guard let value, value != .null else { return nil }
        if let number = value.number, number >= 0, number.isFinite { return number }
        if let text = value.string?.trimmingCharacters(in: .whitespaces) {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { Double($0) }.filter { $0 >= 0 && $0.isFinite }
            if (1...3).contains(parts.count), numbers.count == parts.count {
                return numbers.reduce(0) { $0 * 60 + $1 }
            }
        }
        throw ToolError("\(name) must be seconds, such as \"75\", or a time, such as \"00:01:15\".")
    }

    static func timecode(atStartOf line: String) -> TimeInterval? {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let inside = String(line[line.index(after: line.startIndex)..<close])
        // "[uk]" after the timecode is a language tag.
        guard inside.contains(":") else { return nil }
        return try? seconds(.string(inside), name: "")
    }

    static func date(_ value: JSON?, name: String, endOfDay: Bool, now: Date = Date()) throws -> Date? {
        guard let value, value != .null else { return nil }
        if let text = value.string?.trimmingCharacters(in: .whitespaces) {
            let calendar = Calendar.current
            let word = text.lowercased()
            let days = ["today": 0, "yesterday": -1]
            if let offset = days[word], let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)) {
                return endOfDay ? calendar.date(byAdding: .day, value: 1, to: day)?.addingTimeInterval(-0.001) : day
            }
            if let unit = word.last, let hours = ["d": 24.0, "h": 1.0][String(unit)],
               let count = Double(word.dropLast()), count >= 0, count.isFinite {
                return now.addingTimeInterval(-count * hours * 3_600)
            }
            let full = ISO8601DateFormatter()
            if let date = full.date(from: text) { return date }
            full.formatOptions.insert(.withFractionalSeconds)
            if let date = full.date(from: text) { return date }
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX")
            day.dateFormat = "yyyy-MM-dd"
            if let start = day.date(from: text) {
                guard endOfDay else { return start }
                return Calendar.current.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-0.001)
            }
        }
        throw ToolError("\(name) must be a date, such as 2026-11-30, a date and time, such as 2026-11-30T09:00:00Z, "
            + "today, yesterday, or a time ago, such as 7d or 36h.")
    }

    private static func limit(_ value: JSON?, default fallback: Int, maximum: Int) throws -> Int {
        guard let value, value != .null else { return fallback }
        guard let number = value.number, number >= 1, number.rounded() == number else {
            throw ToolError("limit must be a whole number from 1 to \(maximum).")
        }
        return min(Int(number), maximum)
    }

    static func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    private static func rounded(_ value: TimeInterval) -> Double { (value * 100).rounded() / 100 }

    private static func fileStamp(_ value: TimeInterval) -> String {
        Timecode.string(value).replacingOccurrences(of: ":", with: ".")
    }
}
