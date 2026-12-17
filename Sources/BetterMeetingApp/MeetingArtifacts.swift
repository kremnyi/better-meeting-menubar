import Foundation

struct TimedWord: Equatable, Sendable {
    let word: String
    let start: TimeInterval
    let end: TimeInterval
}

struct TranscriptSegment: Codable, Equatable, Sendable {
    enum Source: String, Codable {
        case microphone = "Microphone"
        case system = "System audio"
    }

    let start: TimeInterval
    let end: TimeInterval
    var text: String
    let language: String?
    var speaker: Int? = nil
    /// The speaker is the user: the microphone alone carries this voice. Saved only when true.
    var you: Bool? = nil
    // The mixed audio cannot identify both simultaneous voices. Keep the known source instead.
    var source: Source? = nil
    /// Transient word-level timings used in memory for mid-segment speaker splitting; never written to disk.
    var words: [TimedWord]? = nil

    private enum CodingKeys: String, CodingKey {
        case start, end, text, language, speaker, you, source
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end && lhs.text == rhs.text
            && lhs.language == rhs.language && lhs.speaker == rhs.speaker
            && lhs.you == rhs.you && lhs.source == rhs.source
    }

    var speakerLabel: String? {
        if let source { return source.rawValue }
        guard let speaker, speaker >= 0 else { return nil }
        return you == true ? "You" : "Speaker \(speaker + 1)"
    }
}

struct MeetingManifest: Codable {
    let title: String
    let recordedAt: Date
    let duration: TimeInterval
    var transcriptionComplete: Bool? = nil
    var titleWasProvided: Bool? = nil
    var speechSettings: MeetingSpeechSettings? = nil
}

/// The speech settings that `metadata.json` keeps for a meeting.
/// A Whisper meeting keeps every setting. A Parakeet meeting keeps the engine, the Parakeet model, and the speaker-label choice:
/// Parakeet uses no Whisper setting, and a Whisper model in the file would look like the model that made the transcript.
struct MeetingSpeechSettings: Codable {
    let settings: SpeechSettings

    init(_ settings: SpeechSettings) { self.settings = settings }

    private struct Parakeet: Codable {
        var engine = TranscriptionEngine.parakeet
        var model: String
        var speakerLabels: Bool?
    }

    init(from decoder: Decoder) throws {
        // Whisper meetings hold every setting. So do Parakeet meetings that 0.4.9b9 or earlier saved.
        if let settings = try? SpeechSettings(from: decoder) {
            self.settings = settings
            return
        }
        let saved = try Parakeet(from: decoder)
        guard saved.engine == .parakeet else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Whisper settings are incomplete."))
        }
        let parakeetModel = ParakeetModel(rawValue: saved.model) ?? .v3
        settings = SpeechSettings(engine: .parakeet, parakeetModel: parakeetModel, speakerLabels: saved.speakerLabels)
    }

    func encode(to encoder: Encoder) throws {
        if settings.engine == .parakeet {
            try Parakeet(model: settings.selectedParakeetModel.rawValue, speakerLabels: settings.speakerLabels).encode(to: encoder)
        } else {
            try settings.encode(to: encoder)
        }
    }
}

/// A class, not a struct: it is never changed after a scan, and a reference copies far less code than nine fields.
final class MeetingHistoryItem: Identifiable, Equatable, Sendable {
    let title: String
    let recordedAt: Date
    let duration: TimeInterval
    let folderURL: URL
    let needsTranscription: Bool
    let titleWasProvided: Bool
    let totalBytes: Int64
    /// A blocked restore retains its backup and must not be treated as a new transcription.
    let recoveryFolder: URL?
    let hasTranscript: Bool

