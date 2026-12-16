import CoreML
import os
import WhisperKit
import XCTest
@testable import BetterMeetingApp

final class TranscriptionPassTests: XCTestCase {
    private enum Interrupted: Error { case pass }

    func testOriginalConfidenceMergeAndSilenceRules() {
        let segments = [
            segment(0, 2, "uk", -0.1), segment(0, 2, "ru", -0.4),
            segment(2, 4, "en", -0.2), segment(2, 4, "uk", -0.7),
            segment(4, 6, "ru", -0.3), segment(6, 8, "en", -1.5, silence: 0.9),
            segment(10, 12, "uk", -0.4), segment(14, 16, "en", -0.5, silence: 0.9)
        ]
        let merged = TranscriptionPasses.merge(segments)
        XCTAssertEqual(merged.map(\.lang), ["uk", "en", "ru", "uk", "en"])
        XCTAssertEqual(merged.map(\.start), [0, 2, 4, 10, 14])
        XCTAssertTrue(TranscriptionPasses.merge([]).isEmpty)
        XCTAssertEqual(TranscriptionPasses.merge([segment(0, 2, "uk", -1, silence: 0.9)]).count, 1)
        XCTAssertEqual(TranscriptionPasses.merge([segment(0, 2, "uk", -2, silence: 0.6)]).count, 1)
        let noise = segment(0, 2, "en", -1.2, silence: 0.5)
        XCTAssertEqual(TranscriptionPasses.merge([noise]).count, 1)
        XCTAssertTrue(TranscriptionPasses.merge([noise], noSpeechThreshold: 0.4).isEmpty, "A lower threshold drops the same segment")
        XCTAssertEqual(TranscriptionPasses.merge([
            segment(0, 2, "uk", -0.2), segment(0, 2, "ru", -0.2)
        ]).first?.lang, "uk")
        var switched = segment(0, 2, "ru", -0.4)
        switched.lineScore = -0.05
        XCTAssertEqual(TranscriptionPasses.merge([segments[0], switched]), [segments[0]], "Old passes require window scores")
        var original = segments[0]
        original.lineScore = -0.3
        XCTAssertEqual(TranscriptionPasses.merge([original, switched]), [switched])
        var silent = segment(0, 2, "ru", -1.5, silence: 0.9)
        silent.lineScore = -0.01
        XCTAssertTrue(TranscriptionPasses.merge([silent]).isEmpty)
    }

    func testMergeSkipsSentencesAnotherPassAlreadyCovered() {
        let earlier = ScoredSegment(start: 0, end: 4, text: "Ready to ship.", lang: "en", score: -0.1, nospeech: 0)
        let repeated = ScoredSegment(start: 0, end: 5.2, text: "Ready to ship!", lang: "uk", score: -0.2, nospeech: 0)
        XCTAssertEqual(TranscriptionPasses.merge([earlier, repeated]), [earlier])
        // The longer copy of the same sentence outscores the next sentence but adds only half a second.
        let merged = TranscriptionPasses.merge([
            segment(3, 9.5, "en", -0.2), segment(3, 10, "uk", -0.25), segment(10, 16, "ru", -0.3)
        ])
        XCTAssertEqual(merged.map(\.lang), ["en", "ru"])
        XCTAssertEqual(TranscriptionPasses.merge([
            segment(0, 5, "en", -0.2), segment(4, 12, "uk", -0.3)
        ]).map(\.lang), ["en", "uk"])
        // The first two lines overlap by a second. Their union covers exactly half of a 12 s line.
        let boundary = 12.0
        for end in [boundary.nextDown, boundary, boundary.nextUp] {
            let choice = TranscriptionPasses.merge([
                segment(0, 3, "en", -0.1), segment(2, 6, "en", -0.2),
                segment(0, end, "uk", -0.3), segment(6, 14, "ru", -0.4)
            ])
            XCTAssertEqual(choice.dropFirst(2).first?.lang, end < boundary ? "ru" : "uk")
        }
        // A copy that ends 0.5 s later reaches less than 1 s past the cursor, so the pause after it does not bring it back.
        XCTAssertEqual(TranscriptionPasses.merge([
            segment(3, 9.5, "en", -0.2), segment(3, 10, "uk", -0.25), segment(12, 16, "ru", -0.3)
        ]).map(\.lang), ["en", "ru"])
    }

