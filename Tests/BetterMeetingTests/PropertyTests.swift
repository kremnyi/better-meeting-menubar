import Foundation
import XCTest
@testable import BetterMeetingApp

/// Seeded random checks of the pure rules behind past fixes. A failure prints its seed, so it can be replayed.
final class PropertyTests: XCTestCase {
    private let runs = 2_000
    private let languages = ["uk", "ru", "en"]

    // MARK: Multi-pass merge (4ceb61f linear sweep, 274b3ae and 38ad2c9 short lines and repeated tails)

    func testMergeOutputIsASubsetOfTheSpeechInputInEndOrder() {
        forEachSeed { seed, rng in
            let input = randomSegments(&rng)
            let speech = TranscriptionPasses.withoutSilence(input, noSpeechThreshold: 0.6, logProbThreshold: -1)
            let merged = TranscriptionPasses.merge(input, noSpeechThreshold: 0.6, logProbThreshold: -1)
            XCTAssertEqual(merged.isEmpty, speech.isEmpty, "seed \(seed)")
            for line in merged {
                XCTAssertTrue(speech.contains(line), "seed \(seed): merge invented or kept a silent line \(line)")
            }
            // Every pick ends past the cursor, so ends rise strictly and no line repeats.
            for (previous, next) in zip(merged, merged.dropFirst()) {
                XCTAssertLessThan(previous.end, next.end, "seed \(seed)")
            }
        }
    }

    func testMergeKeepsEveryLineOfOneLanguageWithoutOverlaps() {
        forEachSeed { seed, rng in
            let language = languages[Int.random(in: 0..<languages.count, using: &rng)]
            var time = Double(Int.random(in: 0...10, using: &rng)) / 4
            var input: [ScoredSegment] = []
            for _ in 0..<Int.random(in: 1...20, using: &rng) {
                time += Double(Int.random(in: 0...8, using: &rng)) / 4
                let end = time + Double(Int.random(in: 1...24, using: &rng)) / 4
                input.append(segment(time, end, language, score: -Float.random(in: 0...0.9, using: &rng)))
                time = end
            }
            XCTAssertEqual(TranscriptionPasses.merge(input.shuffled(using: &rng)), input, "seed \(seed)")
        }
    }

    func testMergeDoesNotDependOnPassOrderWhenStartsAndScoresDiffer() {
        forEachSeed { seed, rng in
            var input = randomSegments(&rng)
            var starts = Set<Double>(), scores = Set<Float>()
            input = input.filter { starts.insert($0.start).inserted && scores.insert($0.score).inserted }
            XCTAssertEqual(
                TranscriptionPasses.merge(input), TranscriptionPasses.merge(input.shuffled(using: &rng)), "seed \(seed)"
            )
        }
    }

    /// Every input of up to three lines on a small grid, so the merge rules hold for all of them, not only for samples.
    func testMergeInvariantsHoldForEverySmallInput() {
        var alphabet: [ScoredSegment] = []
        for start in [0, 0.5, 1, 1.5, 2, 3.25] {
            for length in [0.25, 1, 2, 3.5] {
                for language in ["uk", "ru"] {
                    for score: Float in [-0.1, -0.5] { alphabet.append(segment(start, start + length, language, score: score)) }
                }
            }
        }
        var checked = 0
        func check(_ input: [ScoredSegment]) {
            checked += 1
            let merged = TranscriptionPasses.merge(input)
            XCTAssertEqual(merged.isEmpty, input.isEmpty, "\(input)")
            XCTAssertTrue(merged.allSatisfy(input.contains), "\(input)")
            XCTAssertTrue(zip(merged, merged.dropFirst()).allSatisfy { $0.end < $1.end }, "\(input)")
            // Lines starting within 2 s compete as versions of the same speech, so the first pick starts in that window.
            if let first = input.map(\.start).min(), let pick = merged.first?.start {
                XCTAssertTrue(pick >= first && pick <= first + 2, "\(input)")
            }
        }
        for a in alphabet.indices {
            check([alphabet[a]])
            for b in a..<alphabet.count {
                check([alphabet[a], alphabet[b]])
                for c in b..<alphabet.count { check([alphabet[a], alphabet[b], alphabet[c]]) }
            }
        }
        XCTAssertGreaterThan(checked, 100_000)
    }

    /// Counterexample to "merge never drops a line no other line overlaps": the 2 s window treats close lines in
    /// different languages as versions of one sentence, so the less confident one goes even without overlap.
    func testMergeDropsALessConfidentLineThatAnotherLanguageFollowsClosely() {
        let early = segment(0, 0.25, "uk", score: -0.5), late = segment(0.5, 0.75, "ru", score: -0.1)
        XCTAssertEqual(TranscriptionPasses.merge([early, late]), [late])
        XCTAssertEqual(TranscriptionPasses.merge([early, segment(2, 2.25, "ru", score: -0.1)]), [segment(2, 2.25, "ru", score: -0.1)])
        XCTAssertEqual(TranscriptionPasses.merge([early, segment(2.25, 2.5, "ru", score: -0.1)]).count, 2, "Past the window, both stay")
    }