    init(
        title: String, recordedAt: Date, duration: TimeInterval, folderURL: URL, needsTranscription: Bool,
        titleWasProvided: Bool, totalBytes: Int64 = 0, recoveryFolder: URL? = nil, hasTranscript: Bool = false
    ) {
        self.title = title
        self.recordedAt = recordedAt
        self.duration = duration
        self.folderURL = folderURL
        self.needsTranscription = needsTranscription
        self.titleWasProvided = titleWasProvided
        self.totalBytes = totalBytes
        self.recoveryFolder = recoveryFolder
        self.hasTranscript = hasTranscript
    }

    static func == (lhs: MeetingHistoryItem, rhs: MeetingHistoryItem) -> Bool {
        if lhs === rhs { return true }
        return lhs.title == rhs.title && lhs.recordedAt == rhs.recordedAt && lhs.duration == rhs.duration
            && lhs.folderURL == rhs.folderURL && lhs.needsTranscription == rhs.needsTranscription
            && lhs.titleWasProvided == rhs.titleWasProvided && lhs.totalBytes == rhs.totalBytes
            && lhs.recoveryFolder == rhs.recoveryFolder && lhs.hasTranscript == rhs.hasTranscript
    }

    var recoveryError: String? {
        recoveryFolder.flatMap { MeetingActionError.transcriptRecovery($0).errorDescription }
    }

    var id: URL { folderURL }
}

enum MeetingArtifacts {
    private static let transcriptLock = NSRecursiveLock()
    private static let transcriptFiles = ["transcript.md", "transcript.json", "metadata.json"]
    static let mediaFilenames = ["recording.mp4", "recording.mov", "audio.m4a"]

    static func recordingLink(_ filename: String) -> String { "- Recording: [\(filename)](\(filename))" }