    func testMergeKeepsSpeechOnlyACrossingLineCovers() {
        // Nothing but the 10 s line covers 6-10 s, so it stays although it adds less than half its length.
        let covered = TranscriptionPasses.merge([segment(0, 10, "uk", -0.3), segment(0, 6, "en", -0.2)])
        XCTAssertEqual(covered.map(\.lang), ["en", "uk"])
        // The next line of another pass starts 2 s past the cursor and would skip 6-8 s; the crossing line competes and wins.
        let late = TranscriptionPasses.merge([
            segment(0, 10, "uk", -0.3), segment(0, 6, "en", -0.2), segment(8, 12, "en", -0.4)
        ])
        XCTAssertEqual(late.map(\.lang), ["en", "uk", "en"])
        XCTAssertEqual(late.map(\.start), [0, 0, 8])
    }

    func testMergeKeepsShortLinesBeforeALongerLineInAnotherLanguage() {
        // The 3.5 s line outscores the earlier "Yes."; taking it first would lose "Yes." from both passes.
        let lines: [(Double, Double, Float)] = [(0, 1.5, -0.6), (1.5, 5, -0.2), (5, 8, -0.3)]
        let merged = TranscriptionPasses.merge(["en", "uk"].flatMap { language in
            lines.map { segment($0.0, $0.1, language, $0.2) }
        })
        XCTAssertEqual(merged.map(\.start), [0, 1.5, 5])
        // A 0.1 s line right after the cursor is still a line.
        let short = TranscriptionPasses.merge([
            segment(0, 2, "en", -0.2), segment(2, 2.1, "en", -0.3), segment(0, 2, "uk", -0.5)
        ])
        XCTAssertEqual(short.map(\.start), [0, 2])
        // A short tail of another pass that crosses the cursor repeats the line before it.
        let tail = TranscriptionPasses.merge([segment(0, 10, "en", -0.2), segment(9.9, 10.15, "uk", -0.1)])
        XCTAssertEqual(tail.map(\.start), [0])
        // A sentence that lost to two shorter lines of another pass still comes after them; only 0.7 s of it lies past the cursor, but 3.4 s of it are uncovered.
        let sentence = TranscriptionPasses.merge([
            segment(0, 4, "en", -0.5), segment(2, 2.3, "uk", -0.2), segment(3, 3.3, "uk", -0.3)
        ])
        XCTAssertEqual(sentence.map(\.lang), ["uk", "uk", "en"])
        XCTAssertEqual(sentence.map(\.start), [2, 3, 0])
    }

    func testLongAudioGetsADetectionWindowEveryFiveMinutes() {
        let window = Constants.defaultWindowSamples
        XCTAssertEqual(WhisperKit.languageWindowCount(samples: window * 4, limit: 12), 4)
        XCTAssertEqual(WhisperKit.languageWindowCount(samples: window * 100, limit: 12), 12)
        XCTAssertEqual(WhisperKit.languageWindowCount(samples: window * 360, limit: 12), 36, "3 h")
        XCTAssertEqual(WhisperKit.languageWindowCount(samples: 0, limit: 12), 0)
    }

