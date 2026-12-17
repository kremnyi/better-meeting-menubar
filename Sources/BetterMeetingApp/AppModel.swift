import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation

private let failedTranscriptionFoldersKey = "failedTranscriptionFolders"

/// A separate object so the 1 Hz tick redraws only the views that show the time.
@MainActor
final class RecordingClock: ObservableObject {
    @Published var elapsed: TimeInterval = 0
}

@MainActor
final class AppModel: ObservableObject {
    @Published var meetingTitle = ""
    private(set) lazy var recording = RecordingSession(model: self)
    private(set) lazy var processing = ProcessingQueue(model: self)
    private(set) lazy var videoCompression: VideoCompression = {
        let compression = VideoCompression()
        compression.isEnabled = { [weak self] in self?.compressesVideo ?? false }
        compression.didReplace = { [weak self] in self?.refreshHistory() }
        compression.isBusy = { [weak self] in self?.isBusy ?? true }
        return compression
    }()
    private var forwardedChanges: [AnyCancellable] = []
    var state: AppState { recording.state }
    let recordingClock = RecordingClock()
    var elapsed: TimeInterval {
        get { recordingClock.elapsed }
        set { recordingClock.elapsed = newValue }
    }
    let meters = AudioMeters()
    weak var menuWindow: NSWindow?
    @Published private(set) var lastError: Error?
    @Published private(set) var transcriptionError: Error?
    @Published var completedFolder: URL? {
        didSet {
            if let folder = completedFolder {
                if let cached = meetingsByRecency.first(where: { $0.folderURL == folder }) {
                    hasCompletedTranscript = cached.hasTranscript
                } else {
                    hasCompletedTranscript = access(folder.appendingPathComponent("transcript.md").path, F_OK) == 0
                }
            } else {
                hasCompletedTranscript = false
            }
            updateRetryableMeeting()
        }
    }
    private(set) var hasCompletedTranscript = false
    @Published private(set) var outputRoot: URL
    var privacyPermission: PrivacyPermission? {
        switch lastError as? RecorderError {
        case .screenPermissionDenied: .screenRecording
        case .microphonePermissionDenied: .microphone
        default: nil
        }
    }
    @Published private(set) var transcriptionHistory: [MeetingHistoryItem] = []
    @Published private(set) var historyError: String?
    var allMeetingCount: Int { meetingsByRecency.count }
    var hasMeetings: Bool { !meetingsByRecency.isEmpty }
    @Published private(set) var failedTranscriptionFolders: Set<URL> = []
    @Published var historyQuery = "" {
        didSet { searchHistory() }
    }
    @Published private(set) var searchingHistory = false
    @Published private(set) var unfinishedRecordings: [MeetingHistoryItem] = []
    @Published private(set) var historyTotalBytes: Int64 = 0
    /// Marker counts from the last scan, by folder; see `MeetingArtifacts.attemptMarkerName`.
    @Published private(set) var attemptCounts: [URL: Int] = [:]
    var isTranscribingBatch: Bool { processing.batchTotal > 0 }
    var transcriptionBatchWaiting: Int { max(0, processing.batchTotal - processing.batchIndex) }
    var isCapturing: Bool { state != .idle && state != .failed }
    var isBusy: Bool { isCapturing || processing.isProcessing }
    @Published private(set) var modelReady = false
    @Published private(set) var modelSetupStatus = "Preparing speech model…"
    @Published private(set) var modelSetupFraction: Double?
    @Published private(set) var modelSetupError: String?
    @Published private(set) var storedModels: [StoredModelInfo] = []
    @Published private(set) var modelDownload: (id: String, kind: StoredModelInfo.Kind, fraction: Double)?
    @Published private(set) var modelDownloadError: String?
    @Published private(set) var modelPreparationTask: Task<Void, Error>?
    private var modelPreparationToken = 0
    private(set) var modelDownloadTask: Task<Void, Never>?
    var modelTransferInProgress: Bool { modelPreparationTask != nil || modelDownloadTask != nil }
    var modelWorkInProgress: Bool { isBusy || modelTransferInProgress }
    @Published private(set) var displays: [(id: CGDirectDisplayID, name: String)] = []
    @Published private(set) var microphones: [(id: String, name: String)] = []
    private var inputWatches: [AnyCancellable] = []
    private var microphoneDiscovery: Task<Void, Never>?
    @Published var selectedDisplayID: CGDirectDisplayID {
        didSet { defaults.set(Int(selectedDisplayID), forKey: "displayID") }
    }
    @Published var selectedMicrophoneID: String {
        didSet { defaults.set(selectedMicrophoneID, forKey: "microphoneID") }
    }
    @Published var captureResolution: CaptureResolution {
        didSet { defaults.set(captureResolution.rawValue, forKey: "captureResolution") }
    }
    @Published var captureQuality: CaptureQuality {
        didSet { defaults.set(captureQuality.rawValue, forKey: "captureQuality") }
    }
    @Published var transcriptionLanguages: [String] {
        didSet { defaults.set(transcriptionLanguages, forKey: "transcriptionLanguages") }
    }
    @Published var transcriptionHints: String {
        didSet { defaults.set(transcriptionHints, forKey: "transcriptionHints") }
    }

