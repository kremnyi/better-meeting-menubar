import AppKit
import AVFoundation
import Combine
import os
import WhisperKit

struct ProcessingRun {
    let folder: URL
    let recordedAt: Date
    let title: String
    let titleWasProvided: Bool
    let replacing: MeetingHistoryItem?
    let languages: [String]
    let hints: String
    let settings: SpeechSettings
    var stopTask: Task<Void, Error>?
    var folderTitle: String?
    /// How long the capture ran; it sets how long the queue waits for ScreenCaptureKit to finish the file.
    var captureLength: TimeInterval = 0
}

private enum QueuedJob: ScheduledJob {
    case recording(ProcessingRun), batchItem(MeetingHistoryItem, process: (MeetingHistoryItem) async -> Bool)
    case export(MeetingHistoryItem)
    var folder: URL {
        switch self {
        case .recording(let run): run.folder
        case .batchItem(let item, _), .export(let item): item.folderURL
        }
    }
    var isBatchItem: Bool { if case .batchItem = self { true } else { false } }
}

struct TranscriptionOptions {
    let languages: [String]
    let hints: String
    let settings: SpeechSettings
}

extension LocalTranscriptionProgress {
    var modelStep: (phase: ProcessingPhase, fraction: Double?)? {
        switch self {
        case .preparingModel: (.preparingModel, nil)
        case .downloadingModel(let fraction): (.downloadingModel, fraction)
        case .loadingModel: (.loadingModel, nil)
        case .transcribing, .engineTranscribing: nil
        }
    }
}

@MainActor
final class ProcessingQueue: ObservableObject {
    @Published var phase: ProcessingPhase?
    @Published var fraction: Double?
    @Published private(set) var statusText = ""
    @Published private(set) var title = ""
    @Published private(set) var folder: URL?
    @Published private var schedule = JobSchedule<QueuedJob>()
    private(set) var task: Task<Void, Never>?
    private var jobTask: Task<Bool, Never>?
    private var failedOptions: (folder: URL, options: TranscriptionOptions)?
    /// The meeting whose attempt marker this process wrote, and the deaths the marker held before. Both are nil between jobs.
    private(set) var markedFolder: URL?
    private var markedDeaths = 0
    var trash = FileManager.moveToTrash
    var readableTimeout = AudioExtractor.readableTimeout(recorded:)
    unowned let model: AppModel

    init(model: AppModel) { self.model = model }

    var queuedFolders: [URL] { schedule.pending.map(\.folder) }
    var cancelling: Bool { schedule.cancelRequested }
    var batchTotal: Int { schedule.batchTotal }
    var batchIndex: Int { schedule.batchIndex }
    var isProcessing: Bool { phase != nil }
    var canCancel: Bool { isProcessing && phase != .finalizingRecording && phase != .writingFiles && !cancelling }
    var isExportingBundle: Bool { phase == .extractingScreens || phase == .exportingBundle }

    func retryOptions(for folder: URL) -> TranscriptionOptions? {
        guard let failedOptions, failedOptions.folder.standardizedFileURL == folder.standardizedFileURL else { return nil }
        return failedOptions.options
    }

    func startBatch(_ recordings: [MeetingHistoryItem], process: @escaping (MeetingHistoryItem) async -> Bool) {
        model.cancelModelUnload()
        model.prepareSavedTranscription(recordings[0])
        schedule.startBatch(recordings.map { .batchItem($0, process: process) })
        startIfIdle()
    }

    func enqueue(_ run: ProcessingRun) {
        model.cancelModelUnload()
        schedule.enqueue(.recording(run))
        startIfIdle()
    }

    func export(_ meeting: MeetingHistoryItem) {
        folder = meeting.folderURL
        model.elapsed = meeting.duration
        setPhase(.extractingScreens, fraction: 0)
        schedule.enqueue(.export(meeting))
        startIfIdle()
    }

    func show(_ item: MeetingHistoryItem) {
        folder = item.folderURL
        title = item.title
        setPhase(.preparingAudio, fraction: 0)
    }

