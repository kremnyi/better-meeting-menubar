import XCTest
@testable import BetterMeetingApp

final class SpeechSettingsTests: XCTestCase {
    func testModelAndDecodingChangesInvalidatePasses() async throws {
        let folder = temporaryRoot()
        let audio = folder.appendingPathComponent("audio.m4a")
        try Data([1]).write(to: audio)
        var settings = SpeechSettings()
        for index in 0..<5 {
            if index == 1 { settings.speakerLabels = true }
            if index == 2 { settings.engine = .parakeet }
            if index == 3 { settings.model = .small }
            if index == 4 { settings.temperature = 0.3; settings.fallbackCount = 2 }
            var ran = false
            _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["en"], settings: settings, progressHandler: { _ in }) { options, _ in
                ran = true
                XCTAssertEqual(options.temperature, settings.temperature)
                XCTAssertEqual(options.temperatureFallbackCount, settings.fallbackCount)
                return []
            }
            XCTAssertEqual(ran, ![1, 2].contains(index), "Speaker labels and the engine do not change Whisper passes")
        }
    }

    func testActualModelSwitching() async throws {
        guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_MODEL_SWITCH_CHECK"] else {
            throw XCTSkip("Set BETTER_MEETING_MODEL_SWITCH_CHECK to disposable English audio to check all three models")
        }
        let cache = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/model-check")
        let transcriber = LocalTranscriber(downloadBase: cache)
        let audio = URL(fileURLWithPath: path)
        for model in SpeechModel.allCases + [.small] {
            var settings = SpeechSettings(engine: .whisper)
            settings.model = model
            settings.fallbackCount = 0
            let segments = try await transcriber.transcribe(
                audioURL: audio, audio: MeetingAudio(url: audio), languages: ["en"], hints: "Anna, pricing, release", settings: settings, audioReady: nil
            ) { _ in }
            let text = segments.map(\.text).joined(separator: " ").lowercased()
            XCTAssertTrue(text.contains("pricing"), "\(model.label): \(text)")
            XCTAssertTrue(segments.allSatisfy { $0.language == "en" && $0.end > $0.start })
            XCTAssertNotNil(LocalTranscriber.cachedModelFolder(in: cache, model: model))
        }
    }

    func testSettingsWithoutEngineUseParakeetButSavedMeetingsKeepWhisper() throws {
        let legacy = """
        {"model":"openai_whisper-small","temperature":0,"fallbackCount":5,"fallbackIncrement":0.2,
         "noSpeechThreshold":0.6,"logProbThreshold":-1,"compressionRatioThreshold":2.4,"speakerLabels":true}
        """
        let settings = try JSONDecoder().decode(SpeechSettings.self, from: Data(legacy.utf8))
        XCTAssertNil(settings.engine)
        XCTAssertEqual(settings.selectedEngine, .parakeet)
        XCTAssertEqual(settings.model, .small)
        XCTAssertEqual(settings.withResolvedEngine.engine, .parakeet, "New meetings record the engine that ran")
        let folder = temporaryRoot()
        try MeetingArtifacts.writeMetadata(title: "Old", recordedAt: Date(), duration: 60, speechSettings: settings, to: folder)
        XCTAssertEqual(MeetingArtifacts.speechSettings(in: folder, preferences: SpeechSettings())?.engine, .whisper,
                       "Meetings saved without an engine were transcribed by Whisper")
        // A Parakeet meeting that 0.4.9b9 or earlier saved holds every setting, with the Whisper model selected at that time.
        let earlier = """
        {"title":"Earlier","recordedAt":"2026-11-10T09:00:00Z","duration":60,"transcriptionComplete":true,"titleWasProvided":true,
         "speechSettings":{"engine":"parakeet","model":"openai_whisper-large-v3-v20240930","temperature":0,"fallbackCount":5,
         "fallbackIncrement":0.2,"noSpeechThreshold":0.6,"logProbThreshold":-1,"compressionRatioThreshold":2.4,"speakerLabels":false}}
        """
        try Data(earlier.utf8).write(to: folder.appendingPathComponent("metadata.json"))
        XCTAssertEqual(MeetingArtifacts.speechSettings(in: folder, preferences: SpeechSettings()),
                       SpeechSettings(engine: .parakeet, speakerLabels: false),
                       "A Parakeet meeting saved with every setting still reads as Parakeet")
    }

    @MainActor
    func testSavedLanguagesParakeetLacksKeepWhisper() throws {
        let (defaults, _) = try temporaryDefaults("SpeechSettingsLanguages")
        defaults.set(["ja", "en"], forKey: "transcriptionLanguages")
        XCTAssertEqual(makeModel(defaults).speechSettings.engine, .whisper)
        defaults.removeObject(forKey: "speechSettings")
        defaults.set(["uk", "ru", "en"], forKey: "transcriptionLanguages")
        XCTAssertEqual(makeModel(defaults).speechSettings.selectedEngine, .parakeet)
    }

    func testLanguagePickerPrioritizesSelectedResultsAndKeepsOneLanguage() {
        XCTAssertEqual(TranscriptionLanguagePicker.toggled("en", in: ["en"]), ["en"])
        XCTAssertEqual(TranscriptionLanguagePicker.toggled("en", in: ["en", "uk"]), ["uk"])
        XCTAssertEqual(TranscriptionLanguagePicker.toggled("fr", in: ["en", "uk"]), ["en", "uk", "fr"])

        let results = TranscriptionLanguagePicker.orderedLanguages(query: "ru", selected: ["en", "ru"])
        XCTAssertEqual(results.first?.rawValue, "ru")
    }

    @MainActor
    func testSettingsPersistWithDefaultsAndMeeting() throws {
        let (defaults, root) = try temporaryDefaults("SpeechSettings")
        let model = makeModel(defaults)
        XCTAssertEqual(model.speechSettings.model, .turbo)
        XCTAssertEqual(model.speechSettings.selectedEngine, .parakeet)
        XCTAssertEqual(model.speechSettings.speakerLabels, true, "Speaker labels are on by default")
        model.speechSettings.speakerLabels = false
        model.speechSettings.engine = .parakeet
        model.speechSettings.model = .large
        model.speechSettings.noSpeechThreshold = 0.7
        XCTAssertEqual(makeModel(defaults).speechSettings, model.speechSettings, "Turning labels off is kept")
        let saved = defaults.data(forKey: "speechSettings")
        // Preferences saved before labels defaulted on carry no choice, so they turn on.
        defaults.set(try JSONEncoder().encode(SpeechSettings()), forKey: "speechSettings")
        XCTAssertEqual(makeModel(defaults).speechSettings.speakerLabels, true)
        defaults.set(saved, forKey: "speechSettings")
        let date = Date()
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Options", recordedAt: date)
        XCTAssertNil(MeetingArtifacts.speechSettings(in: folder, preferences: model.speechSettings))
        try MeetingArtifacts.write(title: "Options", recordedAt: date, duration: 1, segments: [], speechSettings: model.speechSettings, to: folder)
        // Parakeet uses no Whisper setting, so its meeting names the Parakeet model and holds no Whisper model or decoding option.
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("metadata.json"))) as? [String: Any])
        let recorded = try XCTUnwrap(metadata["speechSettings"] as? [String: Any])
        XCTAssertEqual(recorded["engine"] as? String, "parakeet")
        XCTAssertEqual(recorded["model"] as? String, "parakeet-ultra")
        XCTAssertEqual(recorded["speakerLabels"] as? Bool, false)
        XCTAssertEqual(Set(recorded.keys), ["engine", "model", "speakerLabels"], "A Parakeet meeting must not hold Whisper settings")
        // The Re-transcribe page starts from these settings. The Whisper options come from Options, because the meeting holds none.
        let preferences = SpeechSettings(model: .small, noSpeechThreshold: 0.5, speakerLabels: true)
        XCTAssertEqual(MeetingArtifacts.speechSettings(in: folder, preferences: preferences),
                       SpeechSettings(engine: .parakeet, parakeetModel: .ultra, model: .small, noSpeechThreshold: 0.5, speakerLabels: false),
                       "A Parakeet meeting keeps its engine, Parakeet model, and speaker-label choice and takes the Whisper options from Options")
        // Meetings recorded earlier with Parakeet v3 still restore v3.
        let legacyParakeet = """
        {"title":"Legacy","recordedAt":"2026-11-10T09:00:00Z","duration":60,"transcriptionComplete":true,"titleWasProvided":true,
         "speechSettings":{"engine":"parakeet","model":"parakeet-tdt-0.6b-v3","speakerLabels":true}}
        """
        let legacyFolder = try MeetingArtifacts.createDirectory(in: root, title: "LegacyV3", recordedAt: date)
        try Data(legacyParakeet.utf8).write(to: legacyFolder.appendingPathComponent("metadata.json"))
        XCTAssertEqual(MeetingArtifacts.speechSettings(in: legacyFolder, preferences: preferences)?.parakeetModel, .v3)
        let meeting = try XCTUnwrap(MeetingLibrary().meetings(in: root).first)
        var changed = model.speechSettings
        changed.engine = .whisper
        changed.model = .turbo
        try MeetingArtifacts.replaceTranscript(for: meeting, duration: 1, segments: [], speechSettings: changed)
        XCTAssertEqual(MeetingArtifacts.speechSettings(in: folder, preferences: preferences), changed, "A Whisper meeting keeps every setting")
        changed.temperature = .nan
        XCTAssertThrowsError(try changed.validate())
        changed.temperature = .infinity
        XCTAssertThrowsError(try changed.validate())
        changed.temperature = 0
        changed.fallbackCount = -1
        XCTAssertThrowsError(try changed.validate())
    }
}