    @Published var completionMessage: String?
    lazy var calendar = CalendarIntegration(defaults: defaults)
    lazy var updates = AppUpdater { [weak self] in self?.isBusy ?? true }
    @Published var automaticUpdateChecks: Bool {
        didSet { defaults.set(automaticUpdateChecks, forKey: "checkUpdatesOnLaunch") }
    }
    @Published var menuBarRecordingTime: Bool {
        didSet { defaults.set(menuBarRecordingTime, forKey: "menuBarRecordingTime") }
    }
    @Published var detectsMeetings: Bool {
        didSet {
            defaults.set(detectsMeetings, forKey: "detectMeetings")
            meetingDetector.setEnabled(detectsMeetings)
        }
    }
    lazy var meetingDetector = MeetingDetector(isBusy: { [weak self] in self?.isBusy ?? true })
    @Published var betaUpdates: Bool {
        didSet {
            defaults.set(betaUpdates, forKey: "betaUpdates")
            updates.allowsBetaUpdates = betaUpdates
        }
    }
    @Published var exportAfterRecording: Bool {
        didSet { defaults.set(exportAfterRecording, forKey: "exportAfterRecording") }
    }
    /// After a transcript is saved, the recording's video is re-encoded in the background; see `VideoCompressor`.
    @Published var compressesVideo: Bool {
        didSet {
            defaults.set(compressesVideo, forKey: "compressVideo")
            if compressesVideo { videoCompression.resume(in: outputRoot, delay: .zero) }
        }
    }
    @Published var speechSettings: SpeechSettings {
        didSet { defaults.set(try? JSONEncoder().encode(speechSettings), forKey: "speechSettings") }
    }
    /// The MCP server reads this key in its own process on each request.
    @Published var allowsAIApps: Bool {
        didSet { defaults.set(allowsAIApps, forKey: MeetingTools.accessKey) }
    }