    /// Whisper decodes the system and microphone tracks of one recording. Each must read back only its own passes.
    func testCallTracksKeepSeparatePassCaches() async throws {
        let root = temporaryRoot()
        let audio = root.appendingPathComponent("audio.m4a")
        try Data([1]).write(to: audio)
        let tracks: [(prefix: String, language: String, start: Double)] = [("system_", "en", 0), ("mic_", "uk", 10)]
        for track in tracks {
            _ = try await TranscriptionPasses.run(
                audioURL: audio, languages: ["en", "uk"], cachePrefix: track.prefix,
                detectLanguages: { [[track.language: 1]] }, progressHandler: { _ in }
            ) { options, _ in
                [self.segment(track.start, track.start + 2, options.language ?? "", -0.2)]
            }
        }
        for track in tracks {
            let cached = try await TranscriptionPasses.run(
                audioURL: audio, languages: ["en", "uk"], cachePrefix: track.prefix,
                detectLanguages: { XCTFail("\(track.prefix) must reuse its language choice"); return [] },
                progressHandler: { _ in }
            ) { _, _ in
                XCTFail("\(track.prefix) must reuse its own passes")
                return []
            }
            XCTAssertEqual(cached.map(\.start), [track.start], track.prefix)
            XCTAssertEqual(cached.map(\.language), [track.language], track.prefix)
        }
    }

    func testSinglePassDropsSilenceButKeepsEveryOtherLine() async throws {
        let root = temporaryRoot()
        let audio = root.appendingPathComponent("audio.m4a")
        try Data([1]).write(to: audio)
        let transcript = try await TranscriptionPasses.run(audioURL: audio, languages: ["en"], progressHandler: { _ in }) { _, _ in
            [
                self.segment(6, 8, "en", -0.3), self.segment(0, 2, "en", -0.2),
                self.segment(2, 4, "en", -1.5, silence: 0.9),
                // Merging would drop a line shorter than 0.2 s, which a single pass has no reason to.
                self.segment(4, 4.1, "en", -0.4),
            ]
        }
        XCTAssertEqual(transcript.map(\.start), [0, 4, 6])
    }

