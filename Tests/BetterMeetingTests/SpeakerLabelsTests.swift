import XCTest
@testable import BetterMeetingApp

final class SpeakerLabelsTests: XCTestCase {
    private enum Failure: Error { case detection }

    func testDisabledAndLegacySettingsKeepOriginalTranscript() async throws {
        let segments = try JSONDecoder().decode([TranscriptSegment].self, from: Data(
            #"[{"start":0,"end":2,"text":"Hello","language":"en"}]"#.utf8
        ))
        XCTAssertNil(segments[0].speaker)
        let result = try await SpeakerLabels.run(
            audioURL: URL(fileURLWithPath: "/nonexistent/audio.m4a"), segments: segments, enabled: false
        ) {
            XCTFail("Disabled labels must not load audio, download models, or run detection")
            throw Failure.detection
        }
        XCTAssertEqual(result, segments)
    }

    func testAssignmentPreservesTextAndHandlesGapsAndTies() {
        let segments = (0..<4).map {
            TranscriptSegment(start: Double($0 * 2), end: Double($0 * 2 + 2), text: "Line \($0)", language: "uk")
        }
        let turns: [SpeakerLabels.Turn] = [
            .init(start: 0, end: 1, speaker: 0), .init(start: 1, end: 2, speaker: 0),
            .init(start: 2, end: 4, speaker: 1),
            .init(start: 6, end: 8, speaker: 0), .init(start: 6, end: 8, speaker: 1)
        ]
        let labeled = SpeakerLabels.assign(turns, to: segments)
        XCTAssertEqual(labeled.map(\.speaker), [0, 1, nil, nil])
        XCTAssertEqual(labeled.map(\.text), segments.map(\.text))
        XCTAssertEqual(labeled.map(\.language), segments.map(\.language))
        let markdown = MeetingArtifacts.transcriptMarkdown(title: "Test", recordedAt: Date(), duration: 8, segments: labeled)
        XCTAssertTrue(markdown.contains("[00:00:02] [uk] Speaker 2: Line 1"))
        XCTAssertTrue(MeetingBundle.timeline(segments: labeled, screens: []).contains("Speech [uk] (Speaker 2): Line 1"))
        XCTAssertEqual(try? JSONDecoder().decode([TranscriptSegment].self, from: JSONEncoder().encode(labeled)), labeled)
        // Turns arrive in any order, and one long turn can outlast shorter ones that start after it.
        let long: [SpeakerLabels.Turn] = [
            .init(start: 3, end: 4, speaker: 0), .init(start: 0, end: 8, speaker: 1),
            .init(start: 1, end: 2, speaker: 0), .init(start: 5, end: 3, speaker: 2)
        ]
        XCTAssertEqual(SpeakerLabels.assign(long, to: segments).map(\.speaker), [1, 1, 1, 1])
        let call = TranscriptSegment(start: 0, end: 4, text: "Check the invoice.", language: "en")
        let local = TranscriptSegment(start: 1, end: 3, text: "Which office?", language: "en")
        let repeatLater = TranscriptSegment(start: 7, end: 8, text: call.text, language: "en")
        let voices = CallTranscript.merge(system: [call], microphone: [call, local, repeatLater], labelSources: true)
        XCTAssertEqual(voices.map(\.text), [call.text, local.text, repeatLater.text], "Remove only the simultaneous echo")
        XCTAssertEqual(SpeakerLabels.assign(long, to: voices).map(\.speakerLabel), ["System audio", "Microphone", "Speaker 2"])
        XCTAssertEqual(CallTranscript.merge(system: [call], microphone: [local], labelSources: false), [call, local])
        let full = TranscriptSegment(start: 1, end: 6, text: "Can we move it to next Wednesday?", language: "en")
        let tail = TranscriptSegment(start: 4, end: 6, text: "To next Wednesday?", language: "en")
        let restored = CallTranscript.merge(system: [call, tail], microphone: [full], labelSources: true, alreadyMixed: true)
        XCTAssertEqual(restored.map(\.text), [call.text, "Can we move it", tail.text])
        XCTAssertEqual(restored[1].end, tail.start)
        let question = TranscriptSegment(start: 0, end: 3, text: "Are there no objections?", language: "en")
        let answer = TranscriptSegment(start: 2, end: 2.5, text: "No.", language: "en")
        let repeated = TranscriptSegment(start: 2.49, end: 3, text: "No.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [question], microphone: [answer], labelSources: false), [question, answer])
        XCTAssertEqual(CallTranscript.merge(system: [answer], microphone: [repeated], labelSources: false), [answer, repeated])
        let echo = TranscriptSegment(start: 2.05, end: 2.55, text: "no", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [answer], microphone: [echo], labelSources: false), [answer])
        let later = TranscriptSegment(start: 5.99, end: 8, text: tail.text, language: "en")
        XCTAssertNil(CallTranscript.prefix(of: full, before: later), "A repeated phrase after a turn is new speech")
    }