    nonisolated static var defaultOutputRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Better Meetings", isDirectory: true)
    }

    /// The save folder that the app uses, for the MCP server.
    nonisolated static func savedOutputRoot(in defaults: UserDefaults) -> URL {
        defaults.url(forKey: "outputFolder") ?? defaultOutputRoot
    }

    func speechModelChanged() {
        modelReady = Self.modelIsCached(speechSettings)
        prepareSpeechModel()
    }

    private static func modelIsCached(_ settings: SpeechSettings) -> Bool {
        switch settings.selectedEngine {
        case .whisper: LocalTranscriber.cachedModelFolder(model: settings.model) != nil
        case .parakeet: LocalTranscriber.cachedParakeetModels(model: settings.selectedParakeetModel)
        }
    }

    let defaults: UserDefaults
    let transcriber = LocalTranscriber()
    private let library = MeetingLibrary()
    private(set) var modelUnloadTask: Task<Void, Never>?
    var modelUnloadDelay: Duration = .seconds(300)
    lazy var unloadSpeechModels: () async -> Void = { [transcriber] in await transcriber.unloadIfIdle() }
    var quitWhenFinished = false
    private(set) var historySearchTask: Task<Void, Never>?
    private(set) var historyRefreshTask: Task<Void, Never>?
    private(set) var searchWarmupTask: Task<Void, Never>?
    private var historyRefreshStart = ContinuousClock.now - .seconds(1)
    private var meetingsByRecency: [MeetingHistoryItem] = [] {
        didSet {
            updateRetryableMeeting()
            let unfinished = meetingsByRecency.filter(\.needsTranscription)
            if unfinished != unfinishedRecordings { unfinishedRecordings = unfinished }
            let total = meetingsByRecency.reduce(0) { $0 + $1.totalBytes }
            if total != historyTotalBytes { historyTotalBytes = total }
        }
    }
    private(set) var modelPreparationKind: StoredModelInfo.Kind?

    private(set) var retryableMeeting: MeetingHistoryItem?

    private func updateRetryableMeeting() {
        retryableMeeting = completedFolder.flatMap { folder in
            meetingsByRecency.first { $0.folderURL == folder } ?? MeetingArtifacts.meeting(in: folder, measuringSize: false)
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        failedTranscriptionFolders = Set((defaults.stringArray(forKey: failedTranscriptionFoldersKey) ?? []).map {
            URL(fileURLWithPath: $0).standardizedFileURL
        })
        let savedRoot = defaults.url(forKey: "outputFolder")
        let defaultRoot = Self.defaultOutputRoot
        if savedRoot == nil { try? FileManager.default.createDirectory(at: defaultRoot, withIntermediateDirectories: true) }
        outputRoot = savedRoot ?? defaultRoot
        selectedDisplayID = CGDirectDisplayID(clamping: defaults.integer(forKey: "displayID"))
        selectedMicrophoneID = defaults.string(forKey: "microphoneID") ?? ""
        captureResolution = CaptureResolution(rawValue: defaults.integer(forKey: "captureResolution")) ?? .pixels1440
        captureQuality = CaptureQuality(rawValue: defaults.integer(forKey: "captureQuality")) ?? .standard
        transcriptionLanguages = TranscriptionLanguage.candidates(from: defaults.stringArray(forKey: "transcriptionLanguages") ?? [])
        transcriptionHints = defaults.string(forKey: "transcriptionHints") ?? ""
        exportAfterRecording = defaults.bool(forKey: "exportAfterRecording")
        compressesVideo = defaults.object(forKey: "compressVideo") as? Bool ?? true
        allowsAIApps = MeetingTools.isAllowed(in: defaults)
        automaticUpdateChecks = defaults.bool(forKey: "checkUpdatesOnLaunch")
        betaUpdates = defaults.bool(forKey: "betaUpdates")
        menuBarRecordingTime = defaults.object(forKey: "menuBarRecordingTime") as? Bool ?? true
        detectsMeetings = defaults.bool(forKey: "detectMeetings")
        speechSettings = defaults.data(forKey: "speechSettings")
            .flatMap { try? JSONDecoder().decode(SpeechSettings.self, from: $0) } ?? SpeechSettings()
        if (try? speechSettings.validate()) == nil { speechSettings = SpeechSettings() }
        let loadedSettings = speechSettings
        // Default on for preferences only; a saved meeting without the field keeps no labels on retry.
        if speechSettings.speakerLabels == nil { speechSettings.speakerLabels = true }
        if speechSettings.engine == nil, !transcriptionLanguages.allSatisfy(SpeechSettings.parakeetLanguages.contains) {
            speechSettings.engine = .whisper
        }
        if speechSettings != loadedSettings { defaults.set(try? JSONEncoder().encode(speechSettings), forKey: "speechSettings") }
        modelReady = Self.modelIsCached(speechSettings)
        grantedAccess = captureAccess()
        updates.allowsBetaUpdates = betaUpdates
        forwardedChanges = [recording.objectWillChange, processing.objectWillChange].map { $0.sink { [weak self] in self?.objectWillChange.send() } }
        refreshHistory()
        videoCompression.resume(in: outputRoot)
    }

    var captureAccess: () -> (screen: Bool, microphone: AVAuthorizationStatus) = {
        (CGPreflightScreenCaptureAccess(), AVCaptureDevice.authorizationStatus(for: .audio))
    } {
        didSet { refreshCaptureAccess() }
    }

    var accessibilityAnnouncement: (String) -> Void = { message in
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    @Published private(set) var grantedAccess: (screen: Bool, microphone: AVAuthorizationStatus) = (false, .notDetermined)

    func refreshCaptureAccess() {
        let access = captureAccess()
        if access != grantedAccess { grantedAccess = access }
    }

    func watchInputs() {
        guard inputWatches.isEmpty else { return }
        let center = NotificationCenter.default
        inputWatches = [
            Publishers.Merge(
                center.publisher(for: AVCaptureDevice.wasConnectedNotification),
                center.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMicrophones() },
            center.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshDisplays() },
        ]
        refreshDisplays()
        refreshMicrophones()
    }

    private func refreshDisplays() {
        let found = NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { (id: $0.uint32Value, name: screen.localizedName) }
        }
        if !displays.elementsEqual(found, by: ==) { displays = found }
    }

    /// Off the main thread: discovery can take seconds while it looks for Continuity or virtual microphones.
    private func refreshMicrophones() {
        microphoneDiscovery?.cancel()
        microphoneDiscovery = Task {
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .utility) {
                AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
                ).devices.map { (id: $0.uniqueID, name: $0.localizedName) }
            }.value
            if !Task.isCancelled, !microphones.elementsEqual(found, by: ==) { microphones = found }
        }
    }

    // Download-only; each engine loads on first transcription so picking one never compiles in the background.
    func prepareSpeechModel() {
        guard !modelReady, !processing.isProcessing, modelDownloadTask == nil, state == .idle || state == .recording else { return }
        let kind = StoredModelInfo.Kind(speechSettings)
        prepareSpeechModel { [transcriber] progress in
            try await transcriber.download(kind) { progress(.downloadingModel($0)) }
        }
    }

    func prepareSpeechModel(
        _ prepare: @escaping (@escaping @Sendable (LocalTranscriptionProgress) -> Void) async throws -> Void
    ) {
        modelPreparationTask?.cancel()
        modelPreparationToken += 1
        let token = modelPreparationToken
        modelPreparationKind = StoredModelInfo.Kind(speechSettings)
        modelReady = false
        modelSetupError = nil
        modelSetupFraction = nil
        modelSetupStatus = "Preparing speech model…"
        modelPreparationTask = Task {
            defer {
                if modelPreparationToken == token {
                    modelPreparationTask = nil
                    modelPreparationKind = nil
                }
            }
            do {
                try await prepare { [weak self] progress in
                    Task { @MainActor [weak self] in
                        if self?.modelPreparationToken == token { self?.updateModelSetupProgress(progress) }
                    }
                }
                guard modelPreparationToken == token else { return }
                modelReady = true
                modelSetupStatus = "Speech model ready"
                await refreshStoredModels()
            } catch {
                guard modelPreparationToken == token else { return }
                modelReady = false
                if error is CancellationError {
                    modelSetupStatus = "Speech model download cancelled"
                } else {
                    modelSetupError = error.localizedDescription
                    modelSetupStatus = "Speech model unavailable"
                }
                await refreshStoredModels()
                throw error
            }
        }
    }

    func refreshStoredModels() async {
        storedModels = await Task.detached(priority: .utility) { LocalTranscriber.storedModels() }.value
    }

    func deleteStoredModel(_ item: StoredModelInfo) async {
        guard !modelWorkInProgress else { return }
        modelDownloadError = nil
        do {
            try await transcriber.deleteStoredModel(at: item.url)
        } catch {
            modelDownloadError = "Couldn’t delete \(item.title): \(error.localizedDescription)"
        }
        modelReady = Self.modelIsCached(speechSettings)
        if !modelReady {
            modelSetupError = nil
            modelSetupStatus = "Speech model not downloaded"
            modelSetupFraction = nil
        }
        await refreshStoredModels()
    }

    func downloadStoredModel(_ item: StoredModelInfo) {
        downloadStoredModel(item) { [transcriber] report in
            try await transcriber.download(item.kind, progress: report)
        }
    }

    func cancelModelDownload() {
        modelDownloadTask?.cancel()
    }

    func downloadStoredModel(
        _ item: StoredModelInfo, _ download: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void
    ) {
        guard !modelWorkInProgress else { return }
        modelDownloadError = nil
        modelDownload = (item.id, item.kind, 0)
        modelDownloadTask = Task {
            defer {
                modelDownload = nil
                modelDownloadTask = nil
            }
            let report: @Sendable (Double) -> Void = { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, let shown = modelDownload, shown.id == item.id,
                          Self.shownPercent(fraction) != Self.shownPercent(shown.fraction) else { return }
                    modelDownload = (item.id, item.kind, fraction)
                }
            }
            do {
                try await download(report)
            } catch {
                // A cancelled download often throws URLError.cancelled rather than CancellationError.
                guard Task.isCancelled || error is CancellationError else {
                    modelDownloadError = "Couldn’t download \(item.title): \(error.localizedDescription)"
                    return
                }
            }
            // Also after a cancel: it can arrive after the last file was saved.
            modelDownload = nil
            modelReady = Self.modelIsCached(speechSettings)
            await refreshStoredModels()
        }
    }

    private func updateModelSetupProgress(_ progress: LocalTranscriptionProgress) {
        guard modelPreparationTask != nil, let step = progress.modelStep else { return }
        if modelSetupStatus != step.phase.statusText { modelSetupStatus = step.phase.statusText }
        if Self.shownPercent(step.fraction) != Self.shownPercent(modelSetupFraction) { modelSetupFraction = step.fraction }
        if processing.isProcessing,
           [.preparingModel, .downloadingModel, .loadingModel].contains(processing.phase) {
            processing.updateTranscriptionProgress(progress)
        }
    }

    func updateFailedTranscriptionFolders(_ update: (inout Set<URL>) -> Void) {
        var folders = failedTranscriptionFolders
        update(&folders)
        guard folders != failedTranscriptionFolders else { return }
        let normalized = Set(folders.map { $0.standardizedFileURL })
        guard normalized != failedTranscriptionFolders else { return }
        failedTranscriptionFolders = normalized
        defaults.set(normalized.map(\.path), forKey: failedTranscriptionFoldersKey)
    }

    func retryTranscription(_ item: MeetingHistoryItem, languages: [String]? = nil, hints: String? = nil, settings: SpeechSettings? = nil) {
        guard !isBusy, !isTranscribingBatch else { return }
        if let backup = item.recoveryFolder {
            lastError = MeetingActionError.transcriptRecovery(backup)
            return
        }
        if recording.state == .failed { recording.state = .idle }
        prepareSavedTranscription(item)
        processing.enqueue(run(
            for: item, replacing: item.needsTranscription ? nil : item,
            languages: languages, hints: hints,
            settings: settings
        ))
    }

    func retryFailedTranscription() {
        guard let item = retryableMeeting else { return }
        let options = processing.retryOptions(for: item.folderURL)
        retryTranscription(item, languages: options?.languages, hints: options?.hints, settings: options?.settings)
    }

    func dismissTranscriptionFailure() {
        guard transcriptionError != nil else { return }
        transcriptionError = nil
        completedFolder = nil
    }

    func transcribeAllRecordings() {
        transcribeAllRecordings { [self] item in
            await processing.finishRecording(run(for: item, replacing: nil), inBatch: true)
        }
    }

    func transcribeAllRecordings(_ process: @escaping (MeetingHistoryItem) async -> Bool) {
        let recordings = transcribableRecordings
        guard state == .idle, !processing.isProcessing, !isTranscribingBatch, !recordings.isEmpty else { return }
        processing.startBatch(recordings, process: process)
    }

    var transcribableRecordings: [MeetingHistoryItem] {
        historyError == nil ? unfinishedRecordings.filter { $0.recoveryFolder == nil && !isHeld($0) } : []
    }

    /// Times the app died while it transcribed this meeting. The marker of a job that runs now is not a death.
    /// A meeting with a saved transcript is never held: a failed re-transcription leaves that transcript intact.
    func appStops(_ item: MeetingHistoryItem) -> Int {
        guard item.needsTranscription, !attemptCounts.isEmpty else { return 0 }
        let folder = item.folderURL.standardizedFileURL
        let running = processing.markedFolder == folder ? 1 : 0
        return max(0, (attemptCounts[folder] ?? 0) - running)
    }

    /// A held meeting stays out of "Transcribe all"; the user can still transcribe it alone.
    func isHeld(_ item: MeetingHistoryItem) -> Bool { appStops(item) >= MeetingArtifacts.deathLimit }

    static func heldMessage(stops: Int) -> String {
        "Transcription stopped the app \(stops == 2 ? "twice" : "\(stops) times"). Transcribe it alone or check the audio."
    }

    func retryTranscriptRecovery(_ item: MeetingHistoryItem) {
        do {
            try MeetingArtifacts.recoverTranscript(in: item.folderURL)
            lastError = nil
            if completedFolder?.standardizedFileURL.path == item.folderURL.standardizedFileURL.path {
                transcriptionError = nil
            }
            updateFailedTranscriptionFolders { $0.remove(item.folderURL.standardizedFileURL) }
        } catch { NSAlert(error: error).runActive() }
        refreshHistory()
    }

    private func run(
        for item: MeetingHistoryItem, replacing: MeetingHistoryItem?,
        languages: [String]? = nil, hints: String? = nil, settings: SpeechSettings? = nil
    ) -> ProcessingRun {
        ProcessingRun(
            folder: item.folderURL,
            recordedAt: item.recordedAt,
            title: item.title,
            titleWasProvided: item.titleWasProvided,
            replacing: replacing,
            languages: languages ?? transcriptionLanguages,
            hints: hints ?? transcriptionHints,
            settings: (settings ?? MeetingArtifacts.speechSettings(in: item.folderURL, preferences: speechSettings) ?? speechSettings).withResolvedEngine
        )
    }

    func prepareSavedTranscription(_ item: MeetingHistoryItem) {
        completionMessage = nil
        transcriptionError = nil
        if !isCapturing { elapsed = item.duration }
        if state != .failed {
            completedFolder = nil
            lastError = nil
        }
        processing.show(item)
    }

    func cancelTranscription() { processing.cancel() }

    func exportBundle(_ meeting: MeetingHistoryItem) {
        guard state == .idle, !processing.isProcessing else { return }
        completionMessage = nil
        lastError = nil
        transcriptionError = nil
        processing.export(meeting)
    }

    func dismissFailure() {
        guard state == .failed else { return }
        recording.state = .idle
        lastError = nil
        meetingTitle = ""
        refreshHistory()
    }

    func setOutputFolder(_ url: URL) {
        outputRoot = url
        historyError = nil
        defaults.set(url, forKey: "outputFolder")
        updateFailedTranscriptionFolders { $0.removeAll() }
        meetingsByRecency = []
        attemptCounts = [:]
        transcriptionHistory = []
        // Cancel now: a pending search over the old folder must not publish before the new scan.
        historySearchTask?.cancel()
        searchWarmupTask?.cancel()
        // The cancelled search never reports back, and a failed scan of the new folder starts no new one.
        searchingHistory = false
        refreshHistory()
    }

    func refreshHistory(scan: (@Sendable (URL) throws -> [MeetingHistoryItem])? = nil) {
        historyRefreshTask?.cancel()
        let root = outputRoot
        let scan = scan ?? { [library] in try library.meetings(in: $0) }
        // The first refresh scans at once; later ones within 300 ms join one trailing scan.
        let now = ContinuousClock.now
        let start = historyRefreshStart > now ? historyRefreshStart : max(now, historyRefreshStart + .milliseconds(300))
        historyRefreshStart = start
        historyRefreshTask = Task.detached(priority: .userInitiated) { [weak self] in
            if start > now {
                try? await Task.sleep(until: start, clock: .continuous)
                guard !Task.isCancelled else { return }
            }
            do {
                var meetings = try scan(root)
                guard !Task.isCancelled else { return }
                // A finished meeting precedes a pending one with the same timestamp.
                meetings.sort {
                    if $0.recordedAt != $1.recordedAt { return $0.recordedAt > $1.recordedAt }
                    return !$0.needsTranscription && $1.needsTranscription
                }
                await self?.showHistory(meetings, attempts: MeetingArtifacts.attemptCounts(of: meetings))
            } catch {
                await self?.showHistoryError(error, root: root)
            }
        }
    }

    private func showHistoryError(_ error: Error, root: URL) {
        guard !Task.isCancelled, outputRoot == root else { return }
        historyError = error.localizedDescription
    }

    private func showHistory(_ meetings: [MeetingHistoryItem], attempts: [URL: Int]) {
        guard !Task.isCancelled else { return }
        if attempts != attemptCounts { attemptCounts = attempts }
        if historyError != nil { historyError = nil }
        if meetings != meetingsByRecency { meetingsByRecency = meetings }
        if !failedTranscriptionFolders.isEmpty {
            updateFailedTranscriptionFolders { $0.formIntersection(meetings.lazy.map { $0.folderURL.standardizedFileURL }) }
        }
        searchHistory()
        if !meetings.isEmpty, historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isBusy {
            searchWarmupTask?.cancel()
            searchWarmupTask = Task.detached(priority: .background) { [library] in
                library.warmSearchIndex(for: meetings)
            }
        }
    }

    private func searchHistory() {
        historySearchTask?.cancel()
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            if searchingHistory { searchingHistory = false }
            if transcriptionHistory != meetingsByRecency { transcriptionHistory = meetingsByRecency }
            return
        }
        searchWarmupTask?.cancel()
        let meetings = meetingsByRecency
        searchingHistory = true
        historySearchTask = Task.detached(priority: .userInitiated) { [weak self, library] in
            guard !Task.isCancelled else { return }
            let matches = library.search(meetings, query: query)
            await self?.showSearchResults(matches)
        }
    }

    private func showSearchResults(_ matches: [MeetingHistoryItem]) {
        guard !Task.isCancelled else { return }
        if transcriptionHistory != matches { transcriptionHistory = matches }
        searchingHistory = false
    }

    func moveMeetingToTrash(
        _ meeting: MeetingHistoryItem,
        trash: (URL) throws -> Void = FileManager.moveToTrash
    ) {
        guard state == .idle, !processing.isProcessing else { return }
        do {
            try trash(meeting.folderURL)
            updateFailedTranscriptionFolders { $0.remove(meeting.folderURL) }
            completedFolder = nil
            completionMessage = "Moved “\(meeting.title)” to the Trash."
        } catch {
            NSAlert(error: error).runActive()
        }
        refreshHistory()
    }

    func renameMeeting(_ meeting: MeetingHistoryItem) {
        guard state == .idle, !processing.isProcessing else { return }
        let alert = NSAlert()
        alert.messageText = "Rename meeting"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        nameField.stringValue = meeting.title
        nameField.setAccessibilityLabel("Meeting name")
        alert.accessoryView = nameField
        alert.window.initialFirstResponder = nameField
        guard alert.runActive() == .alertFirstButtonReturn else { return }
        // Only a new name moves the folder under a running job.
        if nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) != meeting.title {
            videoCompression.cancelJob(in: meeting.folderURL)
        }
        do {
            let folder = try MeetingArtifacts.renameMeeting(meeting, to: nameField.stringValue)
            videoCompression.requeueIfPending(folder)
            if completedFolder == meeting.folderURL { completedFolder = folder }
            updateFailedTranscriptionFolders {
                guard $0.remove(meeting.folderURL) != nil else { return }
                $0.insert(folder)
            }
        } catch {
            NSAlert(error: error).runActive()
        }
        refreshHistory()
    }

    func startRecording(calendarEvent: CalendarEvent? = nil, mode: CaptureMode = .screen) {
        guard !isCapturing else { return }
        lastError = nil
        transcriptionError = nil
        completedFolder = nil
        recording.start(calendarEvent: calendarEvent, mode: mode)
    }

    func cancelRecording() { recording.cancel() }

    func processingDidFinish() {
        guard !isCapturing else { return }
        elapsed = 0
        if state == .idle { lastError = nil }
    }

    func showJobResult(in folder: URL) {
        if state != .failed { completedFolder = folder }
    }

    func transcriptSaved(in folder: URL) {
        transcriptionError = nil
        showJobResult(in: folder)
        updateFailedTranscriptionFolders { $0.remove(folder) }
        modelReady = Self.modelIsCached(speechSettings)
        modelSetupError = nil
        refreshHistory()
        videoCompression.enqueue(folder)
    }

    func transcriptionCancelled(in folder: URL) {
        transcriptionError = nil
        showJobResult(in: folder)
        refreshHistory()
    }

    func transcriptionFailed(in folder: URL, error: Error) {
        showJobResult(in: folder)
        updateFailedTranscriptionFolders { $0.insert(folder) }
        if state == .idle {
            transcriptionError = error
            refreshHistory()
        }
    }

    func cancelModelUnload() {
        modelUnloadTask.take()?.cancel()
    }

    func scheduleModelUnload() {
        modelUnloadTask?.cancel()
        modelUnloadTask = Task { [weak self] in
            // A busy app tries again later, so a recording that is discarded still releases the model.
            while true {
                try? await Task.sleep(for: self?.modelUnloadDelay ?? .seconds(300))
                guard !Task.isCancelled, let self else { return }
                if !isBusy { break }
            }
            await self?.unloadSpeechModels()
        }
    }

    static func shownPercent(_ fraction: Double?) -> Int? {
        fraction.map { Int(($0 * 100).rounded()) }
    }

    func fail(_ error: Error, folder: URL? = nil) {
        recording.stopTimer()
        recording.state = .failed
        recording.statusText = "Couldn’t finish this recording."
        transcriptionError = nil
        if processing.task == nil {
            processing.fraction = nil
            processing.phase = nil
        }
        lastError = error
        if let folder {
            updateFailedTranscriptionFolders { $0.insert(folder) }
            completedFolder = folder
        }
        refreshHistory()
        completeTermination(false)
    }
}

extension NSAlert {
    /// A menu-bar app must activate first, or the alert never becomes key and its text field ignores mouse selection.
    @MainActor
    @discardableResult
    func runActive() -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return runModal()
    }
}
