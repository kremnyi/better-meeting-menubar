import Foundation
import os

/// Runs `VideoCompressor` one meeting at a time, after the meeting's transcript is saved and only while the Mac
/// is not recording or transcribing. It keeps its own list so the transcription queue, its job order and its
/// cancel and retry rules stay as they are.
///
/// A meeting is queued by a marker file in its folder. The marker stays until the job ends in any way except a
/// cancel, so a quit or a crash in the middle of a job restarts the job at the next launch.
@MainActor
final class VideoCompression {
    nonisolated static let pendingMarkerName = ".video-compression-pending"
    /// Beside a meeting whose file a job left as it was because a copy would not be smaller. A later transcript
    /// (Re-transcribe) then queues nothing, instead of repeating the same encode.
    static let settledMarkerName = ".video-compression-settled"
    private static let log = Logger(subsystem: "com.kremnyi.bettermeeting", category: "VideoCompression")

    var isEnabled: () -> Bool = { true }
    /// True while a recording or a transcription job needs the Mac; a running job is then cancelled and waits.
    var isBusy: () -> Bool = { false }
    var compress: (URL) async throws -> VideoCompressor.Outcome = { recording in
        try await VideoCompressor.compress(recording)
    }
    /// A meeting that is still transcribing, or that died while transcribing, keeps its file as recorded.
    var isTranscribed: (URL) -> Bool = { folder in
        MeetingArtifacts.attempts(in: folder) == 0
            && MeetingArtifacts.savedMeeting(in: folder).map { !$0.needsTranscription } == true
    }
    /// Called after a job replaced a recording, so the storage total in the menu follows.
    var didReplace: () -> Void = {}
    var pollInterval: Duration = .seconds(3)

    private(set) var queued: [URL] = []
    private(set) var current: URL?
    private var currentJob: Task<VideoCompressor.Outcome, Error>?
    private(set) var outcomes: [URL: VideoCompressor.Outcome] = [:]
    private(set) var failures: [URL: String] = [:]
    private var task: Task<Void, Never>?
    private var scans: [UUID: Task<Void, Never>] = [:]

    var isIdle: Bool { task == nil && scans.isEmpty }

    /// The recording file of a screen meeting; audio-only meetings have no video to shrink.
    static func recordingURL(in folder: URL) -> URL {
        folder.appendingPathComponent("recording.mp4")
    }

    private nonisolated static func marker(in folder: URL) -> URL {
        folder.appendingPathComponent(pendingMarkerName)
    }

    nonisolated static func isPending(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: marker(in: folder).path)
    }

    /// Queues a meeting whose transcript was just saved.
    func enqueue(_ folder: URL, delay: Duration = .zero) {
        let folder = folder.standardizedFileURL
        guard isEnabled(), FileManager.default.fileExists(atPath: Self.recordingURL(in: folder).path),
              !FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.settledMarkerName).path)
        else { return }
        if !Self.isPending(folder) {
            guard (try? Data().write(to: Self.marker(in: folder))) != nil else { return }
        }
        if !queued.contains(folder), current != folder { queued.append(folder) }
        start(after: delay)
    }

    /// Ends the job that works in a meeting folder, for a rename that would move the folder under it.
    /// The marker stays, so `requeueIfPending` can queue the folder under its new name.
    func cancelJob(in folder: URL) {
        if current == folder.standardizedFileURL { currentJob?.cancel() }
    }

    func requeueIfPending(_ folder: URL) {
        if Self.isPending(folder) { enqueue(folder) }
    }

    /// Queues the meetings whose marker a previous run left behind, and removes the temporary files of a job that died.
    func resume(in root: URL, delay: Duration = .seconds(20)) {
        let enabled = isEnabled()
        let id = UUID()
        scans[id] = Task { [weak self] in
            // Probing every meeting can block launch, especially on an external drive.
            let folders = await Task.detached(priority: .utility) {
                ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [])) ?? [])
                    .filter(Self.isPending)
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .map(\.standardizedFileURL)
            }.value
            guard let self else { return }
            scans[id] = nil
            // A job may have started or finished during the scan.
            for folder in folders where folder != current && Self.isPending(folder) {
                VideoCompressor.removeTemporaries(in: folder)
                if enabled { enqueue(folder, delay: delay) }
            }
        }
    }

    /// Ends when the list is empty. A waiting list keeps no timer beyond the poll.
    private func start(after delay: Duration) {
        guard task == nil else { return }
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            await self?.run()
            self?.task = nil
        }
    }

    private func run() async {
        while let folder = queued.first, !Task.isCancelled {
            guard isEnabled() else { queued.removeAll(); return }
            if isBusy() {
                try? await Task.sleep(for: pollInterval)
                continue
            }
            guard isTranscribed(folder) else {
                // The marker stays; the transcript that ends this meeting's job queues it again.
                queued.removeFirst()
                continue
            }
            guard FileManager.default.fileExists(atPath: Self.recordingURL(in: folder).path) else {
                queued.removeFirst()
                try? FileManager.default.removeItem(at: Self.marker(in: folder))
                continue
            }
            if await runJob(in: folder) { queued.removeAll { $0 == folder } }
        }
    }

    /// Returns false when the job was cancelled and has to run again.
    private func runJob(in folder: URL) async -> Bool {
        current = folder
        defer { current = nil }
        let compress = compress
        let recording = Self.recordingURL(in: folder)
        let job = Task.detached(priority: .utility) { try await compress(recording) }
        currentJob = job
        defer { currentJob = nil }
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pollInterval ?? .seconds(3))
                // A folder renamed from Finder takes its recording away from the path the job reads.
                if self?.isBusy() == true || self?.isEnabled() == false
                    || !FileManager.default.fileExists(atPath: recording.path) { job.cancel() }
            }
        }
        let result = await job.result
        watcher.cancel()
        switch result {
        case .success(let outcome):
            outcomes[folder] = outcome
            switch outcome {
            case .replaced: didReplace()
            case .skipped(.notSmaller), .skipped(.lowBitRate):
                try? Data().write(to: folder.appendingPathComponent(Self.settledMarkerName))
            case .skipped: break
            }
        case .failure(let error):
            if error is CancellationError || job.isCancelled { return false }
            failures[folder] = error.localizedDescription
            Self.log.error("Video of a meeting was kept as recorded: \(error.localizedDescription, privacy: .public)")
        }
        try? FileManager.default.removeItem(at: Self.marker(in: folder))
        return true
    }

    /// Waits for the list to empty; for tests.
    func waitUntilIdle() async {
        while let active = scans.values.first ?? task { await active.value }
    }
}