    /// The user's voice is on the microphone at the mix's level; a remote voice leaks in through the speakers 25 dB down.
    /// The You label must follow the microphone across the sidecar's start offset, and stay off when the microphone
    /// cannot tell voices apart (a meeting in one room) or carries nothing (a muted microphone).
    func testYouIsTheSpeakerTheMicrophoneCarries() throws {
        // Alternating 4-second turns over 2 minutes: speaker 0 is remote, speaker 1 is local.
        var segments: [TranscriptSegment] = []
        var mix = [Float](repeating: 1e-8, count: 6_000)
        var local = [Float](repeating: 1e-8, count: 6_000)
        for turn in 0..<30 {
            let start = Double(turn) * 4, speaker = turn % 2
            segments.append(TranscriptSegment(start: start + 0.5, end: start + 3.5, text: "Turn \(turn)", language: nil, speaker: speaker))
            for frame in Int((start + 0.5) * 50)..<Int((start + 3.5) * 50) {
                let loudness = Float(0.01 + 0.005 * sin(Double(frame)))
                mix[frame] = loudness
                local[frame] = speaker == 1 ? loudness : loudness * 0.003
            }
        }
        let lag = 7
        let microphone = Array(local.dropFirst(lag)) // The sidecar started 7 frames after the MP4.

        XCTAssertEqual(OwnVoice.lag(of: microphone, in: mix), lag)
        let silence = [Float](repeating: 1e-8, count: 6_000)
        XCTAssertEqual(OwnVoice.lag(of: silence + microphone, in: silence + mix, frames: 3_000), lag,
                       "The user speaks only after the compared window would end at the start")
        let labeled = OwnVoice.label(segments, microphone: microphone, mix: mix)
        XCTAssertEqual(labeled.map(\.speakerLabel), segments.map { $0.speaker == 1 ? "You" : "Speaker 1" })
        XCTAssertEqual(labeled.map(\.text), segments.map(\.text))
        let saved = try XCTUnwrap(String(data: JSONEncoder().encode(Array(labeled.prefix(2))), encoding: .utf8))
        XCTAssertEqual(saved.components(separatedBy: "\"you\":true").count, 2, "Only the You segment saves the flag: \(saved)")
        XCTAssertEqual(try JSONDecoder().decode([TranscriptSegment].self, from: Data(saved.utf8)), Array(labeled.prefix(2)))

        XCTAssertEqual(OwnVoice.label(segments, microphone: mix, mix: mix), segments, "One room: every voice is on the microphone")
        XCTAssertEqual(OwnVoice.label(segments, microphone: [Float](repeating: 0, count: 6_000), mix: mix), segments)
        let isolated = local.map { $0 < 0.001 ? 0 : $0 }
        XCTAssertEqual(OwnVoice.label(segments, microphone: isolated, mix: mix, offset: 0), labeled)
        XCTAssertEqual(OwnVoice.label(segments, microphone: isolated.map { $0 * 0.001 }, mix: mix, offset: 0), segments)

        let room = mix.prefix(600).flatMap { Array(repeating: $0.squareRoot(), count: OwnVoice.frameSamples) }
        let mic = local.prefix(600).flatMap { Array(repeating: $0.squareRoot(), count: OwnVoice.frameSamples) }
        let padding = [Float](repeating: 0, count: lag * OwnVoice.frameSamples)
        let aligned = try XCTUnwrap(CallTranscript.alignedMicrophone(padding + mic + padding, in: SpeechWindows(room)))
        XCTAssertEqual(aligned.start, 0)
        XCTAssertTrue(aligned.samples == mic, "Only decode the part of the sidecar inside the recording")
        let line = TranscriptSegment(start: 0, end: 4, text: "Do not change the deadline.", language: "en")
        let reply = TranscriptSegment(start: 1, end: 3, text: "Change the deadline.", language: "en")
        let distortedEcho = TranscriptSegment(start: 1, end: 3, text: "Change the dead line.", language: "en")
        let doubleTalk = TranscriptSegment(start: 1, end: 3, text: "Sounds good to me.", language: "en")
        let playback = CallTranscript.Signal(SpeechWindows(room), start: 0)
        let echoingMic = CallTranscript.Signal(SpeechWindows(padding + room), start: 0)
        let isolatedMic = CallTranscript.Signal(SpeechWindows(padding), start: 0)
        XCTAssertEqual(CallTranscript.merge(system: [line], microphone: [reply], labelSources: false,
                                             signals: (playback, echoingMic)), [line])
        XCTAssertEqual(CallTranscript.merge(system: [line], microphone: [distortedEcho], labelSources: false,
                                             signals: (playback, echoingMic)), [line],
                       "Acoustic-confirmed echo with a split compound word must still be removed")
        XCTAssertEqual(CallTranscript.merge(system: [line], microphone: [doubleTalk], labelSources: false,
                                             signals: (playback, echoingMic)), [line, doubleTalk],
                       "Different near-end words during playback must be preserved")
        let misheardEcho = TranscriptSegment(start: 1, end: 3, text: "Do not change the dedline.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [line], microphone: [misheardEcho], labelSources: false,
                                             signals: (playback, echoingMic)), [line], "One misheard word is still echo")
        let report = TranscriptSegment(start: 0, end: 4, text: "We will send the report on Monday morning.", language: "en")
        let lostWord = TranscriptSegment(start: 1, end: 3, text: "We will send report on Monday morning.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [report], microphone: [lostWord], labelSources: false,
                                             signals: (playback, echoingMic)), [report], "Echo that lost a quiet word is still echo")
        let lines = [TranscriptSegment(start: 0, end: 2, text: "Please send the report", language: "en"),
                     TranscriptSegment(start: 2, end: 4, text: "before Friday noon.", language: "en")]
        let across = TranscriptSegment(start: 1, end: 3, text: "Send the report before Friday.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: lines, microphone: [across], labelSources: false,
                                             signals: (playback, echoingMic)), lines, "Echo across two system lines is still echo")
        let offer = TranscriptSegment(start: 0, end: 4, text: "I can make it on Friday.", language: "en")
        let refusal = TranscriptSegment(start: 1, end: 3, text: "I can't make it.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [offer], microphone: [refusal], labelSources: false,
                                             signals: (playback, echoingMic)), [offer, refusal], "An added word is a reply")
        let decline = TranscriptSegment(start: 0, end: 4, text: "I can't make it on Friday.", language: "en")
        let accept = TranscriptSegment(start: 1, end: 3, text: "I can make it on Friday.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [decline], microphone: [accept], labelSources: false,
                                             signals: (playback, echoingMic)), [decline, accept], "A dropped negation is a reply")
        // A reply that reuses some played words, or reorders them, is speech.
        for text in ["Yes, change the deadline.", "The deadline.", "Deadline, then change."] {
            let answer = TranscriptSegment(start: 1, end: 3, text: text, language: "en")
            XCTAssertEqual(CallTranscript.merge(system: [line], microphone: [answer], labelSources: false,
                                                 signals: (playback, echoingMic)), [line, answer], text)
        }
        XCTAssertEqual(CallTranscript.merge(system: [line], microphone: [reply], labelSources: false,
                                             signals: (playback, isolatedMic)), [line, reply])
    }

    func testPlaybackEchoDetectionAndReferenceAlignment() {
        let rate = 16_000
        let durationSeconds = 8
        // Speech-like bursty envelope so correlation discriminates real echo from unrelated voices.
        func speechLike(offsetSeconds: Double, freq: Float, modulation: Float) -> [Float] {
            (0..<(rate * durationSeconds)).map { i in
                let t = Double(i) / Double(rate) - offsetSeconds
                guard t >= 0 else { return 0 }
                let envelope = Float(0.5 + 0.5 * sin(2 * .pi * Double(modulation) * t)) * (sin(2 * .pi * 0.7 * t) > -0.2 ? 1 : 0.05)
                return 0.12 * envelope * sin(2 * .pi * freq * Float(t))
            }
        }
        let systemSamples = speechLike(offsetSeconds: 0, freq: 240, modulation: 2.3)
        let systemSignal = CallTranscript.Signal(SpeechWindows(systemSamples), start: 0)
        // 160 ms (8 frames) speakerphone echo -> detected with accurate delay.
        let delayedEchoSamples = speechLike(offsetSeconds: 0.16, freq: 240, modulation: 2.3).map { $0 * 0.5 }
        let delayedEchoSignal = CallTranscript.Signal(SpeechWindows(delayedEchoSamples), start: 0)
        let detectedFrames = delayedEchoSignal.playbackEchoDelayFrames(of: systemSignal)
        XCTAssertNotNil(detectedFrames)
        XCTAssertTrue((7...9).contains(detectedFrames ?? -1), "Expected ~8 frames for 160 ms delay, got \(String(describing: detectedFrames))")
        // Uncorrelated headphone voice -> skips AEC.
        let headphoneSamples = (0..<(rate * durationSeconds)).map { i -> Float in
            let t = Double(i) / Double(rate)
            let gate: Float = (Int(t * 2) % 3 == 1) ? 0.15 : 0.0
            return gate * sin(2 * .pi * 380 * Float(t))
        }
        XCTAssertNil(CallTranscript.Signal(SpeechWindows(headphoneSamples), start: 0).playbackEchoDelayFrames(of: systemSignal),
                     "Uncorrelated headphone microphone must skip AEC")
        // Muted microphone -> skips AEC.
        let muted = [Float](repeating: 0, count: rate * durationSeconds)
        XCTAssertNil(CallTranscript.Signal(SpeechWindows(muted), start: 0).playbackEchoDelayFrames(of: systemSignal))

        // Reference alignment with positive/negative track starts, extra causal delay and a longer microphone.
        func aligned(systemStart: Double, count: Int, microphoneStart: Double, delay: Double = 0, system: [Float] = [1, 2, 3, 4, 5, 6]) -> [Float] {
            var reference = system
            CallTranscript.alignReference(&reference, systemStart: systemStart, toMicrophoneCount: count,
                                          microphoneStart: microphoneStart, delaySeconds: delay, sampleRate: 1)
            return reference
        }
        XCTAssertEqual(aligned(systemStart: 0, count: 4, microphoneStart: 0), [1, 2, 3, 4])
        XCTAssertEqual(aligned(systemStart: 0, count: 4, microphoneStart: 2), [3, 4, 5, 6])
        XCTAssertEqual(aligned(systemStart: 2, count: 5, microphoneStart: 0), [0, 0, 1, 2, 3])
        XCTAssertEqual(aligned(systemStart: 0, count: 6, microphoneStart: 0, delay: 2), [0, 0, 1, 2, 3, 4])
        XCTAssertEqual(aligned(systemStart: 1, count: 5, microphoneStart: 0, system: [1, 2, 3]), [0, 1, 2, 3, 0])
        XCTAssertEqual(aligned(systemStart: 0, count: 3, microphoneStart: 9), [0, 0, 0])
        XCTAssertEqual(aligned(systemStart: 9, count: 3, microphoneStart: 0), [0, 0, 0])
    }

    func testAlreadyMixedKeepsShortRepliesInSilentGapsAndSplitsWordsAcrossSpeakers() throws {
        // Screen recordings recover 1-2 word replies from the microphone in silent mix gaps,
        // while still ignoring 1-2 word overlaps that compete with already-transcribed mix lines.
        let mixLine = TranscriptSegment(start: 0, end: 3, text: "Can we move the launch to Friday?", language: "en")
        let silentReply = TranscriptSegment(start: 3.5, end: 4.1, text: "Yes.", language: "en")
        let overlappingRepeat = TranscriptSegment(start: 2.0, end: 2.8, text: "Friday?", language: "en")
        let merged = CallTranscript.merge(
            system: [mixLine], microphone: [overlappingRepeat, silentReply], labelSources: false, alreadyMixed: true
        )
        XCTAssertEqual(merged.map(\.text), [mixLine.text, "Yes."])
        // Both decodes often catch the same short reply with slightly different times.
        let mixReply = TranscriptSegment(start: 3.0, end: 3.3, text: "Yes.", language: "en")
        let sidecarReply = TranscriptSegment(start: 3.35, end: 3.7, text: "Yes.", language: "en")
        XCTAssertEqual(CallTranscript.merge(system: [mixLine, mixReply], microphone: [sidecarReply], labelSources: false,
                                            alreadyMixed: true).map(\.text), [mixLine.text, "Yes."])

        // Word-level mid-segment speaker splitting breaks one long segment cleanly at the speaker change.
        let words: [TimedWord] = [
            .init(word: "We", start: 0.0, end: 0.3),
            .init(word: "should", start: 0.3, end: 0.7),
            .init(word: "ship", start: 0.7, end: 1.1),
            .init(word: "today.", start: 1.1, end: 1.5),
            .init(word: "I", start: 2.2, end: 2.4),
            .init(word: "agree", start: 2.4, end: 2.8),
            .init(word: "with", start: 2.8, end: 3.1),
            .init(word: "that", start: 3.1, end: 3.4),
            .init(word: "plan.", start: 3.4, end: 3.9),
        ]
        let combined = TranscriptSegment(
            start: 0.0, end: 3.9, text: "We should ship today. I agree with that plan.", language: "en", words: words
        )
        let turns: [SpeakerLabels.Turn] = [
            .init(start: 0.0, end: 1.7, speaker: 0),
            .init(start: 2.0, end: 4.0, speaker: 1),
        ]
        let split = SpeakerLabels.assign(turns, to: [combined])
        XCTAssertEqual(split.count, 2)
        XCTAssertEqual(split.map(\.text), ["We should ship today.", "I agree with that plan."])
        XCTAssertEqual(split.map(\.speaker), [0, 1])
        XCTAssertEqual(split[0].end, 1.5, accuracy: 0.001)
        XCTAssertEqual(split[1].start, 2.2, accuracy: 0.001)

        // A 1-word diarization blip inside one speaker's turn is absorbed rather than shredding the sentence.
        let blipTurns: [SpeakerLabels.Turn] = [
            .init(start: 0.0, end: 1.0, speaker: 0),
            .init(start: 1.0, end: 1.3, speaker: 1),
            .init(start: 1.3, end: 4.0, speaker: 0),
        ]
        let keptWhole = SpeakerLabels.assign(blipTurns, to: [combined])
        XCTAssertEqual(keptWhole.count, 1)
        XCTAssertEqual(keptWhole[0].speaker, 0)

        // Transient words are omitted from JSON and ignored by Equatable.
        let encoded = try JSONEncoder().encode(split[0])
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(json.contains("\"words\""), "Transient word timings must not change transcript JSON")
        let decoded = try JSONDecoder().decode(TranscriptSegment.self, from: encoded)
        XCTAssertEqual(decoded, split[0])

        // Pre-existing speaker labels on non-split segments are still reassigned normally.
        let preLabeled = TranscriptSegment(start: 0.0, end: 1.5, text: "Hello.", language: "en", speaker: 9)
        XCTAssertEqual(SpeakerLabels.assign([.init(start: 0.0, end: 2.0, speaker: 0)], to: [preLabeled]).first?.speaker, 0)
    }

    /// The lag search and frame energies run on every core; each must give the same bits as one thread summing in order.
    func testOwnVoiceMathMatchesTheSequentialVersion() throws {
        var state: UInt64 = 42
        func random() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24)
        }
        var found = 0
        for run in 0..<40 {
            let frames = [500, 3_000, 9_000][run % 3] + Int(random() * 900)
            let shift = Int(random() * 340) - 170
            let window = [3_000, 260, 400][run % 3]
            var mix = (0..<frames).map { ((($0 / (50 + run)) % 3 == 0) ? 0.05 : 0.001) * (0.5 + random()) }
            if run % 7 == 0 { mix = [Float](repeating: 0, count: frames) }
            let microphone = (0..<frames).map { frame -> Float in
                let source = frame + shift
                return mix.indices.contains(source) ? mix[source] * (0.2 + 0.1 * random()) : (run % 3 == 0 ? 0 : random() * 1e-6)
            }
            let lag = OwnVoice.lag(of: microphone, in: mix, frames: window)
            let reference = SequentialOwnVoice.scores(of: microphone, in: mix, frames: window)
            XCTAssertEqual(lag, SequentialOwnVoice.lag(reference), "Run \(run)")
            XCTAssertEqual(OwnVoice.lagScores(of: microphone, in: mix, frames: window)?.map(\.bitPattern),
                           reference?.map { ($0 ?? .nan).bitPattern }, "Run \(run)")
            if lag != nil { found += 1 }
            let samples = (0..<(Int(random() * 5_000) + run)).map { _ in random() * 2 - 1 }
            XCTAssertEqual(OwnVoice.energies(of: samples).map(\.bitPattern), SequentialOwnVoice.energies(of: samples).map(\.bitPattern))
        }
        XCTAssertGreaterThan(found, 20, "Most runs must find a lag, or the comparison checks only nil")

        // Enough frames for several parallel chunks, read in uneven pieces across several small blocks, as from a decoder.
        let samples = (0..<(OwnVoice.frameSamples * 1_300 + 77)).map { _ in random() * 2 - 1 }
        let expected = SequentialOwnVoice.energies(of: samples).map(\.bitPattern)
        XCTAssertEqual(OwnVoice.energies(of: samples).map(\.bitPattern), expected)
        var streamed = OwnVoice.FrameEnergies(blockFrames: 97)
        var start = 0
        try samples.withUnsafeBufferPointer { all in
            let base = try XCTUnwrap(all.baseAddress)
            while start < all.count {
                let count = min(all.count - start, 1 + Int(random() * 900))
                streamed.append(UnsafeBufferPointer(start: base + start, count: count))
                start += count
            }
        }
        XCTAssertEqual(streamed.finish().map(\.bitPattern), expected)
    }

    func testCacheReuseInvalidationAndFailedDetection() async throws {
        let folder = temporaryRoot()
        let audio = folder.appendingPathComponent("audio.m4a")
        let cache = folder.appendingPathComponent("speaker_turns.json")
        try Data([1]).write(to: audio)
        let segments = [TranscriptSegment(start: 0, end: 2, text: "Hello", language: "en")]
        let turns = [SpeakerLabels.Turn(start: 0, end: 2, speaker: 0)]
        let first = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) { turns }
        XCTAssertEqual(first.first?.speaker, 0)
        XCTAssertTrue(SpeakerLabels.hasValidCache(for: audio))
        let cached = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) {
            XCTFail("Matching audio must reuse saved speaker turns")
            throw Failure.detection
        }
        XCTAssertEqual(first, cached)
        let originalCache = try Data(contentsOf: cache)
        try Data([1, 2]).write(to: audio)
        XCTAssertFalse(SpeakerLabels.hasValidCache(for: audio))
        do {
            _ = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) { throw Failure.detection }
            XCTFail("Changed audio must rerun detection")
        } catch Failure.detection {}
        XCTAssertEqual(try Data(contentsOf: cache), originalCache)
        // One malformed turn must not drop the valid labels, and what is saved must be reusable.
        let updated = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) {
            [.init(start: .nan, end: 1, speaker: 0), .init(start: 0, end: 2, speaker: 1), .init(start: 2, end: 1, speaker: 0)]
        }
        XCTAssertEqual(updated.first?.speaker, 1)
        let reused = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) {
            XCTFail("Saved valid turns must be reused")
            throw Failure.detection
        }
        XCTAssertEqual(reused, updated)
        // Detection with no usable turn is a failure the user is told about, not an empty result saved for re-runs.
        let savedCache = try Data(contentsOf: cache)
        try Data([1, 2, 3]).write(to: audio)
        do {
            _ = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) {
                [.init(start: .nan, end: 1, speaker: 0)]
            }
            XCTFail("Only invalid turns must fail detection")
        } catch MeetingActionError.invalidMeeting {}
        XCTAssertEqual(try Data(contentsOf: cache), savedCache)
        try Data("broken cache".utf8).write(to: cache)
        let repaired = try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) { turns }
        XCTAssertEqual(repaired, first)
        try FileManager.default.removeItem(at: cache)
        let task = Task {
            try await SpeakerLabels.run(audioURL: audio, segments: segments, enabled: true) {
                withUnsafeCurrentTask { $0?.cancel() }
                return turns
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled detection must not publish a cache")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    /// Runs Parakeet, SpeakerKit, and the You label on a meeting folder in the order ProcessingQueue does. The folder holds a
    /// screen recording with its microphone file, or an audio-only recording; prints each line with its label.
    func testRealOwnVoiceLabel() async throws {
        guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_OWN_VOICE_CHECK"] else {
            throw XCTSkip("Set BETTER_MEETING_OWN_VOICE_CHECK to a disposable meeting folder for local model verification")
        }
        let folder = URL(fileURLWithPath: path)
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/speaker-check")
        let transcriber = LocalTranscriber(downloadBase: root)
        let recording = MeetingArtifacts.recordingURL(in: folder)
        let audio = MeetingAudio(url: recording)
        let segments = try await transcriber.transcribe(
            audioURL: folder.appendingPathComponent("audio.m4a"), audio: audio, languages: ["en"], hints: "",
            settings: SpeechSettings(engine: .parakeet), audioReady: nil) { _ in }
        let turns = try await transcriber.detectSpeakers(audio: audio) { _ in }
        let labeled = try await OwnVoice.label(SpeakerLabels.assign(turns, to: segments), folder: folder) { try await audio.load() }
        for segment in labeled {
            print(String(format: "Own voice check: %6.2f %@: %@", segment.start, segment.speakerLabel ?? "-", segment.text))
        }
        XCTAssertTrue(labeled.contains { $0.you == true }, "No speaker was labeled You")
    }

    func testRealSpeakerDetection() async throws {
        guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_SPEAKER_CHECK"] else {
            throw XCTSkip("Set BETTER_MEETING_SPEAKER_CHECK to disposable speech audio for local model verification")
        }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/speaker-check")
        let turns = try await LocalTranscriber(downloadBase: root).detectSpeakers(audio: MeetingAudio(url: URL(fileURLWithPath: path))) { _ in }
        XCTAssertFalse(turns.isEmpty)
        XCTAssertTrue(turns.allSatisfy(\.isValid))
        print("Speaker check: \(Set(turns.map(\.speaker)).count) speakers, \(turns.count) turns")
    }
}

