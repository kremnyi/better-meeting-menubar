import XCTest
@testable import BetterMeetingApp

final class MeetingSearchTests: XCTestCase {
    private var root: URL!
    private let library = MeetingLibrary()

    override func setUp() { root = makeTempRoot("MeetingSearch") }
    override func tearDown() { removeTempRoot(root) }

    /// Older numbers are older meetings, so a tie on score shows as the newer meeting first.
    @discardableResult
    private func make(_ title: String, _ lines: [String] = [], day: Int = 0, calendar: String? = nil) throws -> MeetingHistoryItem {
        let date = Date(timeIntervalSince1970: 1_790_000_000 + Double(day) * 86_400)
        let folder = try MeetingArtifacts.createDirectory(in: root, title: title, recordedAt: date)
        let segments = lines.enumerated().map { TranscriptSegment(start: Double($0.offset) * 10, end: Double($0.offset) * 10 + 5, text: $0.element, language: nil) }
        try MeetingArtifacts.write(title: title, recordedAt: date, duration: 600, segments: segments, to: folder)
        if let calendar {
            try Data("{\"schemaVersion\":1,\"event\":{\"title\":\"\(calendar)\",\"attendees\":[]}}".utf8)
                .write(to: folder.appendingPathComponent("calendar.json"))
        }
        return try XCTUnwrap(MeetingArtifacts.savedMeeting(in: folder))
    }

    private func titles(_ query: String, in meetings: [MeetingHistoryItem]) -> [String] {
        library.search(meetings.sorted { $0.recordedAt > $1.recordedAt }, query: query).map(\.title)
    }

    func testInflectedFormsMatchInUkrainianRussianAndEnglish() throws {
        let all = [try make("A", ["Наступної зустрічі обговоримо бюджет"], day: 1),
                   try make("B", ["Назначили встречи на пятницу"], day: 2),
                   try make("C", ["The call was scheduled for Monday"], day: 3),
                   try make("D", ["п'ять cafés"], day: 4)]
        XCTAssertEqual(titles("зустріч", in: all), ["A"])
        XCTAssertEqual(titles("ЗУСТРІЧАМИ", in: all), ["A"])
        XCTAssertEqual(titles("встреча", in: all), ["B"])
        XCTAssertEqual(titles("schedule", in: all), ["C"])
        XCTAssertEqual(titles("Scheduling", in: all), ["C"])
        XCTAssertEqual(titles("пять cafe\u{301}s", in: all), ["D"])
        XCTAssertEqual(titles("погода", in: all), [], "A different word must not match")
        // Accents and case are ignored: "й" and "ї" fold to "и" and "і".
        XCTAssertEqual(titles("ВСТРЕЧИ", in: all), ["B"])
    }

    func testTheWordBeingTypedMatchesByPrefix() throws {
        let all = [try make("A", ["Наступної зустрічі обговоримо бюджет"]), try make("B", ["meetings every week"], day: 1)]
        XCTAssertEqual(titles("зуст", in: all), ["A"])
        XCTAssertEqual(titles("бюджет зустр", in: all), ["A"])
        XCTAssertEqual(titles("meetin", in: all), ["B"])
    }

    func testAFinishedWordDoesNotMatchAShortWordItStartsWith() throws {
        let all = [try make("A", ["Mark joined late"]), try make("B", ["The marketing plan"], day: 1)]
        XCTAssertEqual(titles("marketing", in: all), ["B"], "\"mark\" is a different word, not an unfinished \"marketing\"")
    }

    func testTypoFallbackOnlyForLongWordsWithFewMatches() throws {
        var all = [try make("Schedule", ["we will schedule it"]), try make("Plan", ["the plan is ready"], day: 1)]
        XCTAssertEqual(titles("shedule", in: all), ["Schedule"], "One missing letter in a rare long word")
        XCTAssertEqual(titles("shedulle", in: all), [], "Two edits are too far")
        XCTAssertEqual(titles("plax", in: all), [], "Short words get no typo match")

        // Three meetings already have the exact word, so a near-miss spelling is not pulled in.
        all += [try make("B1", ["budget"], day: 2), try make("B2", ["budget"], day: 3), try make("B3", ["budget"], day: 4),
                try make("Typo", ["budgat"], day: 5)]
        XCTAssertEqual(Set(titles("budget", in: all)), ["B1", "B2", "B3"])
        XCTAssertEqual(titles("budgat", in: all).first, "Typo", "The exact spelling ranks above its typo matches")
    }

