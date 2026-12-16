import AppKit
import AVFoundation
import Combine

@MainActor
final class RecordingSession: ObservableObject {
    @Published var state: AppState = .idle { didSet { model.refreshCaptureAccess() } }
    @Published var statusText = "Ready to record your display and audio."
    @Published private(set) var audioWarning = false
    private static let audioCheckDelay: TimeInterval = 30
    private static let noAudioTitle = "No audio detected yet"
    @Published private(set) var audioWarningTitle = RecordingSession.noAudioTitle
    var audioWarningDetail: String {
        switch audioWarningTitle {
        case Self.noAudioTitle: "Check your microphone and meeting audio."
        case RecordingAudioHealth.quietMicrophoneTitle:
            "A call app may be holding it with voice processing, so your voice can be missing. Try headphones with a microphone."
        case RecordingAudioHealth.silentMicrophoneTitle:
            "Check the microphone's mute switch, and other apps that use it."
        default: "Check the source if audio is expected."
        }
    }
    @Published private(set) var diskSpace: RecordingDiskSpace?
    private(set) var captureMode: CaptureMode = .screen
    private(set) var id: UUID?
    var activeFolder: URL?
    private var recordedAt: Date?
    var titleWasProvided = true
    private var folderTitle = ""
    private var timer: Timer?
    private var audioWarningTask: Task<Void, Never>?
    private var diskWarningTask: Task<Void, Never>?
    private var lastDiskCheck = Date.distantPast
    private var startTask: Task<Void, Never>?
    private let recorder = MeetingRecorder()
    /// Returns once capture stops; the returned task ends when the recording file is complete.
    lazy var stopCapture: () async throws -> Task<Void, Error> = { [recorder] in try await recorder.stop() }
    lazy var requestCapturePermissions: () async throws -> Void = { [recorder] in try await recorder.requestPermissions() }
    lazy var startCapture: (URL, CaptureMode) async throws -> Void = { [recorder, model] url, mode in
        try await recorder.start(
            to: url, displayID: model.selectedDisplayID, microphoneID: model.selectedMicrophoneID,
            resolution: model.captureResolution, quality: model.captureQuality, mode: mode
        )
    }
    unowned let model: AppModel

    init(model: AppModel) {
        self.model = model
        recorder.onUnexpectedStop = { [weak self] error in
            self?.captureStoppedExternally(with: error)
        }
    }

    func start(calendarEvent: CalendarEvent?, mode: CaptureMode) {
        stopTimer()
        model.elapsed = 0
        state = .preparing
        captureMode = mode
        statusText = "Checking screen and microphone access…"
        activeFolder = nil
        recordedAt = nil

        let manualTitle = model.meetingTitle
        startTask = Task { [model] in
            defer { startTask = nil }
            do {
                try Task.checkCancellation()
                let root = model.outputRoot
                let space = await Task.detached(priority: .utility) { RecordingDiskSpace.read(at: root) }.value
                checkDiskSpace(space)
                try space?.preflight()
                try await requestCapturePermissions()

                // Resolve only the exact event the user clicked, never a title/time match.
                let event: CalendarEvent? = if let calendarEvent {
                    try await model.calendar.eventForRecording(id: calendarEvent.id)
                } else { nil }
                let title = event?.title ?? manualTitle
                model.meetingTitle = title
                titleWasProvided = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                folderTitle = title
                let startedAt = Date()
                let folder = try MeetingArtifacts.createDirectory(
                    in: model.outputRoot,
                    title: title,
                    recordedAt: startedAt
                )
                activeFolder = folder
                try event?.attach(to: folder, recordedAt: startedAt)
                try await startCapture(folder.appendingPathComponent(mode.filename), mode)
                didStart(at: startedAt)
                // Capture never waits for the user to answer the prompt.
                Task { await MeetingNotifications.requestPermission() }
            } catch {
                discardUnstartedFolder()
                model.fail(error, folder: activeFolder)
            }
        }
    }

    func cancelStart() {
        startTask?.cancel()
        discardUnstartedFolder()
    }