/// The single-threaded lag search and frame energies that OwnVoice replaced, kept to check that the results did not change.
private enum SequentialOwnVoice {
    static func lag(_ scores: [Float?]?) -> Int? {
        var best: (lag: Int, score: Float)?
        guard let scores else { return nil }
        for (index, score) in scores.enumerated() {
            guard let score else { continue }
            if score > best?.score ?? -.infinity { best = (index - OwnVoice.maximumLagFrames, score) }
        }
        guard let best, best.score >= 0.3 else { return nil }
        return best.lag
    }

    /// One score per lag, nil where the old loop skipped the lag.
    static func scores(of microphone: [Float], in mix: [Float], frames: Int) -> [Float?]? {
        let floor: Float = 1e-10
        let start = loudestWindow(of: microphone, frames: frames)
        let a = microphone[start..<min(microphone.count, start + frames)].map { log10($0 + floor) }
        let mixStart = max(0, start - OwnVoice.maximumLagFrames)
        guard mixStart < mix.count else { return nil }
        let b = mix[mixStart..<min(mix.count, start + frames + OwnVoice.maximumLagFrames)].map { log10($0 + floor) }
        let offset = start - mixStart
        return (-OwnVoice.maximumLagFrames...OwnVoice.maximumLagFrames).map { lag in
            var pairs: [(Float, Float)] = []
            for index in a.indices where index + offset + lag >= 0 && index + offset + lag < b.count {
                pairs.append((a[index], b[index + offset + lag]))
            }
            guard pairs.count >= 250 else { return nil }
            return correlation(pairs)
        }
    }