    static func createDirectory(in root: URL, title: String, recordedAt: Date) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let timestamp = folderDateFormatter.string(from: recordedAt)
        let baseName = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? timestamp : "\(timestamp) — \(sanitizedTitle(title))"
        let candidate = availableDirectory(in: root, named: baseName)

        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: false)
        try writeMetadata(title: title, recordedAt: recordedAt, duration: 0, to: candidate)
        return candidate
    }

    static func renameDirectory(_ folder: URL, title: String, recordedAt: Date) throws -> URL {
        let baseName = "\(folderDateFormatter.string(from: recordedAt)) — \(sanitizedTitle(title))"
        let destination = availableDirectory(in: folder.deletingLastPathComponent(), named: baseName, current: folder)
        if destination.standardizedFileURL.path != folder.standardizedFileURL.path {
            try FileManager.default.moveItem(at: folder, to: destination)
        }
        return destination
    }

    static func renameMeeting(_ meeting: MeetingHistoryItem, to title: String) throws -> URL {
        transcriptLock.lock()
        defer { transcriptLock.unlock() }
        try recoverTranscript(in: meeting.folderURL)
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MeetingActionError.emptyTitle
        }
        let title = normalizedTitle(title)
        let markdownURL = meeting.folderURL.appendingPathComponent("transcript.md")
        let metadataURL = meeting.folderURL.appendingPathComponent("metadata.json")
        let fm = FileManager.default
        let originalMarkdown = fm.fileExists(atPath: markdownURL.path) ? try Data(contentsOf: markdownURL) : nil
        if !fm.fileExists(atPath: metadataURL.path) {
            try writeMetadata(title: meeting.title, recordedAt: meeting.recordedAt, duration: meeting.duration,
                              titleWasProvided: meeting.titleWasProvided, to: meeting.folderURL)
        }
        let originalMetadata = try Data(contentsOf: metadataURL)
        guard var metadata = try JSONSerialization.jsonObject(with: originalMetadata) as? [String: Any] else {
            throw MeetingActionError.invalidMeeting
        }
        var updatedMarkdown: String?
        if let originalMarkdown {
            guard let markdown = String(data: originalMarkdown, encoding: .utf8) else { throw MeetingActionError.invalidMeeting }
            updatedMarkdown = markdown.hasPrefix("# ")
                ? "# \(title)" + markdown.drop(while: { !$0.isNewline })
                : "# \(title)\n\n" + markdown
        }
        metadata["title"] = title
        metadata["titleWasProvided"] = true
        let updatedMetadata = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        do {
            try updatedMarkdown?.write(to: markdownURL, atomically: true, encoding: .utf8)
            try updatedMetadata.write(to: metadataURL, options: .atomic)
            return try renameDirectory(meeting.folderURL, title: title, recordedAt: meeting.recordedAt)
        } catch {
            try originalMarkdown?.write(to: markdownURL, options: .atomic)
            try originalMetadata.write(to: metadataURL, options: .atomic)
            throw error
        }
    }

    private static func availableDirectory(in root: URL, named baseName: String, current: URL? = nil) -> URL {
        // Keep whole characters and leave room for a collision suffix within 255 UTF-8 bytes.
        var remaining = 255 - 1 - String(Int.max).utf8.count
        let baseName = String(baseName.prefix {
            remaining -= $0.utf8.count
            return remaining >= 0
        })
        var candidate = root.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2

        // The default volume ignores case, so a case-only rename finds its own folder.
        let currentPath = current?.standardizedFileURL.path
        while FileManager.default.fileExists(atPath: candidate.path),
              currentPath?.caseInsensitiveCompare(candidate.standardizedFileURL.path) != .orderedSame {
            candidate = root.appendingPathComponent("\(baseName) \(suffix)", isDirectory: true)
            suffix += 1
        }

        return candidate
    }

    static func write(
        title: String,
        recordedAt: Date,
        duration: TimeInterval,
        segments: [TranscriptSegment],
        titleWasProvided: Bool? = nil,
        speechSettings: SpeechSettings? = nil,
        recordingFilename: String? = nil,
        to folder: URL
    ) throws {
        let resolvedTitle = resolvedTitle(title, recordedAt: recordedAt)
        let recording = recordingFilename ?? recordingURL(in: folder).lastPathComponent
        try transcriptMarkdown(title: resolvedTitle, recordedAt: recordedAt, duration: duration, segments: segments,
                               recordingFilename: recording)
            .write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(segments).write(to: folder.appendingPathComponent("transcript.json"), options: .atomic)

        try writeMetadata(title: title, recordedAt: recordedAt, duration: duration, transcriptionComplete: true,
                          titleWasProvided: titleWasProvided, speechSettings: speechSettings, to: folder)
    }

    static func writeMetadata(
        title: String,
        recordedAt: Date,
        duration: TimeInterval,
        transcriptionComplete: Bool = false,
        titleWasProvided: Bool? = nil,
        speechSettings: SpeechSettings? = nil,
        to folder: URL
    ) throws {
        let manifest = MeetingManifest(
            title: resolvedTitle(title, recordedAt: recordedAt),
            recordedAt: recordedAt,
            duration: duration,
            transcriptionComplete: transcriptionComplete,
            titleWasProvided: titleWasProvided ?? !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            speechSettings: speechSettings.map { MeetingSpeechSettings($0) }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: folder.appendingPathComponent("metadata.json"), options: .atomic)
    }

    static func replaceTranscript(
        for meeting: MeetingHistoryItem, duration: TimeInterval, segments: [TranscriptSegment],
        speechSettings: SpeechSettings? = nil
    ) throws {
        transcriptLock.lock()
        defer { transcriptLock.unlock() }
        try recoverTranscript(in: meeting.folderURL)
        let fm = FileManager.default
        let folder = meeting.folderURL
        let originals = try transcriptFiles.map { try Data(contentsOf: folder.appendingPathComponent($0)) }
        let staging = folder.appendingPathComponent(".transcript-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        var keepBackup = false
        defer { if !keepBackup { try? fm.removeItem(at: staging) } }
        try write(title: meeting.title, recordedAt: meeting.recordedAt, duration: duration,
                  segments: segments, titleWasProvided: meeting.titleWasProvided, speechSettings: speechSettings,
                  recordingFilename: recordingURL(in: folder).lastPathComponent, to: staging)
        // Keep durable backups until all replacements succeed, including across an interrupted write.
        for (name, original) in zip(transcriptFiles, originals) {
            try original.write(to: staging.appendingPathComponent("previous-" + name), options: .atomic)
        }
        var replaced = 0
        do {
            for name in transcriptFiles {
                let data = try Data(contentsOf: staging.appendingPathComponent(name))
                try data.write(to: folder.appendingPathComponent(name), options: .atomic)
                replaced += 1
            }
            // A crash after this marker must keep the new, complete set of files.
            try Data().write(to: staging.appendingPathComponent("committed"), options: .atomic)
        } catch {
            do {
                for (name, original) in zip(transcriptFiles, originals).prefix(replaced) {
                    try original.write(to: folder.appendingPathComponent(name), options: .atomic)
                }
            } catch {
                keepBackup = true
                throw MeetingActionError.transcriptRecovery(staging)
            }
            throw error
        }
    }

    /// Serialize with live replacements so a history scan cannot undo one.
    static func recoverTranscript(in folder: URL) throws {
        transcriptLock.lock()
        defer { transcriptLock.unlock() }
        let fm = FileManager.default
        let stages = try fm.stagingFolders(in: folder, prefix: ".transcript-")
        // Destinations change only after every backup is written, so a stage missing any backup holds nothing to restore.
        let pending = stages.filter { staging in
            !fm.fileExists(atPath: staging.appendingPathComponent("committed").path)
                && transcriptFiles.allSatisfy { fm.fileExists(atPath: staging.appendingPathComponent("previous-" + $0).path) }
        }
        // Multiple abandoned attempts from older builds need manual recovery; retain every backup.
        guard pending.count <= 1 else { throw MeetingActionError.transcriptRecovery(pending[0]) }
        for staging in stages {
            do {
                if staging == pending.first {
                    let originals = try transcriptFiles.map { try Data(contentsOf: staging.appendingPathComponent("previous-" + $0)) }
                    for (name, data) in zip(transcriptFiles, originals) {
                        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
                    }
                }
                // Treat cleanup failure as pending recovery, so a later edit cannot be rolled back.
                try fm.removeItem(at: staging)
            } catch {
                throw MeetingActionError.transcriptRecovery(staging)
            }
        }
    }

    private static func manifest(in folder: URL) -> MeetingManifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MeetingManifest.self, from: Data(contentsOf: folder.appendingPathComponent("metadata.json")))
    }

    /// The speech settings saved with the meeting, for a new run of it.
    /// A Parakeet meeting holds no Whisper setting, so those come from `preferences`.
    static func speechSettings(in folder: URL, preferences: SpeechSettings) -> SpeechSettings? {
        guard var settings = manifest(in: folder)?.speechSettings?.settings else { return nil }
        // Meetings saved before Parakeet became the default recorded no engine; Whisper transcribed them.
        settings.engine = settings.engine ?? .whisper
        guard settings.engine == .parakeet else { return settings }
        var merged = preferences
        merged.engine = .parakeet
        merged.parakeetModel = settings.parakeetModel
        merged.speakerLabels = settings.speakerLabels
        return merged
    }

    /// Beside a meeting while a job transcribes it. Its number counts starts that have not ended, so a process
    /// that dies mid-job leaves the proof and the next start adds one. A job the process survives takes its own start back.
    static let attemptMarkerName = ".transcription-attempts"
    /// Deaths during one meeting's transcription after which batches skip it.
    static let deathLimit = 2

    static func attempts(in folder: URL) -> Int {
        let url = folder.appendingPathComponent(attemptMarkerName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        // A marker cut short by the crash itself still proves a start.
        return max(1, Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1)
    }

    /// Writes the marker before the job runs and returns the starts that never ended, that is, the deaths so far.
    static func beginAttempt(in folder: URL) -> Int {
        let before = attempts(in: folder)
        try? String(before + 1).write(to: folder.appendingPathComponent(attemptMarkerName), atomically: true, encoding: .utf8)
        return before
    }

    /// Ends a job the process survived. Only a saved transcript clears the deaths, so a failed or cancelled
    /// manual run of a held meeting leaves it held.
    static func endAttempt(in folder: URL, deaths: Int, succeeded: Bool) {
        let url = folder.appendingPathComponent(attemptMarkerName)
        if succeeded || deaths == 0 {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? String(deaths).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Marker counts for a scan, by standardized folder; folders without a marker are left out.
    static func attemptCounts(of meetings: [MeetingHistoryItem]) -> [URL: Int] {
        meetings.reduce(into: [:]) { counts, meeting in
            // Most meetings have no marker. A direct POSIX access() avoids URL/FileManager overhead per folder.
            guard access(meeting.folderURL.path + "/" + attemptMarkerName, F_OK) == 0 else { return }
            let count = attempts(in: meeting.folderURL)
            if count > 0 { counts[meeting.folderURL.standardizedFileURL] = count }
        }
    }

    static func hasMedia(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: recordingURL(in: folder).path)
    }

    static func recordingURL(in folder: URL) -> URL {
        mediaFilenames.lazy.map(folder.appendingPathComponent)
            .first { FileManager.default.fileExists(atPath: $0.path) } ?? folder.appendingPathComponent("recording.mp4")
    }

    static func removeFolderWithoutMedia(_ folder: URL) -> Bool {
        guard !hasMedia(in: folder) else { return false }
        return (try? FileManager.default.removeItem(at: folder)) != nil
    }

    /// Jobs must stop on a failed restore. Keep the read under the same lock as recovery.
    static func existingTranscript(in folder: URL) throws -> MeetingHistoryItem? {
        try transcriptLock.withLock {
            try recoverTranscript(in: folder)
            guard let item = savedMeeting(in: folder), !item.needsTranscription else { return nil }
            return item
        }
    }

    static func meeting(in folder: URL, measuringSize: Bool = true) -> MeetingHistoryItem? {
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
        let found: MeetingHistoryItem? = transcriptLock.withLock {
            var recoveryFolder: URL?
            do { try recoverTranscript(in: folder) }
            catch MeetingActionError.transcriptRecovery(let backup) { recoveryFolder = backup }
            catch { recoveryFolder = folder }
            return savedMeeting(in: folder, recoveryFolder: recoveryFolder, measuringSize: false)
        }
        // Measure folder size outside the global lock so parallel library scans run across all cores.
        guard let found, measuringSize else { return found }
        return MeetingHistoryItem(
            title: found.title, recordedAt: found.recordedAt, duration: found.duration,
            folderURL: found.folderURL, needsTranscription: found.needsTranscription,
            titleWasProvided: found.titleWasProvided, totalBytes: LocalTranscriber.sizeOnDisk(of: folder),
            recoveryFolder: found.recoveryFolder, hasTranscript: found.hasTranscript
        )
    }

    /// Reads a meeting folder and changes nothing in it. The MCP server runs in its own process, so it must not
    /// restore a transcript that the app may be replacing at that moment.
    static func savedMeeting(in folder: URL, recoveryFolder: URL? = nil, measuringSize: Bool = false) -> MeetingHistoryItem? {
        let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey])
        guard values?.isDirectory == true else { return nil }
        let manifest = Self.manifest(in: folder)
        let hasMarkdown = FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.md").path)
        let complete = recoveryFolder == nil && manifest != nil && manifest?.transcriptionComplete != false && hasMarkdown
            && FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.json").path)
        guard complete || hasMedia(in: folder) || recoveryFolder != nil else { return nil }

        let nameParts = manifest == nil ? folder.lastPathComponent.components(separatedBy: " — ") : []

        return MeetingHistoryItem(
            title: manifest?.title ?? (nameParts.count > 1 ? nameParts.dropFirst().joined(separator: " — ") : folder.lastPathComponent),
            recordedAt: manifest?.recordedAt ?? nameParts.first.flatMap(folderDateFormatter.date(from:)) ?? values?.creationDate ?? .distantPast,
            duration: manifest?.duration ?? 0,
            folderURL: folder,
            needsTranscription: !complete,
            titleWasProvided: manifest?.titleWasProvided ?? true,
            totalBytes: measuringSize ? LocalTranscriber.sizeOnDisk(of: folder) : 0,
            recoveryFolder: recoveryFolder,
            hasTranscript: hasMarkdown
        )
    }

    static func transcriptMarkdown(
        title: String,
        recordedAt: Date,
        duration: TimeInterval,
        segments: [TranscriptSegment],
        recordingFilename: String = "recording.mp4"
    ) -> String {
        let date = DateFormatter.localizedString(from: recordedAt, dateStyle: .long, timeStyle: .short)
        var markdown = """
        # \(title)

        - Recorded: \(date)
        - Duration: \(Timecode.string(duration))
        \(recordingLink(recordingFilename))

        ## Transcript
        """ + "\n\n"
        if segments.isEmpty { return markdown + "No speech was detected.\n" }
        for segment in segments {
            let language = segment.language.map { " [\($0)]" } ?? ""
            let speaker = segment.speakerLabel.map { " \($0):" } ?? ""
            markdown += "[\(Timecode.string(segment.start))]\(language)\(speaker) \(segment.text)\n"
        }
        return markdown
    }

    /// Only filesystem names are shortened; saved titles are not length-limited.
    static func sanitizedTitle(_ title: String) -> String {
        String(normalizedTitle(title).prefix(80))
    }

    private static func normalizedTitle(_ title: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\n\r\t")
        let parts = title.components(separatedBy: invalid)
        let collapsed = parts
            .joined(separator: " ")
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        return collapsed.isEmpty ? "Meeting" : collapsed
    }

    static func resolvedTitle(_ title: String, recordedAt: Date) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? folderDateFormatter.string(from: recordedAt) : normalizedTitle(title)
    }

    private static let folderDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }()
}

