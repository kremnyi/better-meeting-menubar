import AppKit
import SwiftUI

struct MenuBarControlView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var updates: AppUpdater
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var optionsPage: CaptureOptionsView.Page?
    @State private var retranscribingMeeting: MeetingHistoryItem?
    @State private var copiedTranscript = false

    init(captureOptionsPresented: Bool = false) {
        _optionsPage = State(initialValue: captureOptionsPresented ? .options : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
                .padding(12)

            Divider()

            HStack(spacing: 8) {
                Button { optionsPage = optionsPage == nil ? .options : nil } label: {
                    Label("Options", systemImage: "slider.horizontal.3")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverHighlight(cornerRadius: 6)
                .padding(.horizontal, -6)
                .padding(.vertical, -2)
                .keyboardShortcut(",")
                .help("Recording and app options (⌘,)")
                .accessibilityLabel("Options")
                // Trailing edge: below the footer a tall page runs off screen and AppKit flips the popover to the top.
                .popover(item: $optionsPage, arrowEdge: .trailing) { page in
                    CaptureOptionsView(page: page)
                }

                updateStatus.buttonStyle(.plain).font(.caption)

                Spacer()

                Button { NSApp.terminate(nil) } label: {
                    Text("Quit")
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverHighlight(cornerRadius: 6)
                .padding(.horizontal, -6)
                .padding(.vertical, -2)
                .keyboardShortcut("q")
                .help("Quit Better Meeting (⌘Q)")
            }
            .font(.callout)
            // Holds height steady when the small update spinner appears beside callout text.
            .frame(minHeight: 16)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        // Fixed so long titles wrap instead of stretching the menu; layout tests pin this width.
        .frame(width: 304)
        .background(MenuWindowReader(model: model).frame(width: 0, height: 0).accessibilityHidden(true))
        .sheet(item: $retranscribingMeeting) { meeting in
            RetranscriptionView(
                meeting: meeting, languages: model.transcriptionLanguages, hints: model.transcriptionHints,
                settings: MeetingArtifacts.speechSettings(in: meeting.folderURL, preferences: model.speechSettings) ?? model.speechSettings,
                dismiss: { retranscribingMeeting = nil }
            ) { languages, hints, settings in
                model.retryTranscription(meeting, languages: languages, hints: hints, settings: settings)
            }
        }
        .onAppear {
            model.refreshHistory()
            model.refreshCaptureAccess()
        }
        .onChange(of: model.completionMessage) { copiedTranscript = false }
        .task(id: copiedTranscript) {
            guard copiedTranscript else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { copiedTranscript = false }
        }
        .onDisappear {
            // The idle menu showed the message while it was open; don't repeat it next time.
            if model.state == .idle, !model.processing.isProcessing {
                model.completionMessage = nil
            }
        }
    }

    @ViewBuilder
    private var updateStatus: some View {
        switch updates.status {
        case .downloading, .preparing, .installing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(updates.status.message)
            }
            .foregroundStyle(.secondary)
        case .available, .downloaded, .ready:
            let enabled = updates.canPerformAction
            Button(updates.actionTitle, action: updates.performAction)
                .foregroundStyle(enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .disabled(!enabled)
                .help(updates.waitingMessage ?? "Download and install the update, then relaunch Better Meeting")
        case .failed:
            Button { optionsPage = .appSettings } label: {
                Label { Text("Update failed") } icon: { warningIcon }
            }
            .help("Update failed. Open update settings for details.")
            .accessibilityLabel("Update failed. View details")
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .idle: idleContent
        case .preparing, .stopping: preparingContent
        case .recording: recordingContent
        case .failed: failedContent
        }
    }

    /// One stack for both idle states, so the history list keeps its scroll position and search focus.
    private var idleContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            captureSummary

            startControls

            if model.isTranscribingBatch || model.processing.isProcessing {
                processingStatus
            } else {
                idleStatus
            }

            MeetingHistorySection(retranscribingMeeting: $retranscribingMeeting)
        }
    }

    @ViewBuilder
    private var idleStatus: some View {
        Group { transcriptionFailureStatus }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: model.errorMessage)

        modelSetupStatus

        Group { completionStatus }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: model.completionMessage)

        Divider()

        UpcomingMeetingView(calendar: model.calendar) {
            optionsPage = .meetings
        } record: { event in
            model.startRecording(calendarEvent: event)
        }
    }

    private var startControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Meeting name (optional)", text: $model.meetingTitle)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    model.startRecording(calendarEvent: StartRecordingButton.imminentEvent(
                        in: model.calendar, title: model.meetingTitle, at: Date()))
                }
                .help("Press Return to start recording")
            // The button passes the event its label names, so a click near a start or end records that meeting.
            StartRecordingButton(calendar: model.calendar, meetingTitle: model.meetingTitle) {
                model.startRecording(calendarEvent: $0, mode: $1)
            }
        }
    }

    @ViewBuilder
    private var transcriptionFailureStatus: some View {
        if let meeting = model.failedTranscriptionMeeting, let message = model.errorMessage {
            VStack(alignment: .leading, spacing: 8) {
                ErrorPanel(message: message, title: model.failureTitle, details: model.errorDetails)
                HStack(spacing: 8) {
                    Button("Retry transcription", action: model.retryFailedTranscription)
                        .accessibilityLabel("Retry transcription for \(meeting.title)")
                        .help("Transcribe the saved recording again with the same options")
                    Button("Dismiss", action: model.dismissTranscriptionFailure)
                        .help("Hide this message. The meeting stays marked Failed in the list.")
                }
                .buttonStyle(.bordered)
            }
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder
    private var completionStatus: some View {
        if let message = model.completionMessage {
            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.callout)
                    .contentTransition(reduceMotion ? .identity : .opacity)
                    .fixedSize(horizontal: false, vertical: true)
                if message.hasPrefix("Transcribed "), !model.unfinishedRecordings.isEmpty {
                    let count = model.unfinishedRecordings.count
                    Text(count == 1 ? "1 still needs transcription." : "\(count) still need transcription.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let folder = model.completedFolder {
                    actionLayout(completionActions(folder), horizontal: 12, vertical: 4)
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
        }
    }

    private func actionLayout(_ actions: some View, horizontal: CGFloat, vertical: CGFloat) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: horizontal) { actions }
            VStack(alignment: .leading, spacing: vertical) { actions }
        }
    }

    @ViewBuilder
    private func completionActions(_ folder: URL) -> some View {
        if model.hasCompletedTranscript {
            Button("Open Transcript") { AppModel.openTranscript(in: folder) }
            Button {
                if AppModel.copyTranscriptOrAlert(in: folder) {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { copiedTranscript = true }
                    model.accessibilityAnnouncement("Transcript copied.")
                }
            } label: {
                Text(copiedTranscript ? "Copied" : "Copy Transcript")
                    .contentTransition(reduceMotion ? .identity : .opacity)
            }
        }
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    @ViewBuilder
    private var modelSetupStatus: some View {
        if !model.modelReady {
            VStack(alignment: .leading, spacing: 6) {
                if let error = model.modelSetupError {
                    Text("Speech model unavailable. You can still record.")
                    Text(error).wrappingCaption().textSelection(.enabled)
                    Button("Retry setup", action: model.prepareSpeechModel)
                } else {
                    Text(model.modelSetupStatus)
                    if model.modelPreparationTask != nil {
                        ProgressView(value: model.modelSetupFraction)
                            .progressViewStyle(.linear)
                            .accessibilityLabel(model.modelSetupStatus)
                        Text("You can record while setup finishes.")
                    } else {
                        Button("Download model", action: model.prepareSpeechModel)
                            .disabled(model.processing.isProcessing)
                    }
                }
            }
            .font(.callout)
        }
    }

    private var preparingContent: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(model.recording.statusText)
                .font(.callout)
                .foregroundStyle(.secondary)
            ProgressView()
                .progressViewStyle(.linear)
                .accessibilityLabel(model.recording.statusText)
            diskSpaceWarning
        }
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
    }

    private var recordingContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                RecordingElapsed(clock: model.recordingClock)
                Spacer(minLength: 0)
                if model.recording.captureMode == .audioOnly {
                    MeetingRowStatus(text: "Audio only", tinted: false)
                }
            }

            TextField("Meeting name (optional)", text: $model.meetingTitle)
                .textFieldStyle(.roundedBorder)
                .help("The name is used when recording stops")

            AudioMetersView(meters: model.meters)

            ZStack(alignment: .leading) {
                Text(model.recording.statusText)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(model.recording.audioWarning ? 0 : 1)
                    .accessibilityHidden(model.recording.audioWarning)
                VStack(alignment: .leading, spacing: 2) {
                    Label { Text(model.recording.audioWarningTitle).fontWeight(.medium) } icon: { warningIcon }
                    Text(model.recording.audioWarningDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .opacity(model.recording.audioWarning ? 1 : 0)
                .accessibilityHidden(!model.recording.audioWarning)
            }
            .font(.callout)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.recording.audioWarning)

            diskSpaceWarning

            primaryActionButton

            Button { model.cancelRecording() } label: {
                Text("Cancel recording")
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .hoverHighlight(cornerRadius: 6)
            .frame(maxWidth: .infinity)
            .help("Stop and discard this recording without transcribing it")

            modelSetupStatus

            if model.processing.isProcessing {
                Text("Transcribing \(model.processing.title.isEmpty ? "the previous meeting" : model.processing.title) in the background…")
                    .wrappingCaption()
            }
        }
    }

    private var warningIcon: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(Color.attention(colorScheme))
    }

    @ViewBuilder
    private var diskSpaceWarning: some View {
        if let space = model.recording.diskSpace, space.isLow {
            VStack(alignment: .leading, spacing: 2) {
                Label("Low recording disk space", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.attention(colorScheme))
                Text(space.warning).wrappingCaption()
            }
        }
    }

    @ViewBuilder
    private var processingStatus: some View {
        let processing = model.processing
        let batch = model.isTranscribingBatch
        let exporting = processing.isExportingBundle
        let headline = batch ? "Transcribing \(processing.batchIndex) of \(processing.batchTotal)"
            : exporting ? "Exporting bundle" : "Transcribing"
        let subject = processing.title.isEmpty ? "Untitled meeting" : processing.title
        Divider()

        HStack(spacing: 8) {
            Image(systemName: exporting ? "shippingbox" : "waveform")
                .font(.title2)
                .foregroundStyle(.tint)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating,
                              isActive: !reduceMotion && !exporting)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.callout.weight(.medium))
                Text(subject)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(subject)
            }
            Spacer(minLength: 0)
            Button("Cancel", action: model.cancelTranscription)
                .disabled(!processing.canCancel)
                .accessibilityLabel(batch ? "Cancel transcription queue" : exporting ? "Cancel export" : "Cancel transcription")
                .help(batch ? "Stops the queue and keeps saved transcripts and recordings"
                    : exporting ? "Keeps the transcript and previous export bundle"
                    : "Keeps the recording and completed language passes so you can resume later")
        }

        processingIndicator
            .accessibilityLabel(processing.statusText)

        HStack(alignment: .top) {
            Text(processing.statusText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if batch {
                Text("\(model.transcriptionBatchWaiting) waiting")
                    .fixedSize()
            } else if let phase = processing.phase {
                Text(phase.stepText)
                    .fixedSize()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)

        Divider()
    }

    private var processingIndicator: some View {
        // Steps without a known fraction keep the same bar and percentage slot, so the layout holds between steps.
        let fraction = model.processing.fraction
        return HStack(spacing: 8) {
            ProgressView(value: fraction)

            Text(fraction ?? 0, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
                .opacity(fraction == nil ? 0 : 1)
        }
        .progressViewStyle(.linear)
    }

    private var failedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.privacyPermission != nil {
                captureSummary
            }

            if let error = model.errorMessage {
                ErrorPanel(message: error, title: model.failureTitle, details: model.errorDetails)
            }

            if let permission = model.privacyPermission {
                settingsButton("Open System Settings", symbol: "gearshape") {
                    if let url = permission.settingsURL { NSWorkspace.shared.open(url) }
                }
            } else if model.showsRecordingOptionsAction {
                // Trying again with the same missing device fails the same way; choosing another comes first.
                settingsButton("Open Recording Options", symbol: "slider.horizontal.3") { optionsPage = .options }
            } else {
                primaryActionButton
            }

            actionLayout(failureSecondaryActions, horizontal: 8, vertical: 8)
                .buttonStyle(.bordered)
        }
    }

    private func settingsButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol).frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
    }

    @ViewBuilder
    private var failureSecondaryActions: some View {
        // Equal widths line the row up with the full-width primary button above it.
        if model.privacyPermission != nil || model.showsRecordingOptionsAction {
            Button { model.primaryAction() } label: { Text(model.primaryButtonTitle).frame(maxWidth: .infinity) }
                .disabled(retryWaitsForProcessing)
                .help(retryWaitsForProcessing ? "Retry when the current transcription finishes." : "")
        } else if let folder = model.completedFolder {
            Button { NSWorkspace.shared.open(folder) } label: { Text("Show saved files").frame(maxWidth: .infinity) }
        }
        Button(action: model.dismissFailure) { Text("Back to meetings").frame(maxWidth: .infinity) }
    }

    private var primaryActionButton: some View {
        Button(action: model.primaryAction) {
            Label(model.primaryButtonTitle, systemImage: model.primaryButtonSymbol)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(.signalCoral)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.primaryButtonTitle)
        .disabled(retryWaitsForProcessing)
        .help(retryWaitsForProcessing ? "Retry when the current transcription finishes." : "")
    }

    /// Retry transcription does nothing while another job runs, so the failed view's retry waits for it.
    private var retryWaitsForProcessing: Bool {
        model.state == .failed && model.privacyPermission != .screenRecording && model.retryableMeeting != nil
            && (model.processing.isProcessing || model.isTranscribingBatch)
    }

    private var captureSummary: some View {
        let notice = model.captureAccessNotice
        return VStack(spacing: 6) {
            // The symbol flows inline so a wrapped notice centers every line; a Label keeps its title leading.
            Text("\(Image(systemName: model.captureAccessSymbol)) \(notice.text)")
                .font(notice.isSecondary ? .caption : .callout)
                .foregroundStyle(model.captureAccessNeedsAttention
                    ? Color.attention(colorScheme)
                    : notice.isSecondary ? .secondary : .primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)

            if let settingsURL = model.captureAccessSettingsURL {
                Button("Open System Settings") { NSWorkspace.shared.open(settingsURL) }
                    .buttonStyle(.link)
                    .controlSize(.small)
            }
        }
    }
}