    func cancel(
        confirm: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runActive() },
        trash: @escaping (URL) throws -> Void = FileManager.moveToTrash
    ) {
        guard state == .recording else { return }
        let alert = NSAlert()
        alert.messageText = "Cancel this recording?"
        alert.informativeText = "The recording stops and is moved to the Trash. It won’t be transcribed."
        alert.addButton(withTitle: "Keep recording")
        alert.addButton(withTitle: "Cancel Recording")
        alert.buttons[1].hasDestructiveAction = true
        // Capture may have stopped while the confirmation was open.
        guard confirm(alert) == .alertSecondButtonReturn, state == .recording else { return }
        stopTimer()
        let folder = activeFolder
        state = .stopping
        statusText = "Stopping the recording before moving it to the Trash…"
        Task { [model] in
            do {
                // The file must be complete before its folder moves to the Trash.
                try await stopCapture().value
                guard let folder else { throw AppError.missingRecording }
                try trash(folder)
                activeFolder = nil
                recordedAt = nil
                model.elapsed = 0
                model.meetingTitle = ""
                state = .idle
                model.accessibilityAnnouncement("Recording cancelled.")
                model.refreshHistory()
                if !model.processing.isProcessing { model.completeTermination(true) }
            } catch {
                model.fail(error, folder: activeFolder)
            }
        }
    }

    private func discardUnstartedFolder() {
        // Capture may start while a confirmation is open; never discard a live recording.
        guard state == .preparing, let folder = activeFolder,
              MeetingArtifacts.removeFolderWithoutMedia(folder) else { return }
        activeFolder = nil
        recordedAt = nil
    }

    private func captureStoppedExternally(with error: Error?) {
        guard state == .recording else { return }
        if let error {
            model.fail(error, folder: activeFolder)
        } else {
            finish(stoppingCapture: false)
        }
    }

    func finish(stoppingCapture stopCapture: Bool) {
        if let recordedAt {
            model.elapsed = Date().timeIntervalSince(recordedAt)
        }
        stopTimer()
        guard var run = takeCaptureRun() else {
            model.fail(AppError.missingRecording, folder: activeFolder)
            return
        }
        // The run keeps this meeting's name; from here on the field names the next recording.
        model.meetingTitle = ""
        titleWasProvided = true
        state = stopCapture ? .stopping : .idle
        if stopCapture { statusText = "Stopping the recording…" }
        model.accessibilityAnnouncement("Recording stopped. Transcription started.")
        model.processing.showFinalizing(run.folder)
        if stopCapture {
            let (folder, title) = (run.folder, run.title)
            run.stopTask = Task { [model] in
                let file: Task<Void, Error>
                do {
                    file = try await self.stopCapture()
                    if state == .stopping { state = .idle }
                } catch {
                    model.fail(error, folder: folder)
                    throw error
                }
                // The next recording can start while the file finishes, so a failure here fails only this meeting.
                do {
                    try await file.value
                } catch {
                    await model.processing.reportFailure(error, title: title, folder: folder)
                    throw error
                }
            }
        }
        model.processing.enqueue(run)
    }

    private func takeCaptureRun() -> ProcessingRun? {
        guard let folder = activeFolder, let recordedAt else { return nil }
        activeFolder = nil
        self.recordedAt = nil
        let meetingTitle = model.meetingTitle
        let editedTitle = meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProcessingRun(
            folder: folder,
            recordedAt: recordedAt,
            title: editedTitle.isEmpty ? folderTitle : meetingTitle,
            titleWasProvided: titleWasProvided || !editedTitle.isEmpty,
            replacing: nil,
            languages: model.transcriptionLanguages,
            hints: model.transcriptionHints,
            settings: model.speechSettings.withResolvedEngine,
            folderTitle: folderTitle,
            captureLength: model.elapsed
        )
    }

    func didStart(at startDate: Date) {
        stopTimer()
        recordedAt = startDate
        model.completionMessage = nil
        let recordingID = UUID()
        id = recordingID
        model.elapsed = 0
        state = .recording
        // The detector watches only the default input; a recording on it ends with the idle event that re-arms it.
        if model.detectsMeetings {
            let microphone = model.selectedMicrophoneID
            let onDefault = microphone.isEmpty || microphone == AVCaptureDevice.default(for: .audio)?.uniqueID
            model.meetingDetector.ownRecordingStarted(onWatchedMicrophone: onDefault)
            model.meetingDetector.watchCallEnd(recordingID: recordingID)
        }
        let mic = model.activeMicrophoneName ?? "microphone"
        statusText = captureMode == .audioOnly
            ? "Recording system audio and \(mic). No screen video is saved."
            : "Recording the selected display, system audio, and \(mic)."
        model.accessibilityAnnouncement("Recording started.")
        refreshDiskSpace()
        // Added to the main run loop below, so each tick already runs on the main actor.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .recording, self.id == recordingID else { return }
                let model = self.model
                let elapsed = Date().timeIntervalSince(startDate)
                if Int(elapsed) != Int(model.elapsed) { model.elapsed = elapsed }
                if model.menuWindow?.isVisible == true {
                    model.meters.update(
                        microphone: self.recorder.audioLevel(microphone: true),
                        system: self.recorder.audioLevel(microphone: false)
                    )
                }
                if elapsed >= Self.audioCheckDelay || self.audioWarning {
                    let heard = self.recorder.hasDetectedAudio
                    self.checkAudio(elapsed: elapsed, audioDetected: heard, health: heard ? self.recorder.audioHealth() : nil)
                }
                if Date().timeIntervalSince(self.lastDiskCheck) >= 10 { self.refreshDiskSpace() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func checkAudio(elapsed: TimeInterval, audioDetected: Bool, health: RecordingAudioHealth? = nil) {
        guard state == .recording else { return }
        let title: String? = elapsed < Self.audioCheckDelay ? nil
            : (!audioDetected ? Self.noAudioTitle : health?.warning)
        let warning = title != nil
        guard audioWarning != warning || (warning && audioWarningTitle != title) else { return }
        if let title { audioWarningTitle = title }
        audioWarning = warning
        let message = "\(audioWarningTitle). \(audioWarningDetail)"
        if warning { model.accessibilityAnnouncement(message) }
        let previousWarning = clearWarning(&audioWarningTask, identifier: id?.uuidString)
        if warning, model.menuWindow?.isVisible != true, let id {
            audioWarningTask = Task {
                _ = await previousWarning?.value
                guard !Task.isCancelled else { return }
                await MeetingNotifications.post(MeetingNotifications.audioWarning(recordingID: id, message: message))
            }
        }
    }

    private func refreshDiskSpace() {
        guard let recordingID = id else { return }
        lastDiskCheck = Date()
        let destination = activeFolder ?? model.outputRoot
        Task {
            let space = await Task.detached(priority: .utility) { RecordingDiskSpace.read(at: destination) }.value
            guard id == recordingID else { return }
            checkDiskSpace(space)
        }
    }

    func checkDiskSpace(_ space: RecordingDiskSpace?) {
        guard state == .recording || state == .preparing else { return }
        // A screen recording that hits a full drive cannot be opened, so stop while it can still be finished.
        if state == .recording, let space, space.isTooLow(recordedFor: recordedAt.map { Date().timeIntervalSince($0) } ?? 0) {
            let recordingID = id
            let message = "Recording stopped with \(space.available) left on the recording drive. Free space before the next recording."
            finish(stoppingCapture: true)
            model.accessibilityAnnouncement(message)
            // Always notify: the menu cannot show this reason once the recording is processing.
            if let recordingID {
                let alert = MeetingNotifications.diskWarning(recordingID: recordingID, message: message, stopped: true)
                Task { await MeetingNotifications.post(alert) }
            }
            return
        }
        let wasLow = diskSpace?.isLow == true
        if diskSpace?.availableBytes != space?.availableBytes { diskSpace = space }
        guard let space, space.isLow else {
            if wasLow { clearWarning(&diskWarningTask, identifier: id.map(MeetingNotifications.diskWarningID)) }
            return
        }
        guard !wasLow else { return }
        model.accessibilityAnnouncement("Low recording disk space. \(space.warning)")
        if model.menuWindow?.isVisible != true, let id {
            diskWarningTask = Task {
                await MeetingNotifications.post(MeetingNotifications.diskWarning(recordingID: id, message: space.warning))
            }
        }
    }

    @discardableResult
    private func clearWarning(_ task: inout Task<Void, Never>?, identifier: String?) -> Task<Void, Never>? {
        guard let previous = task.take() else { return nil }
        previous.cancel()
        if let identifier { MeetingNotifications.remove(identifier) }
        return previous
    }

    func stopTimer() {
        timer.take()?.invalidate()
        clearWarning(&audioWarningTask, identifier: id?.uuidString)
        clearWarning(&diskWarningTask, identifier: id.map(MeetingNotifications.diskWarningID))
        if audioWarning { audioWarning = false }
        if audioWarningTitle != Self.noAudioTitle { audioWarningTitle = Self.noAudioTitle }
        if diskSpace != nil { diskSpace = nil }
        id = nil
        model.meetingDetector.recordingEnded()
        model.meters.update(microphone: 0, system: 0)
    }
}