enum MeetingActionError: LocalizedError {
    case emptyTitle
    case invalidMeeting
    case clipboardUnavailable
    case transcriptRecovery(URL)

    var errorDescription: String? {
        switch self {
        case .emptyTitle: "Enter a meeting name."
        case .invalidMeeting: "The meeting's transcript or metadata could not be read."
        case .clipboardUnavailable: "The transcript could not be copied to the clipboard."
        case .transcriptRecovery(let folder): "The transcript could not be restored. Previous files are saved in \(folder.path)."
        }
    }
}

enum Timecode {
    private static let digits = (0..<60).map { $0 < 10 ? "0\($0)" : String($0) }

    private static func wholeSeconds(_ interval: TimeInterval) -> Int {
        max(0, Int(exactly: interval.rounded(.down)) ?? 0)
    }

    static func compact(_ interval: TimeInterval) -> String {
        let seconds = wholeSeconds(interval)
        return Duration.seconds(seconds).formatted(.time(pattern: seconds < 3_600 ? .minuteSecond : .hourMinuteSecond))
    }

    static func readable(_ interval: TimeInterval, locale: Locale = .autoupdatingCurrent) -> String {
        let seconds = wholeSeconds(interval)
        let duration = Duration.seconds(seconds)
        return seconds < 60
            ? duration.formatted(.units(allowed: [.seconds], width: .abbreviated).locale(locale))
            : duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, fractionalPart: .hide(rounded: .down)).locale(locale))
    }

    /// HH:MM:SS with ASCII digits; hours past 99 grow without grouping. Built by hand: Duration.formatted costs about 30 µs a call.
    static func string(_ interval: TimeInterval) -> String {
        let seconds = wholeSeconds(interval)
        let hours = seconds / 3_600
        let prefix = hours < digits.count ? digits[hours] : String(hours)
        return "\(prefix):\(digits[seconds / 60 % 60]):\(digits[seconds % 60])"
    }
}