    func testRankingTitleBeforeBodyAndMoreHitsHigher() throws {
        // The title meeting is older and has the same length, so only the weight can put it first.
        let all = [try make("Roadmap", ["we met and talked about plans"], day: 1),
                   try make("Weekly", ["we met and talked about roadmap"], day: 2),
                   try make("Sync", ["we met and talked about plans"], day: 3, calendar: "Roadmap"),
                   try make("Ten", ["roadmap roadmap roadmap roadmap roadmap"], day: 4)]
        let ranked = titles("roadmap", in: all)
        XCTAssertEqual(Set(ranked), ["Roadmap", "Weekly", "Sync", "Ten"])
        XCTAssertLessThan(try XCTUnwrap(ranked.firstIndex(of: "Roadmap")), try XCTUnwrap(ranked.firstIndex(of: "Sync")), "Title above calendar")
        XCTAssertLessThan(try XCTUnwrap(ranked.firstIndex(of: "Sync")), try XCTUnwrap(ranked.firstIndex(of: "Weekly")), "Calendar above transcript")

        let counts = [try make("Once", ["we talked about the launch"], day: 5), try make("Often", ["launch launch launch launch"], day: 6)]
        XCTAssertEqual(titles("launch", in: counts), ["Often", "Once"])
    }

    func testExactPhraseRanksFirstAndQuotesRequireIt() throws {
        let all = [try make("Scattered", ["the date of the launch", "launch plan", "a new day", "launch launch plan date plan launch"], day: 2),
                   try make("Phrase", ["we fixed the launch date today"], day: 1),
                   try make("Other", ["something else entirely"], day: 3)]
        XCTAssertEqual(titles("launch date", in: all), ["Phrase", "Scattered"], "The phrase wins although the other meeting repeats the words")
        XCTAssertEqual(titles("\"launch date\"", in: all), ["Phrase"])
        XCTAssertEqual(titles("«launch dates»", in: all), ["Phrase"], "A phrase matches inflected words in order")
        XCTAssertEqual(titles("\"date launch\"", in: all), [])
    }

    /// A word found nowhere empties the results, as the substring search did, so the menu never shows unrelated meetings.
    func testEveryWordMustMatch() throws {
        let all = [try make("A", ["we agreed the budget"]), try make("B", ["lunch menu"], day: 1)]
        XCTAssertEqual(titles("budget agreed", in: all), ["A"])
        XCTAssertEqual(titles("budget pineapple", in: all), [])
    }

    func testIndexIsRebuiltWhenATranscriptChanges() throws {
        let meeting = try make("Call", ["first topic"])
        XCTAssertEqual(titles("second", in: [meeting]), [])
        let file = meeting.folderURL.appendingPathComponent("transcript.md")
        try (try String(contentsOf: file, encoding: .utf8) + "[00:00:20] second topic added\n").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(titles("second", in: [meeting]), ["Call"])
        XCTAssertEqual(titles("first", in: [meeting]), ["Call"])

        // A paragraph edited between ranking and reading must use the new bytes and the preceding timestamp.
        let query = try XCTUnwrap(library.ranked([meeting], query: "second topic").query)
        let edited = Data("\u{feff}Title\r\n## Transcript\r\n[00:02:09] résumé\r\nSecond topic changed".utf8)
        let passages = library.passages(in: edited, for: meeting, matching: query, limit: 3)
        XCTAssertEqual(passages.first?.time, 129)
        XCTAssertEqual(passages.first?.text, "Second topic changed")
    }