private struct StartRecordingButton: View {
    @ObservedObject var calendar: CalendarIntegration
    let meetingTitle: String
    let start: (CalendarEvent?, CaptureMode) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var menuHovering = false

    // Native menus retint template SF Symbols black in light appearance; use a non-template white image.
    private static let menuChevron: NSImage = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        guard let symbol = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return NSImage() }
        // The menu sizes to this image and ignores SwiftUI frames. Full button height makes the whole arrow area
        // open the menu; a glyph-sized one let a click just above or below the arrow start a screen recording.
        return NSImage(size: NSSize(width: 32, height: 28), flipped: false) { rect in
            symbol.draw(in: NSRect(origin: NSPoint(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2),
                                   size: symbol.size))
            return true
        }
    }()

    static func imminentEvent(in calendar: CalendarIntegration, title: String, at now: Date) -> CalendarEvent? {
        guard title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              calendar.enabled, calendar.authorization == .fullAccess else { return nil }
        return CalendarEvent.imminent(in: calendar.events, at: now)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let event = Self.imminentEvent(in: calendar, title: meetingTitle, at: context.date)
            Button { start(event, .screen) } label: {
                HStack(spacing: 0) {
                    Label(event.map { "Record “\($0.title)”" } ?? "Start recording", systemImage: "record.circle")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                    Color.white.opacity(0.25)
                        .frame(width: 1, height: 14)
                        .accessibilityHidden(true)
                    // Reserve the native menu's hit area without nesting it in this button.
                    Color.clear.frame(width: 32, height: 14)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(hovering && !menuHovering && isEnabled ? .signalCoralHover : .signalCoral)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering && !menuHovering && isEnabled)
            .onHover { hovering = $0 }
            .onDisappear {
                hovering = false
                menuHovering = false
            }
            .help(event == nil ? "Record screen and audio. Use the arrow for audio-only."
                : "Records with this meeting’s calendar details. Use the arrow for audio-only, or type a name above to record something else.")
            .accessibilityLabel(event.map { "Record \($0.title)" } ?? "Start recording")
            .overlay(alignment: .trailing) {
                // A sibling control: opening its menu must never trigger screen capture.
                Menu {
                    Button("Record audio-only") { start(event, .audioOnly) }
                        .help("Record system audio and microphone without saving screen video")
                } label: {
                    Image(nsImage: Self.menuChevron)
                        .renderingMode(.original)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 32)
                // On the menu, not in its label: the native menu draws only the label's image.
                .background(menuHovering && isEnabled ? Color.black.opacity(0.12) : .clear)
                .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: 6, topTrailingRadius: 6))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: menuHovering && isEnabled)
                .onHover { menuHovering = $0 }
                .help("Recording options")
                .accessibilityLabel("Recording options")
            }
        }
    }
}

/// Observes the clock alone, so 1 Hz ticks redraw only this text.
private struct RecordingElapsed: View {
    @ObservedObject var clock: RecordingClock

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let elapsed = Timecode.compact(clock.elapsed)
        HStack(spacing: 8) {
            Image(systemName: "circle.fill")
                .font(.body)
                .foregroundStyle(colorScheme == .dark ? Color.signalCoralBright : Color.signalCoral)
                .symbolEffect(.pulse, options: .repeating.speed(0.5), isActive: !reduceMotion)
                .accessibilityHidden(true)
            Text(elapsed)
                .font(.system(.largeTitle, design: .rounded).weight(.medium).monospacedDigit())
                .contentTransition(reduceMotion ? .identity : .numericText(value: clock.elapsed))
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: clock.elapsed)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Recording time")
        .accessibilityValue(elapsed)
    }
}

private struct MenuWindowReader: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> WindowView {
        let view = WindowView()
        view.model = model
        return view
    }

    func updateNSView(_ view: WindowView, context: Context) {}

    final class WindowView: NSView {
        weak var model: AppModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            model?.menuWindow = window
        }
    }
}
