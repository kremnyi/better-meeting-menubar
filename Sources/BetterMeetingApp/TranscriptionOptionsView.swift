import ServiceManagement
import SwiftUI

struct CaptureOptionsView: View {
    enum Page: String, Identifiable {
        case options = "Options"
        case meetings = "Meetings"
        case advanced = "Transcription"
        case aiApps = "AI apps"
        case appSettings = "App & updates"
        case about = "About"

        var id: Self { self }
    }

    @EnvironmentObject private var model: AppModel
    @State var page: Page = .options
    @State var launchAtLoginStatus: SMAppService.Status?
    @State var launchAtLoginError: String?
    @State private var loginRefresh = 0
    var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if page != .options {
                let parent: Page = page == .about ? .appSettings : .options
                OptionsPageHeader(title: page.rawValue, backTo: parent.rawValue) { page = parent }
            }
            switch page {
            case .meetings:
                MeetingOptionsView(calendar: model.calendar, detectsMeetings: $model.detectsMeetings)
            case .advanced:
                AdvancedTranscriptionView(
                    settings: $model.speechSettings, languages: $model.transcriptionLanguages, hints: $model.transcriptionHints,
                    modelSelectionDisabled: model.modelTransferInProgress
                )
                .disabled(model.processing.isProcessing)
            case .aiApps:
                AIAppsOptionsView(allowed: $model.allowsAIApps, defaults: model.defaults)
            case .about:
                AboutView(version: version)
            case .appSettings:
                appSettings.task(id: loginRefresh) {
                    // Login Items makes a slow round trip. Only this page needs its status.
                    guard launchAtLoginStatus == nil else { return }
                    let status = await Task.detached(priority: .utility) { SMAppService.mainApp.status }.value
                    if !Task.isCancelled { launchAtLoginStatus = status }
                }
            case .options:
                basicOptions
                if let notice = model.settingsLockNotice {
                    Label(notice, systemImage: "lock.fill").wrappingCaption()
                }
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    navigationRow(.meetings, systemImage: "calendar.badge.clock",
                                  help: "Calendars, and when to suggest a recording")
                    navigationRow(.advanced, systemImage: "waveform",
                                  help: "Engine, languages, speaker labels, model, vocabulary, decoding, and downloaded models")
                    navigationRow(.aiApps, systemImage: "sparkles",
                                  help: "Let Claude and Codex search and read your meetings through MCP")
                    navigationRow(.appSettings, systemImage: "gearshape",
                                  help: "Launch at login, menu bar recording time, updates, and the installed version")
                }
                // Hover highlights extend past the content edge while titles stay aligned with the rows above.
                .padding(.horizontal, -6)
                // The rows' own 26-point frames add space, so this evens the gaps around the divider above.
                .padding(.top, -6)
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(16)
        // Fixed so long strings wrap instead of stretching the panel; layout tests pin this width.
        .frame(width: 360, alignment: .leading)
        .onChange(of: model.speechSettings.model) { model.speechModelChanged() }
        .onChange(of: model.speechSettings.parakeetModel) { model.speechModelChanged() }
        .onChange(of: model.speechSettings.engine) { model.speechModelChanged() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            launchAtLoginStatus = nil
            launchAtLoginError = nil
            loginRefresh += 1
        }
    }

    private var appSettings: some View {
        // Section spacing is sized to the page height that the layout tests cap.
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 5) {
                Text("General").font(.headline)
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLoginStatus == .enabled },
                    set: setLaunchAtLogin
                ))
                .disabled(launchAtLoginStatus == nil)
                if launchAtLoginStatus == .requiresApproval || launchAtLoginError != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        if launchAtLoginStatus == .requiresApproval {
                            Text("Allow Better Meeting to open at login in System Settings.")
                        } else if launchAtLoginStatus == .notFound {
                            Text("Open Better Meeting from Applications and try again.")
                        } else {
                            Text("Couldn’t change launch at login. Try again or check Login Items.")
                        }
                        if launchAtLoginStatus != .notFound {
                            Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                                .buttonStyle(.link)
                                .foregroundStyle(.tint)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .toggleCaption()
                    .help(launchAtLoginError ?? "")
                }
                Toggle("Show recording time in the menu bar", isOn: $model.menuBarRecordingTime)
                    .setting(help: "Shows the elapsed time beside the menu bar icon while recording")
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Updates").font(.headline)
                Toggle("Download updates automatically", isOn: $model.automaticUpdateChecks)
                    .setting(help: "Checks GitHub on launch and periodically. Downloads in the background; installs when you restart or quit.")
                Toggle("Include beta releases", isOn: $model.betaUpdates)
                    .setting(help: "Offers beta builds ahead of the next release. Stable releases arrive either way.")
                UpdateOptionsView(updates: model.updates, version: version)
            }
            Divider()
            navigationRow(.about, systemImage: "info.circle", help: "Version, author, links, and license")
                .padding(.horizontal, -6)
        }
        .toggleStyle(.checkbox)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func deviceRow<ID: Hashable>(
        _ title: LocalizedStringKey, selection: Binding<ID>, devices: [(id: ID, name: String)],
        fallback: (id: ID, title: LocalizedStringKey), unavailable: LocalizedStringKey, help: LocalizedStringKey
    ) -> some View {
        GridRow {
            Text(title)
            Picker(title, selection: selection) {
                Text(fallback.title).tag(fallback.id)
                ForEach(devices, id: \.id) { device in
                    Text(device.name).tag(device.id)
                }
                if selection.wrappedValue != fallback.id && !devices.contains(where: { $0.id == selection.wrappedValue }) {
                    Text(unavailable).tag(selection.wrappedValue)
                }
            }
            .gridPicker(title, disabled: model.isCapturing)
            .help(help)
        }
    }

    private func videoPicker<Value: CaseIterable & Hashable>(
        _ title: LocalizedStringKey, selection: Binding<Value>, label: @escaping (Value) -> String
    ) -> some View where Value.AllCases: RandomAccessCollection {
        Section(title) {
            Picker(title, selection: selection) {
                ForEach(Value.allCases, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }

    private var basicOptions: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                Text("Recording").font(.headline).gridCellColumns(2)
            }
            deviceRow("Display", selection: $model.selectedDisplayID, devices: model.displays,
                      fallback: (0, "Main display"), unavailable: "Unavailable display", help: "The entire selected display is recorded")
            deviceRow("Microphone", selection: $model.selectedMicrophoneID, devices: model.microphones,
                      fallback: ("", "System default"), unavailable: "Unavailable microphone", help: "Recorded along with system audio")
            GridRow {
                let videoQualityLabel = model.captureResolution.label + " · \(model.captureQuality.rawValue) fps"
                Text("Video")
                Menu(videoQualityLabel) {
                    videoPicker("Resolution", selection: $model.captureResolution, label: \.label)
                    videoPicker("Frame rate", selection: $model.captureQuality, label: \.label)
                }
                .lineLimit(1)
                .frame(minWidth: 0, maxWidth: .infinity)
                .disabled(model.isCapturing)
                .accessibilityLabel("Video quality")
                .accessibilityValue(videoQualityLabel)
                .help("Resolution limits the video's longest edge without upscaling. Smoother motion uses more storage.")
            }
            GridRow {
                // The label column stays empty, so the checkbox reads as a part of the Video row above it.
                // An empty Text, not Color.clear: an unsized cell lets the Grid shrink to its widest control.
                Text("")
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Shrink video after transcribing", isOn: $model.compressesVideo)
                        .help("When a transcript is saved, the app re-encodes the screen recording in the background with the Mac's hardware video encoder. It runs while you are not recording or transcribing, and replaces the file only after the new one passes every check. Recordings saved earlier are not changed.")
                    Text(model.compressesVideo ? "About 250 MB an hour." : "About 630 MB an hour.")
                        .wrappingCaption().padding(.leading, 18)
                }
            }
            Divider().gridCellUnsizedAxes(.horizontal).padding(.vertical, 2)
            GridRow {
                Text("Files").font(.headline).gridCellColumns(2)
            }
            GridRow {
                Text("Save to")
                destinationButton
            }
            GridRow {
                Text("")
                Toggle("Include screenshots and screen text", isOn: $model.exportAfterRecording)
                    .disabled(model.fileSettingsLocked)
                    .setting(help: "After saving each transcript, export a bundle with screenshots and screen text into an artifacts folder.",
                             caption: "Saves extra files beside the transcript.")
            }
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        launchAtLoginError = nil
        do {
            if enabled && service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        launchAtLoginStatus = service.status
    }

    private var destinationButton: some View {
        Button {
            model.chooseOutputFolder()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")

                Text(model.outputRoot.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Text("Choose…")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .disabled(model.fileSettingsLocked)
        .help(model.outputRoot.path)
        .accessibilityLabel("Save recordings to \(model.outputRoot.path)")
        .accessibilityHint("Choose a different folder")
    }

}

struct TranscriptionLanguagePicker: View {
    @Binding var languages: [String]
    @State private var query = ""
    // Snapshot initial grouping so toggling checkboxes never jumps rows out from under the pointer.
    @State private var initialSelection: [String]

    private static let commonCodes = ["uk", "ru", "en", "de", "fr", "es", "pt"]

    init(languages: Binding<[String]>) {
        _languages = languages
        _initialSelection = State(initialValue: languages.wrappedValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Spoken languages")
                .font(.headline)
            HStack(spacing: 4) {
                TextField("Search languages", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search languages")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverHighlight(cornerRadius: 4)
                    .accessibilityLabel("Clear language search")
                    .help("Clear search")
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let excluded = Set(initialSelection + Self.commonCodes)
                        let selected = initialSelection.compactMap(TranscriptionLanguage.init(rawValue:))
                        let common = Self.commonCodes.compactMap(TranscriptionLanguage.init(rawValue:))
                            .filter { !initialSelection.contains($0.rawValue) }
                        if !selected.isEmpty { section("Selected", selected) }
                        if !common.isEmpty { section("Common", common) }
                        section("All languages", TranscriptionLanguage.allCases.filter { !excluded.contains($0.rawValue) })
                    } else {
                        let results = Self.orderedLanguages(query: query, selected: initialSelection)
                        if results.isEmpty {
                            Text("No matching languages")
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 12)
                        } else {
                            section("Results", results)
                        }
                    }
                }
                .padding(.horizontal, 10)
            }
            Text("At least one language is required. Each selected language adds one transcription pass.")
                .wrappingCaption()
        }
        .padding(14)
        .frame(width: 300, height: 360)
    }

    @ViewBuilder
    private func section(_ title: String, _ choices: [TranscriptionLanguage]) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 8)
            .padding(.bottom, 4)
        ForEach(choices, id: \.rawValue) { language in
            Toggle(language.label, isOn: Binding(
                get: { languages.contains(language.rawValue) },
                set: { _ in languages = Self.toggled(language.rawValue, in: languages) }
            ))
            .toggleStyle(.checkbox)
            .disabled(languages.contains(language.rawValue) && languages.count == 1)
            .padding(.vertical, 5)
        }
    }

    static func toggled(_ rawValue: String, in languages: [String]) -> [String] {
        var result = languages
        if let index = result.firstIndex(of: rawValue) {
            guard result.count > 1 else { return result }
            result.remove(at: index)
        } else {
            result.append(rawValue)
        }
        return result
    }

    static func orderedLanguages(query: String, selected: [String]) -> [TranscriptionLanguage] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedSet = Set(selected)
        let matches = TranscriptionLanguage.allCases.filter { language in
            language.label.localizedStandardContains(trimmed)
                || language.rawValue.localizedStandardContains(trimmed)
        }
        // allCases is already sorted by the localized label.
        return matches.filter { selectedSet.contains($0.rawValue) } + matches.filter { !selectedSet.contains($0.rawValue) }
    }
}

