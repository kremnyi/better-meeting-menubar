import AppKit
import SwiftUI

struct MeetingHistorySection: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var retranscribingMeeting: MeetingHistoryItem?
    @State private var searchFocusRequest = 0
    @State private var copiedMeetingID: URL?

    /// Every row is this tall, divider included, so view-aligned snapping never leaves a gap or a cut-off row.
    static let rowHeight: CGFloat = 43
    static let visibleRows = 5
    static let hoverInset: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = model.historyError {
                ErrorPanel(message: model.hasMeetings
                           ? "Meetings folder unavailable. Showing the last available list."
                           : "Meetings folder unavailable. Your recordings are kept.", details: error)
                HStack {
                    Button("Retry") { model.refreshHistory() }
                    Button("Choose folder…") { model.chooseOutputFolder() }
                        .disabled(model.fileSettingsLocked)
                }
                .buttonStyle(.bordered)
            }
            let idle = model.state == .idle && !model.processing.isProcessing
            let recordings = idle ? model.transcribableRecordings : []
            if !recordings.isEmpty {
                let count = recordings.count
                HStack(spacing: 8) {
                    Text("\(count) not transcribed")
                        .font(.callout)
                    Spacer(minLength: 0)
                    Menu {
                        ForEach(recordings) { item in
                            Button("\(item.title) · \(item.recordedAt.formatted(date: .abbreviated, time: .shortened))") {
                                model.retryTranscription(item)
                            }
                        }
                    } label: {
                        Text(count == 1 ? "Transcribe" : "Transcribe all")
                    } primaryAction: {
                        model.transcribeAllRecordings()
                    }
                    .menuStyle(.button)
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .help(count == 1 ? "Transcribe this recording" : "Transcribe all \(count) recordings, or choose one from the arrow")
                }
            }

            HStack(spacing: 6) {
                Text("Recorded meetings")
                    .font(.callout.weight(.medium))
                if model.historyTotalBytes > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: model.historyTotalBytes, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Disk space used by recorded meetings")
                }
                Spacer()
                if model.searchingHistory {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Searching meetings")
                }
                Button(action: model.openMeetingsFolder) {
                    Image(systemName: "folder").frame(width: 28, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .hoverHighlight(cornerRadius: 6)
                .accessibilityLabel("Open meetings folder")
                .help("Open meetings folder in Finder")
            }

            if model.hasMeetings {
                MeetingSearchField(text: $model.historyQuery, focusRequest: searchFocusRequest,
                                   placeholder: model.allMeetingCount > 1 ? "Search \(model.allMeetingCount) meetings" : "Search meetings")
                    .help("Search meetings (⌘F)")
                    .frame(height: 24)
                    .background {
                        // Invisible target for ⌘F; the search field itself is AppKit.
                        Button("Search meetings") { searchFocusRequest += 1 }
                            .keyboardShortcut("f")
                            .opacity(0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
            }

            Group {
                if model.transcriptionHistory.isEmpty {
                    Text(model.searchingHistory ? "Searching meetings…"
                         : model.historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                         ? "Finished meetings will appear here. Click one to open its transcript."
                         : "No matching meetings.")
                } else {
                    let active = model.processing.isProcessing ? model.processing.folder?.standardizedFileURL.path : nil
                    let queued = Set(model.processing.queuedFolders.lazy.map { $0.standardizedFileURL.path })
                    let canEdit = idle && model.historyError == nil
                    let today = Calendar.current.startOfDay(for: Date())
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(model.transcriptionHistory) { item in
                                historyRow(
                                    item,
                                    isNew: item.folderURL == model.completedFolder
                                        && !model.failedTranscriptionFolders.contains(item.folderURL.standardizedFileURL),
                                    canEdit: canEdit, status: rowStatus(item, active: active, queued: queued),
                                    stops: model.appStops(item), today: today
                                )
                                .frame(height: Self.rowHeight)
                                .overlay(alignment: .top) {
                                    if item.id != model.transcriptionHistory.first?.id {
                                        Divider().padding(.horizontal, Self.hoverInset)
                                    }
                                }
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .scrollIndicators(.automatic)
                    // Gives back the rows' hover inset so titles align with the heading and search field above.
                    .padding(.horizontal, -Self.hoverInset)
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: historyViewportHeight, alignment: .top)
        }
        .task(id: copiedMeetingID) {
            guard copiedMeetingID != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { copiedMeetingID = nil }
        }
    }

    /// Sized from every meeting, not search results, so searching never resizes the menu.
    private var historyViewportHeight: CGFloat? {
        guard model.hasMeetings, model.allMeetingCount > 0 else { return nil }
        return CGFloat(min(model.allMeetingCount, Self.visibleRows)) * Self.rowHeight
    }

    static func rowHelp(_ item: MeetingHistoryItem) -> String {
        let action = item.needsTranscription ? "Open meeting folder" : "Open transcript"
        let size = item.totalBytes > 0 ? " · " + ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file) : ""
        return item.title + "\n" + (item.recoveryError ?? action) + size
    }

    static func dayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return calendar.isDate(day, equalTo: now, toGranularity: .year)
            ? day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            : day.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private func rowStatus(_ item: MeetingHistoryItem, active: String?, queued: Set<String>) -> MeetingRowStatus? {
        guard active != nil || !queued.isEmpty || !model.failedTranscriptionFolders.isEmpty else { return nil }
        let folder = item.folderURL.standardizedFileURL
        if let active, active == folder.path {
            let verb = model.processing.phase == .finalizingRecording ? "Saving"
                : model.processing.isExportingBundle ? "Exporting" : "Transcribing"
            guard let fraction = model.processing.fraction else { return .working(verb) }
            return .working("\(verb) · \(fraction.formatted(.percent.precision(.fractionLength(0))))")
        }
        if !queued.isEmpty, queued.contains(folder.path) { return .queued }
        return model.failedTranscriptionFolders.contains(folder) ? .failed : nil
    }

    /// Progress in another row must not reformat this meeting's dates, file size and VoiceOver text.
    private struct OpenMeetingButton: View, Equatable {
        let item: MeetingHistoryItem
        let isNew: Bool
        let hidesBadge: Bool
        let badge: MeetingRowStatus?
        let heldStops: Int?
        let today: Date

        var body: some View {
            let visibleBadge = hidesBadge ? nil : badge
            Button { MeetingHistorySection.open(item) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .lineLimit(1)
                        if isNew, visibleBadge == nil { MeetingRowStatus.new.help("Just saved") }
                        if let visibleBadge { visibleBadge }
                    }
                    .font(.callout)

                    HStack(spacing: 4) {
                        if let stops = heldStops {
                            // Short on purpose: the row is one line tall. The tooltip holds the full text.
                            Text("Stopped the app \(stops == 2 ? "twice" : "\(stops) times"). Transcribe it alone.")
                        } else {
                            Text(MeetingHistorySection.dayTitle(item.recordedAt, now: today) + ", " + item.recordedAt.formatted(date: .omitted, time: .shortened))
                            // A recording that is still being saved has no duration yet; "0 sec" would read as empty.
                            if item.duration >= 1 {
                                Text("·")
                                Text(Timecode.readable(item.duration))
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(MeetingHistorySection.rowHelp(item) + (heldStops.map { "\n" + AppModel.heldMessage(stops: $0) } ?? ""))
            .accessibilityLabel(item.needsTranscription
                ? "Open \(item.title), \(item.recordedAt.formatted(date: .abbreviated, time: .standard)), in Finder"
                : "Open transcript of \(item.title), \(item.recordedAt.formatted(date: .abbreviated, time: .standard))")
            .accessibilityValue([isNew ? MeetingRowStatus.new.text : nil, badge?.text].compactMap { $0 }.joined(separator: ", "))
        }
    }

    func historyRow(_ item: MeetingHistoryItem, isNew: Bool, canEdit: Bool, status: MeetingRowStatus? = nil,
                    stops: Int = 0, today: Date = Date()) -> some View {
        let isCopied = copiedMeetingID == item.id
        let badge: MeetingRowStatus? = item.recoveryFolder != nil ? .recoveryRequired
            : status ?? (item.needsTranscription ? .notTranscribed : nil)
        // A running, queued or failed job takes precedence over a previous stop.
        let held = stops >= MeetingArtifacts.deathLimit && (status == nil || status == .notTranscribed)
        let showsRecovery = item.recoveryFolder != nil && canEdit
        let showsRetry = badge == .failed && canEdit
        return HStack(spacing: 10) {
            // "Copied" shows for a moment in place of the badge; the Retry buttons stay.
            OpenMeetingButton(item: item, isNew: isNew, hidesBadge: !isCopied && (showsRecovery || showsRetry),
                              badge: isCopied ? .copied : badge, heldStops: held ? stops : nil, today: today).equatable()

            // Beside the row button, not inside its label, so it stays its own control for VoiceOver.
            if showsRecovery {
                Button("Retry recovery") { model.retryTranscriptRecovery(item) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help(item.recoveryError ?? "Restore the previous transcript before transcribing")
                    .accessibilityLabel("Retry transcript recovery for \(item.title)")
            } else if showsRetry {
                Button("Retry") { model.retryTranscription(item) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("Retry transcription for \(item.title)")
                    .help("Transcription failed. Transcribe this recording again.")
            }

            Menu {
                meetingActions(item, canEdit: canEdit)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .hoverHighlight(cornerRadius: 6)
            .accessibilityLabel("More actions for \(item.title)")
            .help("Open, copy, open in an AI app, rename, re-transcribe, export, or move to Trash")
        }
        .padding(.horizontal, Self.hoverInset)
        .frame(minHeight: 42)
        .contentShape(Rectangle())
        .hoverHighlight(cornerRadius: 6)
        .contextMenu {
            meetingActions(item, canEdit: canEdit)
        }
    }

    private static func open(_ item: MeetingHistoryItem) {
        if item.needsTranscription {
            NSWorkspace.shared.open(item.folderURL)
        } else {
            AppModel.openTranscript(in: item.folderURL)
        }
    }

    @ViewBuilder
    private func meetingActions(_ item: MeetingHistoryItem, canEdit: Bool) -> some View {
        Button("Open Transcript") { Self.open(item) }
            .disabled(item.needsTranscription)
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([item.folderURL])
        }
        Divider()
        Button("Copy Transcript") {
            if AppModel.copyTranscriptOrAlert(in: item.folderURL) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { copiedMeetingID = item.id }
                model.accessibilityAnnouncement("Transcript copied.")
            }
        }
        .disabled(item.recoveryFolder != nil || !item.hasTranscript)
        Menu("Open in") {
            ForEach(AssistantHandoff.allCases) { assistant in
                Button(assistant.title) { assistant.openOrAlert(item.folderURL) }
            }
        }
        .disabled(item.recoveryFolder != nil || !item.hasTranscript)
        Button("Rename…") { model.renameMeeting(item) }
            .disabled(!canEdit || item.recoveryFolder != nil)
        Button(item.needsTranscription ? "Transcribe…" : "Re-transcribe…") { retranscribingMeeting = item }
            .disabled(!canEdit || item.recoveryFolder != nil)
        Button("Export bundle…") { model.exportBundle(item) }
            .disabled(!canEdit || item.needsTranscription || item.recoveryFolder != nil)
        Divider()
        Button("Move to Trash", role: .destructive) { model.moveMeetingToTrash(item) }
            .disabled(!canEdit)
    }
}

struct MeetingRowStatus: View, Equatable {
    let text: String
    let tinted: Bool

    static let new = Self(text: "New", tinted: true)
    static let copied = Self(text: "Copied", tinted: true)
    static let queued = Self(text: "Queued", tinted: false)
    static let notTranscribed = Self(text: "Not transcribed", tinted: false)
    static let recoveryRequired = Self(text: "Recovery required", tinted: false)
    static let failed = Self(text: "Failed", tinted: false)
    static func working(_ text: String) -> Self { Self(text: text, tinted: true) }

    var body: some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(tinted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background((tinted ? Color.accentColor : Color.secondary).opacity(0.15), in: Capsule())
    }
}

private struct MeetingSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let placeholder: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.toolTip = "Search titles, transcripts, and calendar attendees (⌘F)"
        field.setAccessibilityLabel("Search all meetings")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.sendsSearchStringImmediately = false
        field.sendsWholeSearchString = false
        field.target = context.coordinator
        field.action = #selector(Coordinator.search(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        let focusChanged = context.coordinator.field.focusRequest != focusRequest
        context.coordinator.field = self
        if focusChanged { field.window?.makeFirstResponder(field) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var field: MeetingSearchField
        init(_ field: MeetingSearchField) { self.field = field }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            control.stringValue = ""
            field.text = ""
            return true
        }

        @objc func search(_ sender: NSSearchField) {
            field.text = sender.stringValue
        }
    }
}