    /// The menu searches on every keystroke: after the first search, the library must not tokenize again.
    /// Release build, 300 meetings: cold 1.5 s on all cores, 18 ms a keystroke. This smaller test is for a debug build.
    func testWarmSearchOverManyLongMeetingsIsFast() throws {
        // Real speech reuses about 2,500 distinct words in a 2-hour meeting; the whole library knows about 30,000.
        let syllables = ["ко", "ма", "ри", "ту", "ве", "на", "ст", "ль", "по", "до", "ра", "ні", "ка", "bu", "dg", "et", "sch", "ed", "ul"]
        let endings = ["", "і", "ами", "ого", "ing", "ed"]
        var generator = SystemRandomNumberGenerator()
        let library30k = (0..<30_000).map { _ in
            (0..<Int.random(in: 2...4, using: &generator)).map { _ in syllables.randomElement(using: &generator)! }.joined() + endings.randomElement(using: &generator)!
        } + ["зустріч", "бюджет", "schedule"]
        var meetings: [MeetingHistoryItem] = []
        for index in 0..<60 {
            let words = (0..<2_500).map { _ in library30k.randomElement(using: &generator)! } + ["зустріч", "бюджет", "schedule"]
            let lines = (0..<600).map { _ in (0..<30).map { _ in words.randomElement(using: &generator)! }.joined(separator: " ") }
            meetings.append(try make("Meeting \(index)", lines, day: index))
        }
        meetings.sort { $0.recordedAt > $1.recordedAt }
        let clock = ContinuousClock()
        let cold = clock.measure { _ = library.search(meetings, query: "зустрічі") }
        var warm = Duration.zero
        for query in ["з", "зу", "зустр", "зустріч бюджет", "\"зустріч бюджет\"", "schedul", "shedule"] {
            let time = clock.measure { _ = library.search(meetings, query: query) }
            print("warm \(query): \(time)")
            warm += time
        }
        let found = library.ranked(meetings, query: "зустріч бюджет")
        let markdown = try Data(contentsOf: meetings[0].folderURL.appendingPathComponent("transcript.md"))
        let passages = clock.measure { _ = library.passages(in: markdown, for: meetings[0], matching: found.query!, limit: 3) }
        print("passages in one transcript: \(passages)")
        print("search 60 meetings x ~18000 words: cold \(cold), seven warm queries \(warm)")
        XCTAssertLessThan(warm, .seconds(1.5), "Seven keystrokes over a cached index; a re-tokenizing search takes seconds")
    }

    /// The index uses the fast byte scanner and queries use forEachToken: both must make the same words.
    func testIndexScannerMakesTheSameWordsAsQueries() {
        let samples = [
            "Зустріч о 5 µs", "Ёлка Йод Їжак Ґанок Єва ЎЪЫЭ", "п'ять 'quoted' rock'", "café naïve Ärger straße",
            "100 \u{2126}, 300 \u{212A}, 1 \u{212B}", "«Привіт» — так… “ok”\u{A0}x", "emoji 😀 中文 e\u{301}",
            "ǅµʼ ЄЅé", "MIXEDcase Zoom-call_2026 ½ ² ª", "[00:02:05] [uk] Ще раз",
        ]
        for text in samples {
            var indexed: [String] = []
            var scratch: [UInt8] = []
            var copy = text
            copy.withUTF8 { MeetingSearch.scanUTF8($0, scratch: &scratch) { indexed.append(String(decoding: $0, as: UTF8.self)) } }
            var queried: [String] = []
            MeetingSearch.forEachToken(in: text) { queried.append(String(decoding: $0, as: UTF8.self)) }
            XCTAssertEqual(indexed, queried, text)
        }
    }

    func testParallelLibraryScanAndBackgroundSearchWarmup() throws {
        var created: [MeetingHistoryItem] = []
        for index in 0..<12 {
            created.append(try make("Sync \(index)", ["Agenda item \(index) budget review"], day: index))
        }
        let scanned = try library.meetings(in: root)
        XCTAssertEqual(scanned.count, 12)
        XCTAssertEqual(scanned.first?.title, "Sync 11", "Parallel scan must keep newest-first order")
        XCTAssertTrue(scanned.allSatisfy { $0.totalBytes > 0 }, "Folder sizes measured outside lock must be populated")

        library.warmSearchIndex(for: scanned)
        XCTAssertEqual(library.search(scanned, query: "agenda item 7").map(\.title), ["Sync 7"])
    }
}