struct RetranscriptionView: View {
    let meeting: MeetingHistoryItem
    @State var languages: [String]
    @State var hints: String
    @State var settings: SpeechSettings
    @State var advancedPresented = false
    let dismiss: () -> Void
    let start: ([String], String, SpeechSettings) -> Void

    var body: some View {
        let action = meeting.needsTranscription ? "Transcribe" : "Re-transcribe"
        let heading = action + " meeting"
        VStack(alignment: .leading, spacing: 14) {
            if advancedPresented {
                OptionsPageHeader(title: CaptureOptionsView.Page.advanced.rawValue, backTo: heading) { advancedPresented = false }
                AdvancedTranscriptionView(
                    settings: $settings, languages: $languages, hints: $hints,
                    caption: "Applies to this transcription only.", showsModelStorage: false
                )
            } else {
                HStack {
                    Text(heading).font(.headline)
                    Spacer()
                    Button("Advanced…", systemImage: "waveform") { advancedPresented = true }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(CaptureOptionsView.Page.advanced.rawValue)
                        .help("Engine, languages, speaker labels, model, vocabulary, and decoding options")
                }
                Text(meeting.title).lineLimit(2)
                Text(summary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(meeting.needsTranscription
                     ? "Creates a transcript from the saved recording. The meeting name stays the same."
                     : "Replaces the saved transcript, including edits, only after processing succeeds. The meeting name stays the same.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button(action) {
                    dismiss()
                    start(languages, hints, settings)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.small)
        .padding(20)
        .frame(width: 360)
    }

    private var summary: String {
        let engine = settings.usesWhisperOptions
            ? "Whisper (" + languageNames(languages) + ")"
            : "Parakeet \(settings.selectedParakeetModel.label)"
        return "Uses \(engine), " + (settings.speakerLabels == true ? "with speaker labels." : "without speaker labels.")
    }
}

struct AdvancedTranscriptionView: View {
    @Binding var settings: SpeechSettings
    @Binding var languages: [String]
    @Binding var hints: String
    var modelSelectionDisabled = false
    var caption = "Applies to future transcriptions."
    var showsModelStorage = true
    @State var decodingExpanded = false

    var body: some View {
        // Hugs the content; only an open Decoding section is capped, so it scrolls instead of running off laptop screens.
        // One ScrollView in both states keeps the disclosure animation and the controls' state when Decoding opens.
        let capped = decodingExpanded && settings.usesWhisperOptions
        ScrollView { advancedContent }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: capped ? (showsModelStorage ? 540 : 420) : .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .controlSize(.small)
    }

    private var advancedContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(caption)
                .wrappingCaption()
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Engine")
                    Picker("Engine", selection: Binding(get: { settings.selectedEngine }, set: { settings.engine = $0 })) {
                        ForEach(TranscriptionEngine.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .gridPicker("Engine", disabled: modelSelectionDisabled)
                }
                GridRow {
                    Text("")
                    Text(settings.selectedEngine.detail).wrappingCaption()
                }
                if settings.usesWhisperOptions {
                    LanguagesRow(languages: $languages)
                    GridRow {
                        Text("Model")
                        Picker("Whisper model", selection: $settings.model) {
                            ForEach(SpeechModel.allCases, id: \.self) { model in
                                Text(model == .turbo ? "\(model.label) (default)" : model.label).tag(model)
                            }
                        }
                        .gridPicker("Whisper model", disabled: modelSelectionDisabled)
                    }
                    GridRow {
                        Text("")
                        Text(settings.model.detail + " Downloads once, then works offline.").wrappingCaption()
                    }
                } else {
                    GridRow {
                        Text("Model")
                        Picker("Parakeet model", selection: Binding(
                            get: { settings.selectedParakeetModel },
                            set: { settings.parakeetModel = $0 }
                        )) {
                            ForEach(ParakeetModel.allCases, id: \.self) { model in
                                Text(model == .ultra ? "\(model.label) (default)" : model.label).tag(model)
                            }
                        }
                        .gridPicker("Parakeet model", disabled: modelSelectionDisabled)
                    }
                    GridRow {
                        Text("")
                        Text(settings.selectedParakeetModel.detail).wrappingCaption()
                    }
                }
                GridRow {
                    HStack(spacing: 2) {
                        Text("Vocabulary")
                        HelpPopover(
                            text: "Vocabulary sets preferred spellings for both engines. Whisper also uses the names as hints while listening.",
                            label: "About vocabulary"
                        )
                    }
                    TextField("GitHub, Jon -> John", text: $hints)
                        .textFieldStyle(.roundedBorder)
                        .help("Separate names with commas. Use Jon -> John to correct every occurrence of Jon.")
                }
                GridRow {
                    Text("")
                    Text("Separate names with commas. Use heard -> correct for a repeated mistake.")
                        .wrappingCaption()
                }
                GridRow {
                    Toggle("Add speaker labels", isOn: Binding(
                        get: { settings.speakerLabels == true },
                        set: { settings.speakerLabels = $0 }
                    ))
                    .setting(help: "Adds speaker numbers. Overlapping voices may show Microphone or System audio. Downloads about 11 MB once. Check labels for mistakes.")
                    .toggleStyle(.checkbox)
                    .gridCellColumns(2)
                }
            }
            if settings.usesWhisperOptions {
                DisclosureGroup("Decoding", isExpanded: $decodingExpanded) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        option("Temperature", value: $settings.temperature, range: 0...1,
                               help: "Higher values allow more varied wording; zero uses greedy decoding.")
                        GridRow {
                            Text("Fallback attempts")
                            Stepper(value: $settings.fallbackCount, in: 0...10) {
                                Text("\(settings.fallbackCount)").monospacedDigit()
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                                .frame(width: 76)
                                .accessibilityLabel("Fallback attempts")
                                .help("Retries when decoding fails the quality thresholds. Zero disables retries.")
                        }
                        option("Temperature increase", value: $settings.fallbackIncrement, range: 0...1,
                               help: "Temperature increase for each retry.")
                        option("No-speech threshold", value: $settings.noSpeechThreshold, range: 0...1,
                               help: "A segment is treated as silence when its no-speech probability exceeds this and its log probability is below the threshold.")
                        option("Log probability threshold", value: $settings.logProbThreshold, range: -5...0,
                               help: "Average token log probability below this triggers a retry, or silence removal when the no-speech threshold is also exceeded.")
                        option("Repetition threshold", value: $settings.compressionRatioThreshold, range: 1...5,
                               help: "Compression ratio above this triggers a retry for repetitive output.")
                    }
                    .padding(.top, 8)
                    HStack {
                        Button("Reset decoding defaults") {
                            settings = SpeechSettings(
                                engine: settings.engine, model: settings.model, speakerLabels: settings.speakerLabels
                            )
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 2)
                }
            }
            if showsModelStorage {
                Divider()
                Text("Models").font(.headline)
                ModelStorageView()
            }
        }
    }

    private func option(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, help: String) -> some View {
        GridRow {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
            Stepper(value: value, in: range, step: 0.1) {
                Text(value.wrappedValue, format: .number.precision(.fractionLength(1)))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(width: 76)
            .accessibilityLabel(title)
            .help(help)
        }
    }
}

private func languageNames(_ codes: [String]) -> String {
    codes.compactMap { TranscriptionLanguage(rawValue: $0)?.label }.joined(separator: ", ")
}

private struct LanguagesRow: View {
    @Binding var languages: [String]
    @State private var pickerPresented = false

    var body: some View {
        let names = languageNames(languages)
        GridRow {
            Text("Languages")
            Button {
                pickerPresented = true
            } label: {
                Text(names)
                    .lineLimit(1)
                    .padding(.trailing, 14) // Clears the chevron drawn over the button's end.
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 7)
                    .allowsHitTesting(false)
            }
            .accessibilityLabel("Spoken languages")
            .accessibilityValue(names)
            .help(names + ". One transcription pass per language; at least one is required.")
            .popover(isPresented: $pickerPresented, arrowEdge: .bottom) {
                TranscriptionLanguagePicker(languages: $languages)
            }
        }
    }
}

/// A visible ? beside advanced controls; `.help()` tooltips alone stay hidden until hover.
private struct HelpPopover: View {
    let text: String
    let label: String
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 4)
        .accessibilityLabel(label)
        .help(label)
        .popover(isPresented: $showing) {
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: 260)
                .padding(12)
        }
    }
}

private struct OptionsPageHeader: View {
    let title: String
    let backTo: String
    let back: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: back) {
                Image(systemName: "chevron.left")
                    .font(.callout.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .hoverHighlight(cornerRadius: 6)
            .accessibilityLabel("Back to \(backTo)")
            .help("Back to \(backTo)")
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
        }
        // The chevron's ink, not its 28-point hit area, lines up with the content edge below.
        .padding(.leading, -10)
    }
}

private extension CaptureOptionsView {
    func navigationRow(_ destination: Page, systemImage: String, help: String) -> some View {
        Button { page = destination } label: {
            HStack(spacing: 8) {
                Label {
                    Text(destination == .about ? "About Better Meeting" : destination.rawValue)
                } icon: {
                    Image(systemName: systemImage)
                        .frame(width: 18)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .help(help)
    }
}