    func testReadableTimeoutNeverDropsBelowFiveMinutesAndGrowsWithLength() {
        forEachSeed { seed, rng in
            let short = Double.random(in: -60...20_000, using: &rng), long = short + Double.random(in: 0...20_000, using: &rng)
            XCTAssertGreaterThanOrEqual(AudioExtractor.readableTimeout(recorded: short), .seconds(300), "seed \(seed)")
            XCTAssertLessThanOrEqual(
                AudioExtractor.readableTimeout(recorded: short), AudioExtractor.readableTimeout(recorded: long), "seed \(seed)"
            )
        }
    }

    func testSilenceFilterIsIdempotentAndMonotone() {
        forEachSeed { seed, rng in
            let input = randomSegments(&rng)
            let low = Float.random(in: 0...1, using: &rng), high = Float.random(in: low...1, using: &rng)
            let once = TranscriptionPasses.withoutSilence(input, noSpeechThreshold: low, logProbThreshold: -1)
            XCTAssertEqual(TranscriptionPasses.withoutSilence(once, noSpeechThreshold: low, logProbThreshold: -1), once, "seed \(seed)")
            let looser = TranscriptionPasses.withoutSilence(input, noSpeechThreshold: high, logProbThreshold: -1)
            XCTAssertTrue(once.allSatisfy(looser.contains), "seed \(seed): a higher threshold must keep more")
        }
    }

    // MARK: Speaker assignment (4ceb61f replaced a full scan with a binary search)

    func testSpeakerAssignmentMatchesTheFullScan() {
        forEachSeed { seed, rng in
            let turns = (0..<Int.random(in: 0...25, using: &rng)).map { _ in
                let start = Double(Int.random(in: -4...160, using: &rng)) / 4
                return SpeakerLabels.Turn(
                    start: start, end: start + Double(Int.random(in: -2...40, using: &rng)) / 4,
                    speaker: Int.random(in: -1...3, using: &rng)
                )
            }
            let segments = (0..<Int.random(in: 0...25, using: &rng)).map { index in
                let start = Double(Int.random(in: 0...160, using: &rng)) / 4
                return TranscriptSegment(
                    start: start, end: start + Double(Int.random(in: 0...40, using: &rng)) / 4,
                    text: "line \(index)", language: "en"
                )
            }
            let labeled = SpeakerLabels.assign(turns, to: segments)
            XCTAssertEqual(labeled.map(\.text), segments.map(\.text), "seed \(seed)")
            XCTAssertEqual(labeled.map(\.start), segments.map(\.start), "seed \(seed)")
            XCTAssertEqual(labeled.map(\.end), segments.map(\.end), "seed \(seed)")
            XCTAssertEqual(labeled.map(\.speaker), segments.map { fullScan(turns, $0) }, "seed \(seed)")
            XCTAssertEqual(
                SpeakerLabels.assign(turns.shuffled(using: &rng), to: segments).map(\.speaker), labeled.map(\.speaker),
                "seed \(seed): turn order must not matter"
            )
        }
    }

    // MARK: Language candidates

    func testLanguageCandidatesAreUniqueSupportedAndKeepOrder() {
        let pool = ["uk", "ru", "en", "de", "xx", "", "EN", "zz"]
        forEachSeed { seed, rng in
            let saved = (0..<Int.random(in: 0...8, using: &rng)).map { _ in pool[Int.random(in: 0..<pool.count, using: &rng)] }
            let result = TranscriptionLanguage.candidates(from: saved)
            XCTAssertFalse(result.isEmpty, "seed \(seed)")
            XCTAssertEqual(Set(result).count, result.count, "seed \(seed)")
            XCTAssertTrue(result.allSatisfy { TranscriptionLanguage(rawValue: $0) != nil }, "seed \(seed)")
            XCTAssertEqual(TranscriptionLanguage.candidates(from: result), result, "seed \(seed)")
            let supported = saved.filter { TranscriptionLanguage(rawValue: $0) != nil }
            if supported.isEmpty {
                XCTAssertEqual(result, TranscriptionLanguage.defaultCandidates, "seed \(seed)")
            } else {
                var seen = Set<String>()
                XCTAssertEqual(result, supported.filter { seen.insert($0).inserted }, "seed \(seed)")
            }
        }
    }

    // MARK: Join links (4ceb61f: only join paths on the service's own hosts count)

