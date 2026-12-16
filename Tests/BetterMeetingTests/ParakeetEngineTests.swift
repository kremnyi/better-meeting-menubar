import FluidAudio
import XCTest
@testable import BetterMeetingApp

final class ParakeetEngineTests: XCTestCase {
    func testMalformedVocabularyIsNotReadyAndRepairKeepsModels() async throws {
        let root = temporaryRoot("ParakeetVocabulary")
        for model in ParakeetModel.allCases {
            let folder = root.appendingPathComponent("models/\(model.rawValue)")
            let fm = FileManager.default
            for name in ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc"] {
                try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            let vocabulary = folder.appendingPathComponent("parakeet_vocab.json")
            let valid = Data("{\"0\":\"<blank>\",\"1\":\"hello\"}".utf8)
            try valid.write(to: vocabulary)
            XCTAssertTrue(AsrModels.modelsExist(at: folder, version: model.asrVersion), "Fixture must reach the vocabulary check")
            XCTAssertTrue(LocalTranscriber.cachedParakeetModels(in: root, model: model))
            let transcriber = LocalTranscriber(downloadBase: root)
            try await transcriber.repairParakeetVocabulary(model: model)
            XCTAssertEqual(try Data(contentsOf: vocabulary), valid)
            for invalid in ["{broken", "{}", "{\"word\":\"hello\"}"] {
                try Data(invalid.utf8).write(to: vocabulary)
                XCTAssertFalse(LocalTranscriber.cachedParakeetModels(in: root, model: model))
                let cancelled = Task {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await transcriber.repairParakeetVocabulary(model: model)
                }
                if case .success = await cancelled.result { XCTFail("Cancellation must stop repair") }
                XCTAssertTrue(fm.fileExists(atPath: vocabulary.path), "Cancellation must preserve every cached file")
                try await transcriber.repairParakeetVocabulary(model: model)
                XCTAssertFalse(fm.fileExists(atPath: vocabulary.path), "The next download must fetch a fresh vocabulary")
                XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("Encoder.mlmodelc").path),
                              "Repair must keep the large model files")
            }
        }
    }

    func testTooShortAudioGivesAnEmptyTranscriptWithoutTheModel() async throws {
        let root = temporaryRoot("ParakeetShortAudio")
        // A folder where the vocabulary belongs makes any model access fail at once instead of downloading.
        for model in ParakeetModel.allCases {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("models/\(model.rawValue)/parakeet_vocab.json"), withIntermediateDirectories: true
            )
        }
        let transcriber = LocalTranscriber(downloadBase: root)
        // A recording stopped at once: no samples, or 0.1 s, which FluidAudio rejects as invalid audio.
        for samples in [[Float](), [Float](repeating: 0, count: 1_600)] {
            let audio = MeetingAudio(url: root.appendingPathComponent("audio.m4a")) { _ in samples }
            let segments = try await transcriber.transcribe(
                audioURL: audio.url, audio: audio, languages: ["en"], hints: "", settings: SpeechSettings(engine: .parakeet),
                audioReady: nil, progressHandler: { _ in }
            )
            XCTAssertEqual(segments, [])
        }
    }

    func testSegmentsSplitOnSentencesAndPauses() throws {
        let timings = [
            TokenTiming(token: "Hello", tokenId: 1, startTime: 0, endTime: 0.5, confidence: 0),
            TokenTiming(token: " world", tokenId: 2, startTime: 0.5, endTime: 1.0, confidence: 0),
            TokenTiming(token: ".", tokenId: 3, startTime: 1.0, endTime: 1.1, confidence: 0),
            TokenTiming(token: " Next", tokenId: 4, startTime: 3.0, endTime: 3.4, confidence: 0),
            TokenTiming(token: " sentence", tokenId: 5, startTime: 3.4, endTime: 3.9, confidence: 0),
        ]
        let result = ASRResult(
            text: "Hello world. Next sentence", confidence: 1, duration: 4, processingTime: 1, tokenTimings: timings
        )
        let segments = LocalTranscriber.segments(from: result)
        XCTAssertEqual(segments.map(\.text), ["Hello world.", "Next sentence"])
        XCTAssertEqual(segments[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(segments[1].start, 3.0, accuracy: 0.001)

        // A quiet ending must not split earlier speech at every pause.
        let windows = SpeechWindows([Float](repeating: 0, count: 1600))
        let sections = windows.sections([0..<640, 640..<960, 960..<1600], quiet: [1100..<1500])
        XCTAssertEqual(sections.map(\.range), [0..<960, 960..<1600])
        XCTAssertEqual(sections.map(\.boost), [false, true])
    }

    func testSegmentsCapLongUnpunctuatedRuns() throws {
        let timings = (0..<90).map { index in
            TokenTiming(
                token: " word\(index)", tokenId: index,
                startTime: Double(index) * 0.5, endTime: Double(index) * 0.5 + 0.4, confidence: 0
            )
        }
        let result = ASRResult(text: "words", confidence: 1, duration: 45, processingTime: 1, tokenTimings: timings)
        let segments = LocalTranscriber.segments(from: result)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments.map { $0.text.split(separator: " ").count }, [40, 40, 10])
    }

    func testParakeetLanguageTagsScriptAndWords() throws {
        XCTAssertEqual(ParakeetLanguage.tag("Привіт, як справи?"), "uk")
        XCTAssertEqual(ParakeetLanguage.tag("Що це таке"), "uk")
        XCTAssertEqual(ParakeetLanguage.tag("Привет, как дела?"), "ru")
        XCTAssertEqual(ParakeetLanguage.tag("Что это такое"), "ru")
        // "ъ" is common in Bulgarian, so it must not make a Bulgarian line Russian.
        XCTAssertNil(ParakeetLanguage.tag("Събранието в България започва утре"))
        XCTAssertEqual(ParakeetLanguage.tag("We should ship this today"), "en")
        XCTAssertNil(ParakeetLanguage.tag("Ок"))
        XCTAssertNil(ParakeetLanguage.tag("Так"))
        XCTAssertNil(ParakeetLanguage.tag("Hallo zusammen"))
        XCTAssertEqual(ParakeetLanguage.tag("So the API is down again"), "en")
        // "was", "to", "is" and "on" are English words too; these lines must not be tagged English.
        XCTAssertNil(ParakeetLanguage.tag("Was machen wir heute?"))
        XCTAssertNil(ParakeetLanguage.tag("To jest dobry plan i termin"))
        XCTAssertNil(ParakeetLanguage.tag("Het is goed, we gaan door"))
        XCTAssertNil(ParakeetLanguage.tag("On va voir demain"))
        XCTAssertEqual(ParakeetLanguage.tagging([
            TranscriptSegment(start: 0, end: 1, text: "Що це таке", language: nil),
            TranscriptSegment(start: 1, end: 2, text: "We should ship this today", language: nil),
        ]).map(\.language), ["uk", "en"])
    }

    func testSegmentsFallBackToWholeTextWithoutTimings() throws {
        let result = ASRResult(text: "  One line  ", confidence: 1, duration: 12, processingTime: 1)
        XCTAssertEqual(LocalTranscriber.segments(from: result).map(\.text), ["One line"])
        let empty = ASRResult(text: " ", confidence: 1, duration: 0, processingTime: 0)
        XCTAssertTrue(LocalTranscriber.segments(from: empty).isEmpty)
        let spaced = ASRResult(text: "Ready ?", confidence: 1, duration: 2, processingTime: 0.1, tokenTimings: [
            TokenTiming(token: "Ready", tokenId: 1, startTime: 0, endTime: 0.5, confidence: 1),
            TokenTiming(token: " ?", tokenId: 2, startTime: 0.5, endTime: 0.6, confidence: 1),
            TokenTiming(token: " Yes", tokenId: 3, startTime: 0.7, endTime: 1.0, confidence: 1),
            TokenTiming(token: " !", tokenId: 4, startTime: 1.0, endTime: 1.1, confidence: 1),
        ])
        XCTAssertEqual(LocalTranscriber.segments(from: spaced).map(\.text), ["Ready?", "Yes!"])
    }

    func testParakeetLanguageSwitchDetectsEuropeanLanguages() {
        let germanEnglish = [
            TranscriptSegment(start: 0, end: 3, text: "Wir besprechen heute den neuen Zeitplan für das Projekt.", language: nil),
            TranscriptSegment(start: 3.5, end: 6, text: "We should ship the release candidate before Friday.", language: nil),
        ]
        XCTAssertTrue(ParakeetLanguage.containsSwitch(in: germanEnglish))
        let greekEnglish = [
            TranscriptSegment(start: 0, end: 3, text: "Καλημέρα, ας ξεκινήσουμε τη συνάντηση.", language: nil),
            TranscriptSegment(start: 3.5, end: 6, text: "Let us review the numbers now.", language: nil),
        ]
        XCTAssertTrue(ParakeetLanguage.containsSwitch(in: greekEnglish))
        let englishOnly = [
            TranscriptSegment(start: 0, end: 3, text: "We should ship the release candidate before Friday.", language: nil),
            TranscriptSegment(start: 3.5, end: 6, text: "Let us review the numbers now.", language: nil),
        ]
        XCTAssertFalse(ParakeetLanguage.containsSwitch(in: englishOnly))
        // NaturalLanguage cannot tell Slovenian and labels these lines Czech or Croatian.
        let slovenian = ["Dobro, potem lahko začnemo sestanek.", "Mislim, da je načrt dober.", "Hvala vsem za udeležbo danes."]
            .enumerated().map { TranscriptSegment(start: Double($0.offset * 3), end: Double($0.offset * 3 + 2), text: $0.element, language: nil) }
        XCTAssertFalse(ParakeetLanguage.containsSwitch(in: slovenian), "Czech and Croatian guesses for Slovenian are one language")
        func segments(_ texts: String...) -> [TranscriptSegment] {
            texts.enumerated().map { TranscriptSegment(start: Double($0.offset * 3), end: Double($0.offset * 3 + 2), text: $0.element, language: nil) }
        }
        let german = "Wir besprechen heute den neuen Zeitplan für das Projekt."
        XCTAssertTrue(ParakeetLanguage.containsSwitch(in: segments(german, "Aujourd'hui nous parlons du nouveau calendrier du projet.")))
        XCTAssertTrue(ParakeetLanguage.containsSwitch(in: segments("Dzisiaj omówimy nowy harmonogram projektu.", german)))
        // Lithuanian reads as Polish and Slovak, Estonian as Finnish, Dutch and Hungarian.
        XCTAssertFalse(ParakeetLanguage.containsSwitch(in: segments(
            "Šiandien aptarsime naują projekto grafiką.", "Ačiū visiems, kad šiandien atėjote.", "Rytoj turime išsiųsti ataskaitą klientui.")))
        XCTAssertFalse(ParakeetLanguage.containsSwitch(in: segments("Täna arutame uue projekti ajakava.", "Meil on tootmises serveriga probleem.",
                                                                     "Ma arvan, et peame kõigepealt kliendiga andmed üle kontrollima.")))
    }

    /// The Whisper chunker cuts at the longest pause. Room noise in a pause must stay below the VAD
    /// threshold, or every long stretch is cut at 30 s, inside a word.
    func testVADThresholdSitsAboveTheRoomFloor() {
        let rate = 16_000
        var state: UInt64 = 7
        func noise(_ rms: Float) -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * rms * Float(3).squareRoot()
        }
        // 40 s of 3 s speech (RMS 0.04) and 1 s pauses over room noise (RMS 0.01).
        let room = (0..<(rate * 40)).map { i -> Float in
            let speech = (i / rate) % 4 < 3 ? 0.04 * Float(2).squareRoot() * sin(2 * .pi * 220 * Float(i) / Float(rate)) : 0
            return speech + noise(0.01)
        }
        let threshold = SpeechWindows(room).vadThreshold
        XCTAssertGreaterThan(threshold, 0.01, "Room noise in a pause must count as silence")
        XCTAssertLessThan(threshold, 0.04, "Speech must count as voice")
        XCTAssertEqual(SpeechWindows([Float](repeating: 0, count: rate * 2) + room).vadThreshold, threshold, accuracy: 0.002,
                       "Digital silence before the call must not hide the room floor")
        // Leveling lifts short pauses next to speech to RMS 0.006; a long pause keeps the 0.0003 floor.
        let leveled = (0..<(rate * 40)).map { i -> Float in
            let second = i / rate, tenth = i * 10 / rate % 10
            if second % 20 == 0 { return noise(0.0003) }
            return tenth < 2 ? noise(0.006) : 0.04 * Float(2).squareRoot() * sin(2 * .pi * 220 * Float(i) / Float(rate))
        }
        XCTAssertGreaterThan(SpeechWindows(leveled).vadThreshold, 0.006, "A lifted pause between phrases must count as silence")
        let quietRoom = (0..<(rate * 10)).map { _ in noise(0.0005) }
        XCTAssertEqual(SpeechWindows(quietRoom).vadThreshold, 0.002, "A quiet room keeps the lowest threshold")
        XCTAssertEqual(SpeechWindows([Float](repeating: 0, count: rate)).vadThreshold, 0.002)

        let windows = SpeechWindows([Float](repeating: 0, count: rate) + quietRoom)
        XCTAssertFalse(windows.hasSound(from: 0, to: rate), "Digital silence has no sound")
        XCTAssertFalse(windows.hasSound(from: rate, to: 2 * rate), "Room tone below -50 dBFS has no sound")
        XCTAssertTrue(SpeechWindows(room).hasSound(from: 0, to: rate))
    }

    func testSpeechWindowsLevelsContinuousQuietSpeechAndFindsPausesInNoise() {
        let rate = 16_000
        // 1 s silence + 4 s continuous quiet 440 Hz tone (RMS ~0.002) + 1 s silence.
        var quietSpeech = [Float](repeating: 0, count: rate * 6)
        for i in rate..<(rate * 5) {
            quietSpeech[i] = 0.003 * sin(2 * .pi * 440 * Float(i) / Float(rate))
        }
        let (leveled, quiet) = SpeechWindows(quietSpeech).leveled(window: 3 * rate)
        XCTAssertFalse(quiet.isEmpty, "A 4-second quiet turn must be marked for boosting")
        // Verify the middle of continuous quiet speech (t = 3.0s) stayed boosted, not ducked back to 1.0.
        let middleEnergy = leveled.energy[145..<155].reduce(0, +) / 10
        XCTAssertGreaterThan(middleEnergy.squareRoot(), 0.025, "Continuous quiet speech must keep its gain in the middle")
        XCTAssertLessThanOrEqual(leveled.samples.map(abs).max() ?? 0, 0.95, "Leveling must never clip")

        // Steady noise must never be boosted.
        var state: UInt64 = 123
        let steadyNoise = (0..<(rate * 6)).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * 0.002
        }
        let (noiseResult, noiseQuiet) = SpeechWindows(steadyNoise).leveled(window: 3 * rate)
        XCTAssertTrue(noiseQuiet.isEmpty)
        XCTAssertEqual(noiseResult.samples, steadyNoise, "Steady background noise must remain untouched")

        // Elevated room noise floor (-44 dBFS, amp ~0.009) with loud speech (amp 0.3) and a 1 s pause at t = 6..7 s.
        var noisyRoom = (0..<(rate * 13)).map { i -> Float in
            let hum = 0.006 * sin(2 * .pi * 120 * Float(i) / Float(rate))
            let inPause = i >= rate * 6 && i < rate * 7
            return inPause ? hum : hum + 0.3 * sin(2 * .pi * 440 * Float(i) / Float(rate))
        }
        let ranges = SpeechWindows(noisyRoom).ranges(minimumSeconds: 5, pauseFrames: 25)
        XCTAssertEqual(ranges.count, 2, "Adaptive pause detection must find pauses above -50 dBFS room tone")
        noisyRoom.removeAll()
    }

    func testAcousticVocabularyTermsAndReplacementGuards() {
        let vocab = TranscriptVocabulary("Supabase, AI, Привіт, Superbase -> Supabase, ClickHouse")
        let termsByText = Dictionary(uniqueKeysWithValues: vocab.acousticTerms.map { ($0.text, $0) })
        XCTAssertNotNil(termsByText["Supabase"])
        XCTAssertEqual(termsByText["Supabase"]?.aliases, ["Superbase"])
        XCTAssertNotNil(termsByText["ClickHouse"])
        XCTAssertNil(termsByText["AI"], "Short < 4 letter terms must not enter acoustic rescoring")
        XCTAssertNil(termsByText["Привіт"], "Non-Latin terms must not enter English CTC rescoring")

        let baseWords: [ParakeetWordTiming] = [
            .init(word: "Migrated", startTime: 0.0, endTime: 0.5),
            .init(word: "to", startTime: 0.5, endTime: 0.7),
            .init(word: "Superbase,", startTime: 0.7, endTime: 1.3),
            .init(word: "through", startTime: 1.3, endTime: 1.6),
            .init(word: "Revenue", startTime: 1.6, endTime: 2.0),
            .init(word: "Cat,", startTime: 2.0, endTime: 2.4),
            .init(word: "and", startTime: 2.4, endTime: 2.6),
            .init(word: "Clickhouse.", startTime: 2.6, endTime: 3.2),
        ]
        func makeCandidate(
            id: Int, range: Range<Int>, base: String, canonical: String
        ) -> VocabularyRescorer.CandidateEvidence {
            VocabularyRescorer.CandidateEvidence(
                candidateID: id,
                origin: range.count > 1 ? .termCentricMultiWord : .termCentricSingleWord,
                basePhrase: base, canonicalTerm: canonical,
                matchedAlias: nil, similarity: 0.8, rawVocabularyCTCScore: -6.5, rawOriginalCTCScore: -6.8,
                effectiveBoost: 2.0, wordRange: range, tokenRange: nil, baseTextUTF8Range: nil,
                startTime: baseWords[range.lowerBound].startTime,
                endTime: baseWords[range.upperBound - 1].endTime,
                comparisonPassed: true, legacyOutcome: .applied, reason: "test"
            )
        }
        let candidates = [
            makeCandidate(id: 0, range: 2..<3, base: "Superbase,", canonical: "Supabase"),
            makeCandidate(id: 1, range: 4..<6, base: "Revenue Cat,", canonical: "RevenueCat"),
            // Must be rejected: multi-word span tries to swallow leading function word "and".
            makeCandidate(id: 2, range: 6..<8, base: "and Clickhouse.", canonical: "ClickHouse"),
            // Must be rejected: 3-word span for a 1-word canonical term starting with "through".
            makeCandidate(id: 3, range: 3..<6, base: "through Revenue Cat,", canonical: "RevenueCat"),
        ]
        let rescored = TranscriptVocabulary.applyAcousticReplacements(
            candidates, baseWordCount: baseWords.count, to: baseWords
        )
        XCTAssertEqual(rescored.map(\.word), ["Migrated", "to", "Supabase,", "through", "RevenueCat,", "and", "Clickhouse."])
        XCTAssertEqual(rescored[2].startTime, 0.7, accuracy: 0.001)
        XCTAssertEqual(rescored[2].endTime, 1.3, accuracy: 0.001)
        XCTAssertEqual(rescored[4].startTime, 1.6, accuracy: 0.001)
        XCTAssertEqual(rescored[4].endTime, 2.4, accuracy: 0.001)

        // Mismatched word count returns input unchanged.
        XCTAssertEqual(
            TranscriptVocabulary.applyAcousticReplacements(candidates, baseWordCount: 99, to: baseWords).map(\.word),
            baseWords.map(\.word)
        )

        // Literal vocabulary rewrites clear stale transient words while untouched segments keep them.
        let timed = [TimedWord(word: "Clickhouse", start: 0, end: 1)]
        let untouched = [TimedWord(word: "Hello", start: 1, end: 2)]
        let applied = vocab.apply(to: [
            TranscriptSegment(start: 0, end: 1, text: "Clickhouse", language: "en", words: timed),
            TranscriptSegment(start: 1, end: 2, text: "Hello", language: "en", words: untouched),
        ])
        XCTAssertEqual(applied[0].text, "ClickHouse")
        XCTAssertNil(applied[0].words)
        XCTAssertEqual(applied[1].words, untouched)
    }

    func testActiveSpansSkipsDeadSilenceWhileKeepingContinuousAndQuietSpeech() {
        let rate = 16_000
        // All-silence yields no active spans (Parakeet skips decoding completely).
        XCTAssertTrue(SpeechWindows([Float](repeating: 0, count: rate * 10)).activeSpans().isEmpty)

        // Normal speech with a 1.5 s pause stays one continuous span to preserve rolling context.
        var continuous = [Float](repeating: 0, count: rate * 8)
        for i in 0..<(rate * 3) { continuous[i] = 0.08 * sin(2 * .pi * 220 * Float(i) / Float(rate)) }
        for i in (rate * 4 + rate / 2)..<(rate * 8) { continuous[i] = 0.08 * sin(2 * .pi * 220 * Float(i) / Float(rate)) }
        let single = SpeechWindows(continuous).activeSpans()
        XCTAssertEqual(single, [0..<continuous.count])

        // 2 s speech + 10 s dead silence + 2 s speech skips the silent middle while keeping 0.5 s padding.
        var sparse = [Float](repeating: 0, count: rate * 14)
        for i in 0..<(rate * 2) { sparse[i] = 0.08 * sin(2 * .pi * 220 * Float(i) / Float(rate)) }
        for i in (rate * 12)..<(rate * 14) { sparse[i] = 0.08 * sin(2 * .pi * 220 * Float(i) / Float(rate)) }
        let spans = SpeechWindows(sparse).activeSpans()
        XCTAssertEqual(spans.count, 2)
        XCTAssertLessThan(spans[0].upperBound, rate * 3)
        XCTAssertGreaterThan(spans[1].lowerBound, rate * 11)

        // Quiet -35 dBFS speech lifted by leveled() is preserved inside activeSpans(raw:).
        var quiet = [Float](repeating: 0, count: rate * 10)
        for i in (rate * 3)..<(rate * 7) { quiet[i] = 0.002 * sin(2 * .pi * 300 * Float(i) / Float(rate)) }
        let rawQuiet = SpeechWindows(quiet)
        let (leveled, _) = rawQuiet.leveled(window: 3 * rate)
        let quietSpans = leveled.activeSpans(raw: rawQuiet)
        XCTAssertEqual(quietSpans.count, 1)
        XCTAssertLessThanOrEqual(quietSpans[0].lowerBound, rate * 3)
        XCTAssertGreaterThanOrEqual(quietSpans[0].upperBound, rate * 7)
    }

    func testEchoCancellationSpansKeepQuietSpeechAndSkipRoomTone() {
        let rate = 16_000
        // Steady -86 dBFS room tone with 6 s of -66 dBFS speech: every speech frame is under the raw gate.
        var mic = (0..<(rate * 20)).map { 7e-5 * sin(2 * .pi * 50 * Float($0) / Float(rate)) }
        for i in (rate * 7)..<(rate * 13) { mic[i] += 7e-4 * sin(2 * .pi * 300 * Float(i) / Float(rate)) }
        let input = SpeechWindows(mic)
        XCTAssertTrue(input.activeSpans(energyThreshold: 1e-6, minimumSilenceSeconds: 5, padSeconds: 0.5).isEmpty)
        let spans = input.echoCancellationSpans()
        XCTAssertEqual(spans.count, 1)
        XCTAssertLessThanOrEqual(spans[0].lowerBound, rate * 7)
        XCTAssertGreaterThanOrEqual(spans[0].upperBound, rate * 13)
        XCTAssertGreaterThan(spans[0].lowerBound, rate * 3, "room tone before the speech is skipped")
        XCTAssertLessThan(spans[0].upperBound, rate * 17, "room tone after the speech is skipped")
    }

    func testAcousticCandidateWindowsPrefiltersAndMapsTokens() {
        let vocab = TranscriptVocabulary("Supabase, RevenueCat, ClickHouse")
        // Unrelated transcript -> 0 candidate windows (never loads or runs CTC).
        let ordinary: [ParakeetWordTiming] = [
            .init(word: "We", startTime: 0, endTime: 0.3),
            .init(word: "reviewed", startTime: 0.3, endTime: 0.8),
            .init(word: "the", startTime: 0.8, endTime: 1.0),
            .init(word: "schedule", startTime: 1.0, endTime: 1.5),
            .init(word: "for", startTime: 1.5, endTime: 1.7),
            .init(word: "Clickhouse.", startTime: 1.7, endTime: 2.3), // Exact case-insensitive match handled literally.
        ]
        XCTAssertTrue(vocab.acousticCandidateWindows(in: ordinary, duration: 10).isEmpty,
                      "Exact canonical matches and unrelated words must skip CTC completely")

        // Distant phonetic mishearings in a 10-minute meeting -> only 2 tiny disjoint windows.
        let longMeeting: [ParakeetWordTiming] = [
            .init(word: "Opening", startTime: 1.0, endTime: 1.5),
            .init(word: "Superbase,", startTime: 10.0, endTime: 10.6),
            .init(word: "later", startTime: 200.0, endTime: 200.5),
            .init(word: "Revenue", startTime: 500.0, endTime: 500.4),
            .init(word: "Cat,", startTime: 500.4, endTime: 500.8),
            .init(word: "done.", startTime: 590.0, endTime: 590.5),
        ]
        let windows = vocab.acousticCandidateWindows(in: longMeeting, duration: 600)
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].wordRange, 1..<2)
        XCTAssertEqual(windows[1].wordRange, 3..<5)
        XCTAssertLessThan(windows[0].endTime - windows[0].startTime, 3.0)
        XCTAssertLessThan(windows[1].endTime - windows[1].startTime, 3.0)

        // Token-to-word grouping matches FluidAudio's buildWordTimings 1-to-1.
        let timings = [
            TokenTiming(token: "▁Super", tokenId: 1, startTime: 10.0, endTime: 10.3, confidence: 1),
            TokenTiming(token: "base,", tokenId: 2, startTime: 10.3, endTime: 10.6, confidence: 1),
            TokenTiming(token: "<blank>", tokenId: 0, startTime: 10.6, endTime: 10.7, confidence: 1),
            TokenTiming(token: " Revenue", tokenId: 3, startTime: 10.7, endTime: 11.0, confidence: 1),
            TokenTiming(token: " Cat,", tokenId: 4, startTime: 11.0, endTime: 11.3, confidence: 1),
        ]
        let builtWords = buildWordTimings(from: timings)
        let tokenRanges = TranscriptVocabulary.wordTokenRanges(from: timings)
        XCTAssertEqual(tokenRanges.count, builtWords.count)
        XCTAssertEqual(tokenRanges, [0..<2, 3..<4, 4..<5])
    }
}