    func showFinalizing(_ folder: URL) {
        guard !isProcessing else { return }
        self.folder = folder
        setPhase(.finalizingRecording)
    }

    func cancel() {
        guard canCancel else { return }
        schedule.requestCancel()
        statusText = isExportingBundle ? "Cancelling export…" : "Cancelling transcription…"
        jobTask?.cancel()
    }

    private func startIfIdle() {
        guard task == nil, let first = schedule.takeNext() else { return }
        task = Task { [model] in await model.processing.runQueue(from: first) }
    }

    private func runQueue(from first: QueuedJob) async {
        var job = first
        while true {
            let work = Task { await self.run(job) }
            jobTask = work
            if schedule.cancelRequested { work.cancel() }
            let processed = await work.value
            jobTask = nil
            let wasCancelling = cancelling
            jobEnded(schedule.finish(processed: processed))
            if wasCancelling, let phase { statusText = phase.statusText }
            guard let next = schedule.takeNext() else { break }
            job = next
        }
        phase = nil
        fraction = nil
        title = ""
        folder = nil
        statusText = ""
        model.processingDidFinish()
        task = nil
        model.scheduleModelUnload()
        if !model.isCapturing { model.completeTermination(true) }
    }

    private func run(_ job: QueuedJob) async -> Bool {
        switch job {
        case .batchItem(let item, let process):
            if batchIndex > 1, !Task.isCancelled { model.prepareSavedTranscription(item) }
            return Task.isCancelled ? false : await process(item)
        case .recording(let run):
            folder = run.folder
            title = run.title
            if run.stopTask != nil { setPhase(.finalizingRecording) }
            do { try await run.stopTask?.value } catch { return false }
            return await finishRecording(run)
        case .export(let meeting):
            return await runExport(meeting)
        }
    }

    private func jobEnded(_ ending: JobSchedule<QueuedJob>.Ending) {
        if let batch = ending.batch {
            if model.errorMessage == nil {
                let message = batch.cancelled
                    ? "Transcription cancelled. \(batch.completed) of \(batch.total) finished; remaining recordings are kept."
                    : "Transcribed \(batch.completed) of \(batch.total) recordings."
                model.completionMessage = message
                model.accessibilityAnnouncement(message)
            }
            model.refreshHistory()
        }
        if ending.keepsAppOpen { model.completeTermination(false) }
    }

    @discardableResult
    private func runExport(_ meeting: MeetingHistoryItem, afterTranscription: Bool = false) async -> Bool {
        defer { if !afterTranscription { model.showJobResult(in: meeting.folderURL) } }
        do {
            let destination = try await createBundle(for: meeting)
            model.completionMessage = "Export bundle saved in the meeting folder."
            if !afterTranscription { NSWorkspace.shared.open(destination) }
            return true
        } catch {
            let cancelled = afterTranscription
                ? "Export cancelled; any previous bundle is kept."
                : "Export cancelled. Existing meeting files and bundle are kept."
            let reason = Task.isCancelled ? cancelled : "Export failed: \(error.localizedDescription)"
            model.completionMessage = afterTranscription ? "Transcript saved. " + reason : reason
            return false
        }
    }