    func testCancelledLoadReturnsWithoutWaitingForTheDecode() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        // Frees the stuck decode after 10 s, so a load that ignores cancellation fails instead of hanging.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { release.signal() }
        defer { release.signal() }
        let audio = MeetingAudio(url: URL(fileURLWithPath: "/unused")) { _ in
            try await MeetingAudio.blocking { isCancelled in
                started.signal()
                release.wait()
                if isCancelled() { throw CancellationError() }
                return [0]
            }
        }
        let load = Task { try await audio.load() }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { started.wait(); continuation.resume() }
        }
        let begun = Date()
        load.cancel()
        do {
            _ = try await load.value
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(begun), 5, "The cancelled load waited for the decode")
    }

    func testInterruptedPassesResumeAndChangedInputsInvalidateCache() async throws {
        let root = temporaryRoot()
        let audio = root.appendingPathComponent("audio.m4a")
        try Data([1, 2, 3]).write(to: audio)
        let languages = ["uk", "ru", "en"]
        var calls: [String] = []
        do {
            _ = try await TranscriptionPasses.run(audioURL: audio, languages: languages, detectLanguages: Self.detectAll, progressHandler: { _ in }) { options, _ in
                let language = try XCTUnwrap(options.language)
                calls.append(language)
                if language == "ru" { throw Interrupted.pass }
                return [self.segment(0, 2, language, -0.2)]
            }
            XCTFail("Expected the second language to fail")
        } catch Interrupted.pass {}
        XCTAssertEqual(calls, ["uk", "ru"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pass_uk.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pass_ru.json").path))

        calls = []
        _ = try await TranscriptionPasses.run(audioURL: audio, languages: languages, detectLanguages: Self.detectAll, progressHandler: { _ in }) { options, _ in
            calls.append(try XCTUnwrap(options.language))
            return []
        }
        XCTAssertEqual(calls, ["ru", "en"])
        let cached = try await TranscriptionPasses.run(audioURL: audio, languages: languages, detectLanguages: {
            XCTFail("Completed passes must not load the model to detect languages")
            return []
        }, progressHandler: { _ in }) { _, _ in
            XCTFail("Completed passes must not invoke the model")
            throw Interrupted.pass
        }
        XCTAssertEqual(cached.first?.language, "uk")

        let moved = root.appendingPathComponent("renamed")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        for name in ["audio.m4a", "pass_uk.json", "pass_ru.json", "pass_en.json"] {
            try FileManager.default.moveItem(at: root.appendingPathComponent(name), to: moved.appendingPathComponent(name))
        }
        let movedAudio = moved.appendingPathComponent("audio.m4a")
        _ = try await TranscriptionPasses.run(audioURL: movedAudio, languages: ["uk"], progressHandler: { _ in }) { _, _ in
            XCTFail("A pinned language should reuse its completed pass after rename")
            throw Interrupted.pass
        }
        let cacheURL = moved.appendingPathComponent("pass_uk.json")
        for field in ["model", "backend", "options"] {
            var cache = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as? [String: Any])
            cache[field] = field == "options" ? Data("old options".utf8).base64EncodedString() : "old"
            try JSONSerialization.data(withJSONObject: cache).write(to: cacheURL)
            var reran = false
            _ = try await TranscriptionPasses.run(audioURL: movedAudio, languages: ["uk"], progressHandler: { _ in }) { _, _ in
                reran = true
                return []
            }
            XCTAssertTrue(reran, "Changed \(field) must invalidate the cache")
        }
        try Data("partial cache".utf8).write(to: cacheURL)
        calls = []
        _ = try await TranscriptionPasses.run(audioURL: movedAudio, languages: languages, detectLanguages: Self.detectAll, progressHandler: { _ in }) { options, _ in
            calls.append(try XCTUnwrap(options.language))
            return []
        }
        XCTAssertEqual(calls, ["uk"])
        try Data([1, 2, 3, 4]).write(to: movedAudio)
        calls = []
        _ = try await TranscriptionPasses.run(audioURL: movedAudio, languages: languages, detectLanguages: Self.detectAll, progressHandler: { _ in }) { options, _ in
            calls.append(try XCTUnwrap(options.language))
            return []
        }
        XCTAssertEqual(calls, languages)
    }

    func testOnlyDetectedCandidatesGetPasses() async throws {
        let root = temporaryRoot()
        let audio = root.appendingPathComponent("audio.m4a")
        try Data([1]).write(to: audio)
        let cases: [(windows: [[String: Float]], passes: [String], reports: [String])] = [
            // Any window counts, unlikely guesses do not, and passes keep the candidates' order.
            ([["en": 0.9], ["ru": 0.1], ["uk": 0.6]], ["uk", "en"], ["uk 1/2", "en 2/2"]),
            // Without a detected candidate, the first one still runs.
            ([["ru": 0.1], ["de": 0.9]], ["uk"], ["uk 1/1"]),
            ([], ["uk"], ["uk 1/1"]),
        ]
        for (windows, passes, reports) in cases {
            for name in ["uk", "ru", "en", "languages"] {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("pass_\(name).json"))
            }
            let reported = OSAllocatedUnfairLock<[String]>(initialState: [])
            var calls: [String] = []
            _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["uk", "ru", "en"], detectLanguages: { windows }, progressHandler: { progress in
                guard case .transcribing(_, let language, let pass, let total) = progress else { return }
                reported.withLock { $0.append("\(language) \(pass)/\(total)") }
            }) { options, _ in
                calls.append(try XCTUnwrap(options.language))
                return []
            }
            XCTAssertEqual(calls, passes)
            XCTAssertEqual(reported.withLock { $0 }, reports, "Progress must count only the passes that run")
            // A candidate detection did not choose has no pass; a re-run must not load the model to detect again.
            let rerun = try await TranscriptionPasses.run(audioURL: audio, languages: ["uk", "ru", "en"], detectLanguages: {
                XCTFail("Saved detection with cached passes must not detect again")
                return []
            }, progressHandler: { _ in }) { _, _ in
                XCTFail("Cached passes must not invoke the model")
                throw Interrupted.pass
            }
            XCTAssertEqual(rerun, [])
            // New hints need new passes, but detection reads only the audio, so its saved choice still holds.
            var hinted: [String] = []
            _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["uk", "ru", "en"], hints: "Kremnyi", detectLanguages: {
                XCTFail("Changed hints must not detect again")
                return []
            }, progressHandler: { _ in }) { options, _ in
                hinted.append(try XCTUnwrap(options.language))
                return []
            }
            XCTAssertEqual(hinted, passes)
        }
        // Other candidates were not part of that detection.
        let detected = OSAllocatedUnfairLock(initialState: false)
        _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["uk", "en"], detectLanguages: {
            detected.withLock { $0 = true }
            return []
        }, progressHandler: { _ in }) { _, _ in [] }
        XCTAssertTrue(detected.withLock { $0 }, "Changed candidates must detect again")

        // A single-language run caches a pass for a language detection rejected; the saved choice must still leave it out.
        for name in ["uk", "ru", "en", "languages"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("pass_\(name).json"))
        }
        let candidates = ["uk", "ru", "en"]
        _ = try await TranscriptionPasses.run(audioURL: audio, languages: candidates, detectLanguages: { [["en": 0.9], ["uk": 0.6]] },
                                              progressHandler: { _ in }) { _, _ in [] }
        _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["ru"], progressHandler: { _ in }) { _, _ in [] }
        let reported = OSAllocatedUnfairLock<[String]>(initialState: [])
        _ = try await TranscriptionPasses.run(audioURL: audio, languages: candidates, detectLanguages: {
            XCTFail("The saved detection still matches")
            return []
        }, progressHandler: { progress in
            guard case .transcribing(_, let language, let pass, let total) = progress else { return }
            reported.withLock { $0.append("\(language) \(pass)/\(total)") }
        }) { _, _ in
            XCTFail("Every pass is cached")
            throw Interrupted.pass
        }
        XCTAssertEqual(Set(reported.withLock { $0 }), ["uk 1/2", "en 2/2"])
    }

    func testNoSpeechProbabilityMatchesOnHalfAndSinglePrecision() throws {
        let half = try MLMultiArray(shape: [1, 1, 3], dataType: .float16)
        half[0] = 2.5
        half[1] = 7
        half[2] = -1
        let boxed = (0..<3).map { half[$0].doubleValue }
        let expected = Float(exp(boxed[1] - 7) / boxed.reduce(0) { $0 + exp($1 - 7) })
        XCTAssertEqual(try SpeechProbabilityDecoder.probability(of: 1, in: half), expected)
        XCTAssertThrowsError(try SpeechProbabilityDecoder.probability(of: half.count, in: half))
        // A model that emits single precision must not trap on the half-precision fast path.
        let single = try MLMultiArray(shape: [1, 1, 3], dataType: .float32)
        for index in 0..<3 { single[index] = half[index] }
        XCTAssertEqual(try SpeechProbabilityDecoder.probability(of: 1, in: single), expected)
    }

    func testFailedWhisperChunkFailsThePass() async throws {
        // Without model files every 30 s chunk fails; WhisperKit only logs a failed chunk and returns the others.
        let whisper = try await MeetingWhisperKit(verbose: false, load: false, download: false)
        let options = SpeechSettings().decodingOptions(language: "en")
        // Room tone below -50 dBFS can only give lines that trim() drops, so it never reaches the model.
        var silentChunks: [AudioChunk] = []
        let silent = (0..<(WhisperKit.sampleRate * 70)).map { Float(0.002 * sin(Double($0) * 0.1)) }
        let none = try await whisper.transcribePass(SpeechWindows(silent), options: options, chunks: &silentChunks)
        XCTAssertTrue(none.isEmpty && silentChunks.isEmpty)
        let samples = (0..<(WhisperKit.sampleRate * 70)).map { Float(0.01 * sin(Double($0) * 0.1)) }
        var chunks: [AudioChunk] = []
        do {
            let results = try await whisper.transcribePass(SpeechWindows(samples), options: options, chunks: &chunks)
            XCTFail("A failed chunk must fail the pass, not save a transcript with a gap: \(results.count) results")
        } catch WhisperError.modelsUnavailable {}
        XCTAssertGreaterThan(chunks.count, 1)
    }

    func testCancellationKeepsOnlyCompletedPasses() async throws {
        let root = temporaryRoot()
        let audio = root.appendingPathComponent("audio.m4a")
        try Data([1]).write(to: audio)
        let task = Task {
            try await TranscriptionPasses.run(audioURL: audio, languages: ["uk", "en"], detectLanguages: Self.detectAll, progressHandler: { _ in }) { options, _ in
                if options.language == "en" { withUnsafeCurrentTask { $0?.cancel() } }
                return []
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pass_uk.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("pass_en.json").path))
        _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["uk", "en"], detectLanguages: Self.detectAll, progressHandler: { _ in }) { options, _ in
            XCTAssertEqual(options.language, "en")
            return []
        }
    }

    @MainActor
    func testLanguagePreferencePersists() throws {
        let (defaults, _) = try temporaryDefaults("BetterMeetingLanguages")
        XCTAssertEqual(makeModel(defaults).transcriptionLanguages, ["uk", "ru", "en"])
        let model = makeModel(defaults)
        model.transcriptionLanguages = ["ja", "en"]
        XCTAssertEqual(makeModel(defaults).transcriptionLanguages, ["ja", "en"])
        model.transcriptionLanguages = ["en"]
        model.transcriptionHints = "Anna, Approck, WhisperKit"
        XCTAssertEqual(makeModel(defaults).transcriptionLanguages, ["en"])
        XCTAssertEqual(makeModel(defaults).transcriptionHints, "Anna, Approck, WhisperKit")
    }

    func testCandidateLanguagesRejectUnsupportedAndDuplicateCodes() async throws {
        XCTAssertEqual(TranscriptionLanguage.candidates(from: ["pl", "pl", "en", "../bad"]), ["pl", "en"])
        for codes in [[], ["../bad"], ["en", "en"]] {
            do {
                _ = try await TranscriptionPasses.run(audioURL: URL(fileURLWithPath: "/missing"), languages: codes, progressHandler: { _ in }) { _, _ in
                    XCTFail("Invalid codes must never reach inference or cache paths")
                    return []
                }
                XCTFail("Expected invalid languages")
            } catch TranscriptionError.invalidLanguages {}
        }
    }

    func testVocabularyChangesInvalidatePassCache() async throws {
        let vocabulary = TranscriptVocabulary("GitHub, C++, Wi-Fi, Джон -> John, Лі -> Lee")
        XCTAssertEqual(vocabulary.prompt, "GitHub, C++, Wi-Fi, John, Lee")
        let line = TranscriptSegment(start: 1, end: 3, text: "Джон і Лі: git hub, c++, wifi, wi fi, Ліна.", language: "uk", speaker: 2)
        var corrected = line
        corrected.text = "John і Lee: GitHub, C++, Wi-Fi, Wi-Fi, Ліна."
        XCTAssertEqual(vocabulary.apply(to: [line]), [corrected])
        let phrase = TranscriptSegment(start: 0, end: 2, text: "Please follow up after the check in.", language: "en")
        XCTAssertEqual(TranscriptVocabulary("follow-up, check-in").apply(to: [phrase]), [phrase],
                       "A lowercase term must not rewrite the ordinary phrase")
        XCTAssertEqual(TranscriptVocabulary("Follow-up, Check-in").apply(to: [phrase]), [phrase],
                       "A capital that only starts the term does not make it a name")
        let whisperOptions = SpeechSettings(engine: .whisper).decodingOptions(language: "en")
        XCTAssertLessThanOrEqual(whisperOptions.windowClipTime, 0.25, "Whisper must not drop the last second of a chunk")
        XCTAssertFalse(whisperOptions.suppressBlank, "Allow EOT on silent trailing windows to avoid hallucinations")
        XCTAssertNil(whisperOptions.firstTokenLogProbThreshold, "Match OpenAI Whisper deterministic greedy decoding")
        let names = TranscriptSegment(start: 0, end: 2, text: "Jon and Jonathan", language: "en")
        for hints in ["Jon -> John, Jonathan -> Jon", "Jonathan -> Jon, Jon -> John"] {
            XCTAssertEqual(TranscriptVocabulary(hints).apply(to: [names]).first?.text, "John and Jon",
                           "Explicit corrections take priority over capitalization and apply only once")
        }
        let root = temporaryRoot()
        let audio = root.appendingPathComponent("audio.m4a")
        try Data([1]).write(to: audio)
        for (hints, shouldRun) in [("", true), ("Anna, Approck", true), (" Anna, Approck ", false), ("", true)] {
            var ran = false
            _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["uk"], hints: hints, progressHandler: { _ in }) { _, _ in
                ran = true
                return []
            }
            XCTAssertEqual(ran, shouldRun)
        }
    }

    func testAcousticLanguageProbabilityScoringAndMerge() throws {
        // Verify subset softmax probability over both float32 and float16 MLMultiArrays.
        for dataType in [MLMultiArrayDataType.float32, .float16] {
            let logits = try MLMultiArray(shape: [1, 1, 6], dataType: dataType)
            let raw: [Float] = [-2.0, 0.5, 4.0, 1.0, -1.0, 2.0]
            for (i, value) in raw.enumerated() { logits[i] = NSNumber(value: value) }
            let subset: Set<Int> = [2, 3, 5]
            let prob2 = try XCTUnwrap(SpeechProbabilityDecoder.subsetProbability(of: 2, among: subset, in: logits))
            let expected = Float(exp(4.0) / (exp(4.0) + exp(1.0) + exp(2.0)))
            XCTAssertEqual(prob2, expected, accuracy: 0.005)
            XCTAssertNil(SpeechProbabilityDecoder.subsetProbability(of: 1, among: subset, in: logits))
            XCTAssertNil(SpeechProbabilityDecoder.subsetProbability(of: 9, among: [9], in: logits))
        }

        // Wrong-language pass with slightly higher lineScore loses when SOT acoustic langProb strongly disagrees.
        var english = segment(0, 3, "en", -0.30)
        english.lineScore = -0.30
        english.langProb = 0.96
        var russianHallucination = segment(0, 3, "ru", -0.25)
        russianHallucination.lineScore = -0.25
        russianHallucination.langProb = 0.005
        XCTAssertEqual(TranscriptionPasses.merge([russianHallucination, english]).map(\.lang), ["en"])

        // Genuine mid-window code-switch still survives when its lineScore clearly beats the dominant language.
        var codeSwitch = segment(3, 6, "en", -0.10)
        codeSwitch.lineScore = -0.10
        codeSwitch.langProb = 0.15
        var dominantWrong = segment(3, 6, "uk", -0.95)
        dominantWrong.lineScore = -0.95
        dominantWrong.langProb = 0.80
        XCTAssertEqual(TranscriptionPasses.merge([dominantWrong, codeSwitch]).map(\.lang), ["en"])

        // Mixed legacy cached pass (langProb == nil) falls back cleanly to lineScore without bias.
        var legacy = segment(0, 3, "ru", -0.25)
        legacy.lineScore = -0.25
        XCTAssertEqual(TranscriptionPasses.merge([legacy, english]).map(\.lang), ["ru"])
    }

    func testWhisperSeamOverlapAndHallucinationLoopCleanup() {
        // Exact short duplicate across a chunk cut is dropped.
        XCTAssertNil(MeetingWhisperKit.trimSeamOverlap(of: "Ready to ship.", after: "Ready to ship."))
        // Contiguous 2-3 word stutter across a chunk cut is trimmed cleanly.
        XCTAssertEqual(
            MeetingWhisperKit.trimSeamOverlap(of: "ship it on Friday morning.", after: "I think we should ship it"),
            "on Friday morning."
        )
        // Single-word overlap is never trimmed (too risky for normal repetition).
        XCTAssertEqual(
            MeetingWhisperKit.trimSeamOverlap(of: "think about the timeline.", after: "Let us think"),
            "think about the timeline."
        )

        // Low-confidence / near-silent repetition loops are caught; confident real speech is kept.
        XCTAssertTrue(MeetingWhisperKit.isHallucinationLoop(
            "Thank you. Thank you. Thank you. Thank you.", noSpeechProb: 0.45, avgLogProb: -0.3
        ))
        XCTAssertTrue(MeetingWhisperKit.isHallucinationLoop(
            "Okay, okay, okay, okay, okay.", noSpeechProb: 0.1, avgLogProb: -0.8
        ))
        XCTAssertFalse(MeetingWhisperKit.isHallucinationLoop(
            "Thank you. Thank you. Thank you. Thank you.", noSpeechProb: 0.05, avgLogProb: -0.1
        ))
        XCTAssertFalse(MeetingWhisperKit.isHallucinationLoop(
            "We should finish the release notes before Friday.", noSpeechProb: 0.5, avgLogProb: -0.9
        ))
    }

    func testRealMultilingualRecording() async throws {
        guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_TRANSCRIPTION_CHECK"] else {
            throw XCTSkip("Set BETTER_MEETING_TRANSCRIPTION_CHECK to a Ukrainian/Russian/English audio fixture")
        }
        let cache = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/model-check")
        let transcriber = LocalTranscriber(downloadBase: cache)
        let settings = SpeechSettings(engine: .whisper)
        let segments = try await transcriber.transcribe(
            audioURL: URL(fileURLWithPath: path), audio: MeetingAudio(url: URL(fileURLWithPath: path)),
            languages: ["uk", "ru", "en"], hints: "", settings: settings, audioReady: nil
        ) { _ in }
        XCTAssertEqual(Set(segments.compactMap(\.language)), Set(["uk", "ru", "en"]))
        XCTAssertTrue(segments.allSatisfy { !$0.text.contains("<|") && $0.end > $0.start })
        for language in ["uk", "ru", "en"] {
            let passURL = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("pass_\(language).json")
            let cache = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: passURL)) as? [String: Any])
            let pass = try XCTUnwrap(cache["segments"] as? [[String: Any]])
            XCTAssertTrue(pass.contains { ($0["nospeech"] as? Double ?? 0) > 0 }, "No-speech probabilities must be computed, not hardcoded")
        }
        let audio = URL(fileURLWithPath: path)
        let hinted = try await transcriber.transcribe(
            audioURL: audio, audio: MeetingAudio(url: audio), languages: ["en"], hints: "Anna, Michael, pricing, release schedule",
            settings: settings, audioReady: nil
        ) { _ in }
        XCTAssertFalse(hinted.isEmpty)
        XCTAssertTrue(hinted.allSatisfy { $0.language == "en" && !$0.text.contains("<|") })
        let pass = audio.deletingLastPathComponent().appendingPathComponent("pass_en.json")
        let completedPass = try Data(contentsOf: pass)
        let work = Task {
            try await transcriber.transcribe(
                audioURL: audio, audio: MeetingAudio(url: audio), languages: ["en"], hints: "Different hints force another pass",
                settings: settings, audioReady: nil
            ) { _ in }
        }
        try await Task.sleep(for: .milliseconds(100))
        work.cancel()
        if case .success = await work.result { XCTFail("Cancelled inference must not return a transcript") }
        XCTAssertEqual(try Data(contentsOf: pass), completedPass, "Cancellation must preserve the last completed pass")
    }

    private static func detectAll() -> [[String: Float]] { [["uk": 1, "ru": 1, "en": 1]] }

    private func segment(_ start: Double, _ end: Double, _ language: String, _ score: Float, silence: Float = 0) -> ScoredSegment {
        ScoredSegment(start: start, end: end, text: "\(language) at \(start)", lang: language, score: score, nospeech: silence)
    }
}