    private static func loudestWindow(of energies: [Float], frames: Int) -> Int {
        guard energies.count > frames else { return 0 }
        let step = Int(OwnVoice.framesPerSecond) * 60
        var sum = energies[0..<frames].reduce(0, +)
        var best = (start: 0, sum: sum)
        var start = 0
        while start + step + frames <= energies.count {
            sum += energies[(start + frames)..<(start + frames + step)].reduce(0, +)
            sum -= energies[start..<(start + step)].reduce(0, +)
            start += step
            if sum > best.sum { best = (start, sum) }
        }
        return best.start
    }

    private static func correlation(_ pairs: [(Float, Float)]) -> Float? {
        let count = Float(pairs.count)
        let meanA = pairs.reduce(0) { $0 + $1.0 } / count
        let meanB = pairs.reduce(0) { $0 + $1.1 } / count
        var covariance: Float = 0, varianceA: Float = 0, varianceB: Float = 0
        for (a, b) in pairs {
            covariance += (a - meanA) * (b - meanB)
            varianceA += (a - meanA) * (a - meanA)
            varianceB += (b - meanB) * (b - meanB)
        }
        guard varianceA > 0, varianceB > 0 else { return nil }
        return covariance / (varianceA * varianceB).squareRoot()
    }

    static func energies(of samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count - OwnVoice.frameSamples + 1, by: OwnVoice.frameSamples).map { start in
            var sum: Float = 0
            for index in start..<(start + OwnVoice.frameSamples) { sum += samples[index] * samples[index] }
            return sum / Float(OwnVoice.frameSamples)
        }
    }
}