    private func createBundle(for meeting: MeetingHistoryItem) async throws -> URL {
        setPhase(.extractingScreens, fraction: 0)
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let self, self.isExportingBundle, !self.cancelling,
                      fraction >= (self.fraction ?? 0) else { return }
                self.setPhase(fraction < 1 ? .extractingScreens : .exportingBundle, fraction: fraction)
            }
        }
        let work = Task.detached(priority: .utility) {
            try await MeetingBundle.build(for: meeting, progress: report)
        }
        return try await work.cancellableValue()
    }

    private static func audioDuration(_ audioURL: URL) throws -> Double {
        let audio = try AVAudioFile(forReading: audioURL)
        return Double(audio.length) / audio.fileFormat.sampleRate
    }

    /// Ends the marker of the running job in any way the process survives, and on a normal quit. The next scan
    /// then sees a leftover marker only when the process died.
    func endAttempt(succeeded: Bool) {
        guard let folder = markedFolder else { return }
        markedFolder = nil
        MeetingArtifacts.endAttempt(in: folder, deaths: markedDeaths, succeeded: succeeded)
    }

    func finishRecording(_ run: ProcessingRun, inBatch: Bool = false) async -> Bool {
        var folder = run.folder
        var replacing = run.replacing
        var export: Task<Void, Error>?
        do {
            try Task.checkCancellation()
            markedDeaths = MeetingArtifacts.beginAttempt(in: folder)
            markedFolder = folder.standardizedFileURL
            // Runs before the catch below, so its history refresh finds the marker gone.
            defer { endAttempt(succeeded: false) }
            replacing = try MeetingArtifacts.existingTranscript(in: folder) ?? replacing
            await MeetingNotifications.requestPermission()
            var title = run.title
            let recordedAt = run.recordedAt
            let audioURL = folder.appendingPathComponent("audio.m4a")
            let (meetingAudio, duration, audioReady) = try await prepareAudio(for: run, to: audioURL, export: &export)
            defer { meetingAudio.discard() }
            if !model.isCapturing { model.elapsed = duration }
            if replacing == nil {
                try MeetingArtifacts.writeMetadata(
                    title: title, recordedAt: recordedAt, duration: duration,
                    titleWasProvided: run.titleWasProvided, speechSettings: run.settings, to: folder
                )
            }

            try await waitForModel(run.settings)
            // Overlap SpeakerKit diarization with Parakeet when both models are already cached on disk
            // and no speaker cache exists yet: total memory stays ~600 MB and wall-clock time drops up to ~2x.
            let speakerProgress = OSAllocatedUnfairLock<Double?>(initialState: nil)
            let canOverlapSpeakers = run.settings.speakerLabels == true
                && run.settings.selectedEngine == .parakeet
                && (audioReady != nil || !SpeakerLabels.hasValidCache(for: audioURL))
                && model.transcriber.canOverlapSpeakerDetection(for: run.settings.selectedParakeetModel)
            let prefetchedSpeakers: Task<[SpeakerLabels.Turn], Error>? = canOverlapSpeakers ? Task { [transcriber = model.transcriber] in
                try await transcriber.detectSpeakers(audio: meetingAudio) { [weak self] fraction in
                    guard let fraction = fraction.unitClamped else { return }
                    speakerProgress.withLock { $0 = fraction }
                    Task { @MainActor [weak self] in
                        guard let self, self.phase == .labelingSpeakers, !self.cancelling else { return }
                        self.setFraction(fraction)
                        let statusText = "Identifying speakers on this Mac…"
                        if self.statusText != statusText { self.statusText = statusText }
                    }
                }
            } : nil
            defer { prefetchedSpeakers?.cancel() }

            var segments = try await model.transcriber.transcribe(
                audioURL: audioURL, audio: meetingAudio,
                languages: run.languages, hints: run.hints, settings: run.settings, audioReady: audioReady
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.updateTranscriptionProgress(progress)
                }
            }

            var speakerWarning: String?
            do {
                segments = try await SpeakerLabels.run(
                    audioURL: audioURL, segments: segments, enabled: run.settings.speakerLabels == true,
                    audioReady: audioReady
                ) {
                    self.setPhase(.labelingSpeakers, fraction: speakerProgress.withLock { $0 })
                    if let prefetchedSpeakers {
                        return try await prefetchedSpeakers.cancellableValue()
                    }
                    return try await self.model.transcriber.detectSpeakers(audio: meetingAudio) { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            guard let self, self.phase == .labelingSpeakers,
                                  !self.cancelling, let fraction = fraction.unitClamped else { return }
                            self.setFraction(fraction)
                            let statusText = "Identifying speakers on this Mac…"
                            if self.statusText != statusText { self.statusText = statusText }
                        }
                    }
                }
            } catch {
                try Task.checkCancellation()
                speakerWarning = "Transcript saved without speaker labels: \(error.localizedDescription)"
            }
            if speakerWarning == nil, run.settings.speakerLabels == true {
                do {
                    segments = try await OwnVoice.label(segments, folder: folder) { try await meetingAudio.load() }
                } catch {
                    // The You label is extra; a microphone file that cannot be read leaves the numbered speakers.
                    try Task.checkCancellation()
                }
            }
            meetingAudio.discard()
            // The folder can be renamed below, so the export must be done first.
            try await audioReady?()

            try Task.checkCancellation()
            setPhase(.writingFiles)
            if !run.titleWasProvided && replacing == nil {
                let generatedTitle = await MeetingTitle.suggestInBackground(
                    from: segments.map(\.text).joined(separator: "\n"))
                try Task.checkCancellation()
                if let generatedTitle {
                    folder = try MeetingArtifacts.renameDirectory(folder, title: generatedTitle, recordedAt: recordedAt)
                    markedFolder = folder.standardizedFileURL
                    title = generatedTitle
                    self.title = generatedTitle
                }
            } else if replacing == nil, let folderTitle = run.folderTitle, title != folderTitle {
                folder = try MeetingArtifacts.renameDirectory(folder, title: title, recordedAt: recordedAt)
                markedFolder = folder.standardizedFileURL
            }
            if let replacing {
                try MeetingArtifacts.replaceTranscript(for: replacing, duration: duration, segments: segments, speechSettings: run.settings)
            } else {
                // Without metadata.json or transcript.json a meeting needs transcription, but its transcript.md can hold edits.
                let markdown = folder.appendingPathComponent("transcript.md")
                if FileManager.default.fileExists(atPath: markdown.path) {
                    do { try trash(markdown) } catch {
                        // A drive without a Trash keeps the old file next to the new one.
                        let previous = folder.appendingPathComponent("transcript-previous.md")
                        try? FileManager.default.removeItem(at: previous)
                        try FileManager.default.moveItem(at: markdown, to: previous)
                    }
                }
                try MeetingArtifacts.write(
                    title: title,
                    recordedAt: recordedAt,
                    duration: duration,
                    segments: segments,
                    titleWasProvided: run.titleWasProvided,
                    speechSettings: run.settings,
                    to: folder
                )
            }

            endAttempt(succeeded: true)
            model.transcriptSaved(in: folder)
            if !inBatch { model.completionMessage = "Transcript saved." }
            if model.exportAfterRecording, let meeting = MeetingArtifacts.meeting(in: folder, measuringSize: false) {
                await runExport(meeting, afterTranscription: true)
            }
            if let speakerWarning {
                model.completionMessage = [speakerWarning, model.completionMessage].compactMap { $0 }.joined(separator: "\n")
            }
            if !inBatch { model.accessibilityAnnouncement("Transcript ready for \(title).") }
            await MeetingNotifications.post(
                title: MeetingArtifacts.resolvedTitle(replacing?.title ?? title, recordedAt: replacing?.recordedAt ?? recordedAt),
                folder: folder, failed: false
            )
            return true
        } catch {
            // A cancelled export removes its partial file; wait for that before the next job can start.
            if let export {
                export.cancel()
                _ = await export.result
            }
            if Task.isCancelled {
                model.transcriptionCancelled(in: folder)
                model.completionMessage = replacing == nil
                    ? "Transcription cancelled. Recording kept; transcribe it from the menu to resume."
                    : "Re-transcription cancelled. Your existing transcript is unchanged."
                return false
            }
            failedOptions = (folder, TranscriptionOptions(languages: run.languages, hints: run.hints, settings: run.settings))
            await reportFailure(error, title: run.title, folder: folder)
            return false
        }
    }

    /// Marks the meeting for Retry and tells the user, who can have the menu closed or a new recording on screen.
    func reportFailure(_ error: Error, title: String, folder: URL) async {
        model.transcriptionFailed(in: folder, error: error)
        // A meeting with no typed name has no title until its transcript exists.
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "this recording" : title
        model.accessibilityAnnouncement("Transcription failed for \(name). Open Better Meeting to retry.")
        await MeetingNotifications.post(title: title, folder: folder, failed: true)
    }

    /// Starts the m4a export when it is missing; the returned audio can be transcribed before the export ends.
    private func prepareAudio(
        for run: ProcessingRun, to audioURL: URL, export: inout Task<Void, Error>?
    ) async throws -> (audio: MeetingAudio, duration: Double, ready: (@Sendable () async throws -> Void)?) {
        if let duration = try? Self.audioDuration(audioURL), duration > 0 {
            setPhase(.preparingAudio, fraction: 0)
            return (MeetingAudio(url: audioURL), duration, nil)
        }
        let recordingURL = MeetingArtifacts.recordingURL(in: run.folder)
        // Only a capture that just ended (folderTitle set) can still be finishing its MP4.
        if run.folderTitle != nil {
            setPhase(.finalizingRecording)
            try await AudioExtractor.waitUntilReadable(
                recordingURL, timeout: readableTimeout(run.captureLength))
        }
        setPhase(.preparingAudio, fraction: 0)
        let exporting = Task {
            try await AudioExtractor.extract(from: recordingURL, to: audioURL) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard self?.phase == .preparingAudio else { return }
                    self?.setFraction(fraction)
                }
            }
        }
        export = exporting
        let decoded = MeetingAudio(url: recordingURL)
        do {
            let duration = Double(try await decoded.load().count) / Double(WhisperKit.sampleRate)
            // Awaited while the m4a is still exporting; caches are keyed on the finished file.
            return (decoded, duration, { [weak self] in
                await MainActor.run { [weak self] in
                    if let self, !self.cancelling { self.statusText = "Saving audio.m4a…" }
                }
                try await exporting.cancellableValue()
            })
        } catch {
            try Task.checkCancellation()
            // The export reports a recording it cannot read; otherwise transcribe its m4a.
            try await exporting.cancellableValue()
            return (MeetingAudio(url: audioURL), try Self.audioDuration(audioURL), nil)
        }
    }

    /// Waits for a model preparation or Options download this job needs.
    private func waitForModel(_ settings: SpeechSettings) async throws {
        // A job can stop waiting without cancelling a download shared with the menu.
        if let preparation = model.modelPreparationTask, model.modelPreparationKind?.isUsed(by: settings) == true {
            setPhase(.preparingModel, fraction: model.modelSetupFraction, status: model.modelSetupStatus)
            for await _ in model.$modelPreparationTask.first(where: { $0 != preparation }).values { break }
            try Task.checkCancellation()
            try await preparation.value
        }
        if model.modelDownload?.kind.isUsed(by: settings) == true {
            let progress = model.$modelDownload.sink { [weak self] download in
                guard let self, !cancelling, let download else { return }
                setPhase(.downloadingModel, fraction: download.fraction)
            }
            defer { progress.cancel() }
            for await _ in model.$modelDownload.first(where: { $0 == nil }).values { break }
        }
        try Task.checkCancellation()
    }

    func updateTranscriptionProgress(_ progress: LocalTranscriptionProgress) {
        guard !cancelling, isProcessing, !isExportingBundle, phase != .labelingSpeakers else { return }
        if let step = progress.modelStep {
            setPhase(step.phase, fraction: step.fraction)
        } else if case .transcribing(let fraction, let language, let pass, let total) = progress {
            let name = TranscriptionLanguage(rawValue: language)?.label ?? language
            setPhase(.transcribing, fraction: fraction, status: "Transcribing \(name) · pass \(pass) of \(total)…")
        } else if case .engineTranscribing(let fraction) = progress {
            setPhase(.transcribing, fraction: fraction, status: "Transcribing with Parakeet…")
        }
    }

    private func setPhase(_ phase: ProcessingPhase, fraction: Double? = nil, status: String? = nil) {
        if self.phase != phase { self.phase = phase }
        let text = status ?? phase.statusText
        if statusText != text { statusText = text }
        setFraction(fraction)
    }

    private func setFraction(_ fraction: Double?) {
        guard AppModel.shownPercent(fraction) != AppModel.shownPercent(self.fraction) else { return }
        self.fraction = fraction
    }
}