    func testJoinServiceNeedsTheServiceHostAndAJoinPath() {
        let hosts = ["zoom.us", "us02web.zoom.us", "evilzoom.us", "zoom.us.example.com", "meet.google.com",
                     "google.com", "teams.microsoft.com", "teams.live.com", "microsoft.com", "ZOOM.US"]
        let paths = ["/j/123", "/my/room", "/w/1", "/s/123", "/abc-defg-hij", "/", "",
                     "/l/meetup-join/19", "/meet/42", "/download"]
        let schemes = ["https", "http", "HTTPS", "zoommtg", "ftp"]
        forEachSeed { seed, rng in
            let host = hosts.randomElement(using: &rng)!, path = paths.randomElement(using: &rng)!
            let scheme = schemes.randomElement(using: &rng)!
            guard let url = URL(string: "\(scheme)://\(host)\(path)") else { return }
            guard let service = CalendarEvent.joinService(for: url) else { return }
            XCTAssertTrue(["https", "http"].contains(scheme.lowercased()), "seed \(seed): \(url)")
            let lowered = host.lowercased()
            switch service {
            case "Zoom": XCTAssertTrue(lowered == "zoom.us" || lowered.hasSuffix(".zoom.us"), "seed \(seed): \(url)")
            case "Google Meet": XCTAssertEqual(lowered, "meet.google.com", "seed \(seed)")
            case "Teams": XCTAssertTrue(["teams.microsoft.com", "teams.live.com"].contains(lowered), "seed \(seed)")
            default: XCTFail("seed \(seed): unknown service \(service)")
            }
            // Google Meet takes any path longer than "/", so meet.google.com/download counts; only Zoom and Teams check join paths.
            if service != "Google Meet" {
                XCTAssertFalse(["/", "", "/download", "/s/123"].contains(path), "seed \(seed): \(url) is not a join link")
            }
        }
    }

    // MARK: Calendar duplicates (4ceb61f: duplicate reminders collapse)

    func testCalendarDuplicatesCollapseToTheFirstOfEachMeeting() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var pool: [CalendarEvent] = []
        for title in ["Standup", "Review", "1:1"] {
            for slot in 0..<3 {
                for copy in 0..<3 {
                    pool.append(try calendarEventFixture(
                        id: "\(title)-\(slot)-\(copy)", date: start.addingTimeInterval(Double(slot) * 1_800), title: title
                    ))
                }
            }
        }
        forEachSeed { seed, rng in
            let events = (0..<Int.random(in: 0...12, using: &rng)).map { _ in pool.randomElement(using: &rng)! }
            let unique = CalendarEvent.withoutDuplicates(events)
            XCTAssertEqual(CalendarEvent.withoutDuplicates(unique).map(\.id), unique.map(\.id), "seed \(seed)")
            XCTAssertTrue(unique.map(\.id).allSatisfy(events.map(\.id).contains), "seed \(seed)")
            let key: (CalendarEvent) -> String = { "\($0.title)|\($0.scheduledStart)|\($0.scheduledEnd)" }
            XCTAssertEqual(Set(unique.map(key)), Set(events.map(key)), "seed \(seed): every meeting stays once")
            XCTAssertEqual(Set(unique.map(key)).count, unique.count, "seed \(seed)")
            for event in unique {
                XCTAssertEqual(events.first { key($0) == key(event) }?.id, event.id, "seed \(seed): the first copy wins")
            }
        }
    }

    // MARK: Helpers

    private func forEachSeed(_ body: (UInt64, inout SeededGenerator) throws -> Void) rethrows {
        for seed in 1...UInt64(runs) {
            var rng = SeededGenerator(seed: seed)
            try body(seed, &rng)
        }
    }

    private func randomSegments(_ rng: inout SeededGenerator) -> [ScoredSegment] {
        (0..<Int.random(in: 0...24, using: &rng)).map { _ in
            let start = Double(Int.random(in: 0...120, using: &rng)) / 4
            return segment(
                start, start + Double(Int.random(in: 1...24, using: &rng)) / 4,
                languages[Int.random(in: 0..<languages.count, using: &rng)],
                score: -Float(Int.random(in: 0...20, using: &rng)) / 10,
                silence: Float(Int.random(in: 0...10, using: &rng)) / 10
            )
        }
    }

    private func segment(_ start: Double, _ end: Double, _ language: String, score: Float, silence: Float = 0) -> ScoredSegment {
        ScoredSegment(start: start, end: end, text: "\(language) \(start) \(score)", lang: language, score: score, nospeech: silence)
    }

    /// The rule before the binary search: total overlap per speaker, one clear winner or no label.
    private func fullScan(_ turns: [SpeakerLabels.Turn], _ segment: TranscriptSegment) -> Int? {
        var overlap: [Int: Double] = [:]
        for turn in turns where turn.isValid {
            let seconds = min(segment.end, turn.end) - max(segment.start, turn.start)
            if seconds > 0 { overlap[turn.speaker, default: 0] += seconds }
        }
        guard let best = overlap.values.max() else { return nil }
        let winners = overlap.filter { $0.value == best }
        return winners.count == 1 ? winners.first?.key : nil
    }
}

/// SplitMix64: small, fast, and the same sequence on every machine.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
