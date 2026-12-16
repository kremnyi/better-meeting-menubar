import Foundation
import XCTest

/// Repository rules that a scan can check, so they need no prose in AGENTS.md or CONTRIBUTING.md.
/// Each test reads the checked-out files; a change that breaks a rule fails `swift test` and CI.
final class RepositoryRulesTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func read(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }

    private func files(in folder: String, withExtension ext: String) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: Self.root.appendingPathComponent(folder).path)
            .filter { $0.hasSuffix(".\(ext)") }
            .sorted()
            .map { "\(folder)/\($0)" }
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(path).path)
    }

    // MARK: Privacy

    /// Recording and transcription stay on the Mac. Only the updater, model downloads, and links may use the network,
    /// so a new upload, telemetry call, or web request anywhere else fails here.
    func testOnlyTheUpdaterModelDownloadsAndLinksUseTheNetwork() throws {
        let networkUses = [
            "URLSession", "URLRequest", "NWConnection", "NWListener", "NWBrowser", "NWPathMonitor", "import Network",
            "WebSocket", "CFStream", "getStreamsToHost", "http://", "https://",
            "WhisperKit.download(", "AsrModels.download(", "AsrModels.downloadAndLoad(", "PyannoteConfig(",
            "ModelHub.loadModels(", "CtcModels.downloadAndLoad(",
        ]
        let allowed: [String: Set<String>] = [
            "AppUpdater.swift": ["import Network", "NWPathMonitor", "URLRequest", "https://"],
            "AboutView.swift": ["https://"],
            "UpdateOptionsView.swift": ["https://"],
            "LocalTranscriber.swift": [
                "WhisperKit.download(", "AsrModels.download(", "AsrModels.downloadAndLoad(", "PyannoteConfig(",
                "ModelHub.loadModels(", "CtcModels.downloadAndLoad(",
            ],
        ]
        var found: [String] = []
        for path in try files(in: "Sources/BetterMeetingApp", withExtension: "swift") {
            let name = String(path.dropFirst("Sources/BetterMeetingApp/".count))
            let code = String(SwiftSource.blankingComments(try read(path)))
            for use in networkUses where code.contains(use) && allowed[name]?.contains(use) != true {
                found.append("\(name): \(use)")
            }
        }
        XCTAssertEqual(found, [], "Recording and transcription stay local. Add a network use to this list only with a reason.")
    }

    /// Calendar data is read-only, and only the reader behind the Allow calendar access button asks for it.
    /// An EventKit write, a sign-in or subscription, a reminders or write-only prompt, or a second prompt fails here.
    func testCalendarIsReadOnlyAndOnlyOwnersRequestPermissions() throws {
        let forbidden = [
            "EKSpan", "span:", "saveCalendar(", "removeCalendar(", ".commit()", "saveReminder(", "removeReminder(",
            "EKEvent(eventStore:", "EKCalendar(for:", "requestWriteOnlyAccessToEvents", "requestFullAccessToReminders",
            "ASWebAuthenticationSession", "OAuth",
        ]
        let prompts: [String: String] = [
            "requestFullAccessToEvents": "CalendarIntegration.swift",
            "calendar.requestAccess()": "CalendarViews.swift",
            "CGRequestScreenCaptureAccess": "MeetingRecorder.swift",
            "AVCaptureDevice.requestAccess": "MeetingRecorder.swift",
        ]
        var found: [String] = []
        for path in try files(in: "Sources/BetterMeetingApp", withExtension: "swift") {
            let name = String(path.dropFirst("Sources/BetterMeetingApp/".count))
            let source = try read(path)
            // Words in UI text are fine, but a subscription URL lives in a string literal.
            let code = String(SwiftSource.blankingCommentsAndStrings(source))
            found += forbidden.filter(code.contains).map { "\(name): \($0)" }
            if String(SwiftSource.blankingComments(source)).contains("webcal:") { found.append("\(name): webcal:") }
            found += prompts.filter { code.contains($0.key) && $0.value != name }.map { "\(name): \($0.key)" }
        }
        XCTAssertEqual(found.sorted(), [], "Keep calendar access read-only and permission requests in their owners.")
    }

    func testExplicitAnimationsRespectReduceMotion() throws {
        let unguarded = #"(?:\.animation|\bwithAnimation)\s*(?:\((?!\s*(?:reduceMotion\s*\?\s*nil\s*:|nil\b))|\{)"#
        for path in try files(in: "Sources/BetterMeetingApp", withExtension: "swift") {
            let code = String(SwiftSource.blankingCommentsAndStrings(try read(path)))
            XCTAssertNil(code.range(of: unguarded, options: .regularExpression), "\(path): disable animations under Reduce Motion")
        }
    }

    func testAppAndWebsiteCreditBothProjects() throws {
        for path in ["Sources/BetterMeetingApp/AboutView.swift", "site/index.html"] {
            let text = try read(path)
            for credit in ["Bohdan Kremnyi", "github.com/GivenFLY/better-meeting", "Oleksii Moshura"] {
                XCTAssertTrue(text.contains(credit), "\(path) is missing \(credit)")
            }
        }
    }

    // MARK: Tests

    /// A test that checks nothing passes while proving nothing. Every test must assert, wait on an expectation,
    /// skip, or call a helper that does.
    func testEveryTestChecksSomething() throws {
        var functions: [(name: String, body: String)] = []
        for path in try files(in: "Tests/BetterMeetingTests", withExtension: "swift") {
            functions += SwiftSource.functions(in: try read(path))
        }
        let checks = ["XCTAssert", "XCTFail", "XCTUnwrap", "XCTExpectFailure", "XCTSkip", "fulfillment(of:", "wait(for:",
                      "#expect", "#require"]
        let calls = functions.map { function in
            Set(SwiftSource.calledNames(in: function.body))
        }
        var checking = Set<String>()
        var changed = true
        while changed {
            changed = false
            for (index, function) in functions.enumerated() where !checking.contains(function.name) {
                if !calls[index].isDisjoint(with: checking) || checks.contains(where: function.body.contains) {
                    checking.insert(function.name)
                    changed = true
                }
            }
        }
        let silent = functions.filter { $0.name.hasPrefix("test") && !checking.contains($0.name) }.map(\.name)
        XCTAssertFalse(functions.filter { $0.name.hasPrefix("test") }.isEmpty, "The scan found no tests")
        XCTAssertEqual(silent, [], "These tests check nothing")
    }

    func testTestsUseTempDefaultsAndStoppedModels() throws {
        let fixes = [
            "AppModel(": "makeModel(_:)", "UserDefaults(suiteName:": "makeTempDefaults(_:)", "UserDefaults.standard": "makeTempDefaults(_:)",
            ".documentDirectory": "makeTempRoot(_:)", "homeDirectoryForCurrentUser": "makeTempRoot(_:)", "NSHomeDirectory(": "makeTempRoot(_:)",
        ]
        var found: [String] = []
        for path in try files(in: "Tests/BetterMeetingTests", withExtension: "swift") where !path.hasSuffix("/TestSupport.swift") {
            let code = String(SwiftSource.blankingCommentsAndStrings(try read(path)))
            found += fixes.filter { code.contains($0.key) }.map { "\((path as NSString).lastPathComponent): use \($0.value), not \($0.key)" }
        }
        XCTAssertEqual(found.sorted(), [], "Tests must not touch the user's meetings, preferences or running timers")
    }

    // MARK: Website

    /// The landing page loads nothing from other hosts: no web fonts, scripts, styles, icons, or analytics.
    func testWebsiteLoadsNothingFromOtherHosts() throws {
        let page = try read("site/index.html")
        let external = #"=\s*["']?\s*(https?:)?//"#
        var loads = [#"\bsrc"#, #"url\(\s*["']?\s*(https?:)?//"#, "@import", #"<iframe\b"#].filter {
            page.range(of: $0 == #"\bsrc"# ? $0 + external : $0, options: [.regularExpression, .caseInsensitive]) != nil
        }
        // A canonical or alternate link names a page; it loads nothing.
        let metadata = #"\brel\s*=\s*["']?(canonical|alternate|author|me|license)\b"#
        loads += matches(of: #"(<link\b[^>]*>)"#, in: page).filter {
            $0.range(of: "href" + external, options: [.regularExpression, .caseInsensitive]) != nil
                && $0.range(of: metadata, options: [.regularExpression, .caseInsensitive]) == nil
        }
        XCTAssertEqual(loads, [], "The website must not load anything from another host")
    }

    /// Releases do not touch the page, so it must not show a version number.
    func testWebsiteShowsNoVersionNumber() throws {
        let page = try read("site/index.html")
            .replacingOccurrences(of: #"(?s)<svg\b.*?</svg>"#, with: "", options: [.regularExpression, .caseInsensitive])
        let plist = try XCTUnwrap(NSDictionary(contentsOf: Self.root.appendingPathComponent("App/Info.plist")))
        let version = try XCTUnwrap(plist["CFBundleShortVersionString"] as? String)
        XCTAssertFalse(page.contains(version), "The page names the current version \(version)")
        XCTAssertNil(page.range(of: #"\bv\d+\.\d+|\b0\.\d+\.\d+(b\d+)?\b"#, options: .regularExpression), "The page shows a version number")
    }

    /// The page and the README give the same Homebrew commands.
    func testWebsiteHomebrewCommandsMatchTheReadme() throws {
        func brewLines(_ text: String) -> [String] {
            text.components(separatedBy: .newlines).compactMap { line in
                let command = line.replacingOccurrences(of: #"^\s*\$?\s*"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                return command.hasPrefix("brew ") ? command : nil
            }
        }
        let html = try read("site/index.html")
        let pageCommands = Set(matches(of: #"(?s)<(?:code|pre)\b[^>]*>(.*?)</(?:code|pre)>"#, in: html).flatMap {
            brewLines($0.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&"))
        })
        let readme = try read("README.md")
        var readmeCommands = Set(matches(of: "`(brew [^`\n]+)`", in: readme))
        var fenced = false
        for line in readme.components(separatedBy: .newlines) {
            if line.hasPrefix("```") { fenced.toggle(); continue }
            if fenced { readmeCommands.formUnion(brewLines(line)) }
        }
        XCTAssertFalse(pageCommands.isEmpty, "The page shows no Homebrew command")
        XCTAssertEqual(pageCommands.subtracting(readmeCommands), [], "Update these commands in README.md and site/index.html together")
    }

    // MARK: Homebrew casks

    /// Homebrew must verify the download and install only on supported Macs, and neither installing nor zapping
    /// may weaken macOS security checks or delete meetings.
    func testCasksVerifyDownloadsAndNeverTouchMeetingsOrSecurityChecks() throws {
        let casks = try files(in: "Casks", withExtension: "rb")
        XCTAssertFalse(casks.isEmpty)
        for path in casks {
            let cask = try read(path)
            XCTAssertNotNil(cask.range(of: #"sha256 "[0-9a-f]{64}""#, options: .regularExpression), "\(path): pin the archive checksum")
            XCTAssertTrue(cask.contains("depends_on arch: :arm64"), "\(path): Apple silicon only")
            XCTAssertTrue(cask.contains("depends_on macos:"), "\(path): name the minimum macOS")
            XCTAssertTrue(cask.contains("auto_updates true"), "\(path): the app updates itself with Sparkle")
            XCTAssertTrue(cask.contains(#""~/Library/Caches/Better Meeting""#), "\(path): zap the MCP audio clips too")
            for forbidden in ["no_check", "quarantine", "xattr", "spctl", "codesign", "Documents", "Better Meetings"] {
                XCTAssertFalse(cask.contains(forbidden), "\(path) contains \(forbidden)")
            }
        }
    }

    /// Installed apps accept only updates signed for this key from this feed, so a change must be a deliberate edit here.
    func testUpdateKeyAndFeedStayPinned() throws {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: Self.root.appendingPathComponent("App/Info.plist")))
        XCTAssertEqual(plist["SUPublicEDKey"] as? String, "bV+KvsBh6+VG7x7ZGPKPkiVMvN+/JHLoR/YNS+fKlAY=")
        XCTAssertEqual(plist["SUFeedURL"] as? String, "https://raw.githubusercontent.com/kremnyi/better-meeting-menubar/main/appcast.xml")
        XCTAssertEqual(plist["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "com.kremnyi.bettermeeting")
        let prompts = (plist.allKeys.compactMap { $0 as? String }).filter { $0.hasSuffix("UsageDescription") }
        XCTAssertEqual(prompts.sorted(), ["NSCalendarsFullAccessUsageDescription", "NSMicrophoneUsageDescription",
                                          "NSScreenCaptureUsageDescription"])
        for prompt in prompts {
            XCTAssertFalse(try XCTUnwrap(plist[prompt] as? String).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    /// Stable versions read N.N.N and betas N.N.NbK. The beta cask never trails the stable one, and a higher version
    /// always has a higher build number, so Sparkle moves beta users on to the series-ending stable release.
    func testReleaseVersionsAndBuildNumbersOnlyMoveForward() throws {
        func rank(_ version: String) -> [Int] {
            let parts = version.split(separator: "b")
            return parts[0].split(separator: ".").compactMap { Int($0) } + [parts.count > 1 ? Int(parts[1]) ?? 0 : Int.max]
        }
        let stable = try XCTUnwrap(matches(of: #"version "([^"]+)""#, in: try read("Casks/better-meeting.rb")).first)
        let beta = try XCTUnwrap(matches(of: #"version "([^"]+)""#, in: try read("Casks/better-meeting@beta.rb")).first)
        XCTAssertFalse(stable.contains("b"), "The stable cask carries only stable releases")
        XCTAssertFalse(rank(beta).lexicographicallyPrecedes(rank(stable)), "The beta cask (\(beta)) trails the stable cask (\(stable))")

        let feed = try read("appcast.xml")
        var builds = feed.components(separatedBy: "<item>").dropFirst().compactMap { item -> (String, Int)? in
            guard let short = matches(of: "<sparkle:shortVersionString>([^<]+)<", in: item).first,
                  let build = matches(of: "<sparkle:version>([^<]+)<", in: item).first.flatMap({ Int($0) }) else { return nil }
            return (short, build)
        }
        XCTAssertFalse(builds.isEmpty, "The feed has no items")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: Self.root.appendingPathComponent("App/Info.plist")), format: nil) as? [String: Any])
        builds.append((try XCTUnwrap(plist["CFBundleShortVersionString"] as? String),
                       try XCTUnwrap((plist["CFBundleVersion"] as? String).flatMap { Int($0) })))
        for version in Set([stable, beta] + builds.map(\.0)) {
            XCTAssertEqual(matches(of: #"^(\d+\.\d+\.\d+(b\d+)?)$"#, in: version), [version], "\(version) is not N.N.N or N.N.NbK")
        }
        for a in builds {
            for b in builds where rank(b.0).lexicographicallyPrecedes(rank(a.0)) {
                XCTAssertGreaterThan(a.1, b.1, "\(a.0) needs a higher build number than \(b.0)")
            }
        }
    }

    // MARK: Documentation

    /// Paths, test filters, and environment variables named in the docs must exist, so a rename cannot leave
    /// instructions that point at nothing. CLAUDE.md stays a link to AGENTS.md, so the two cannot drift apart.
    func testDocsNameFilesTestsAndVariablesThatExist() throws {
        XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: Self.root.appendingPathComponent("CLAUDE.md").path),
                       "AGENTS.md", "CLAUDE.md must stay a link to AGENTS.md; a copy or a write through it loses one of them")
        let docs = ["AGENTS.md", "CONTRIBUTING.md", "README.md", "SECURITY.md"]
            + (try files(in: "docs", withExtension: "md"))
        let checkedFolders: Set<String> = ["Sources", "Tests", "scripts", "docs", "App", "Casks", ".github", "site", "Assets"]
        let code = try (files(in: "Sources/BetterMeetingApp", withExtension: "swift")
            + files(in: "Tests/BetterMeetingTests", withExtension: "swift")
            + files(in: "scripts", withExtension: "sh")
            + files(in: "scripts", withExtension: "swift")).map(read).joined(separator: "\n")
        let swiftNames = Set(try (files(in: "Sources/BetterMeetingApp", withExtension: "swift")
            + files(in: "Tests/BetterMeetingTests", withExtension: "swift")
            + files(in: "scripts", withExtension: "swift")).map { ($0 as NSString).lastPathComponent } + ["Package.swift"])
        let testNames = Set(try files(in: "Tests/BetterMeetingTests", withExtension: "swift").flatMap {
            matches(of: #"\b(?:func|class)\s+([A-Za-z_][A-Za-z0-9_]*)"#, in: try read($0))
        })
        // Bare names such as `build-app.sh` or `appcast.xml` must exist in one of these folders. Files the app
        // writes into a meeting folder are not repository files.
        let repoFileExtensions: Set<String> = ["md", "sh", "rb", "xml", "plist", "yml", "yaml"]
        let nameFolders = ["", "scripts", "Casks", "App", "docs", ".github/workflows", "site"]
        let runtimeNames: Set<String> = ["transcript.md"]

        var missing: [String] = []
        for doc in docs {
            let text = try read(doc)
            let folder = (doc as NSString).deletingLastPathComponent
            for span in matches(of: "`([^`\n]+)`", in: text) {
                let first = span.split(separator: "/").first.map(String.init) ?? ""
                if span.contains("/"), checkedFolders.contains(first), !span.contains(where: { "<>*$ ".contains($0) }) {
                    if !exists(span) { missing.append("\(doc): \(span)") }
                } else if span.hasSuffix(".swift"), !span.contains("/"), !span.contains(" "), !swiftNames.contains(span) {
                    missing.append("\(doc): \(span)")
                } else if !span.contains(where: { "/<>*$ ".contains($0) }), !runtimeNames.contains(span),
                          repoFileExtensions.contains((span as NSString).pathExtension),
                          !nameFolders.contains(where: { exists($0.isEmpty ? span : "\($0)/\(span)") || exists("\(folder)/\(span)") }) {
                    missing.append("\(doc): \(span)")
                }
            }
            for link in matches(of: #"\]\(([^)\s#]+)(?:#[^)]*)?\)"#, in: text)
            where !link.contains(":") && !exists(folder.isEmpty ? link : "\(folder)/\(link)") {
                missing.append("\(doc): \(link)")
            }
            for filter in matches(of: #"--filter\s+['"]?([A-Za-z0-9_|]+)"#, in: text) {
                for name in filter.split(separator: "|").map(String.init) where !testNames.contains(name) {
                    missing.append("\(doc): test \(name)")
                }
            }
            for variable in Set(matches(of: #"\b(BETTER_MEETING_[A-Z_]+)\b"#, in: text)) where !code.contains(variable) {
                missing.append("\(doc): \(variable)")
            }
        }
        XCTAssertEqual(missing, [], "Docs point at files, tests, or variables that do not exist")
    }

    private func matches(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }
}

/// Just enough Swift lexing to find function bodies: comments and string literals are blanked out, so braces and
/// words inside them neither count nor match.
enum SwiftSource {
    static func blankingComments(_ text: String) -> [Character] { blank(text, strings: false) }
    static func blankingCommentsAndStrings(_ text: String) -> [Character] { blank(text, strings: true) }

    /// Names written as calls, such as `check` in `check(value)`.
    static func calledNames(in body: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Za-z_][A-Za-z0-9_]*)\s*\("#) else { return [] }
        return regex.matches(in: body, range: NSRange(body.startIndex..., in: body)).compactMap {
            Range($0.range(at: 1), in: body).map { String(body[$0]) }
        }
    }

    static func functions(in text: String) -> [(name: String, body: String)] {
        let code = blank(text, strings: true)
        let source = String(code)
        guard let regex = try? NSRegularExpression(pattern: #"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)"#) else { return [] }
        let characters = Array(source.utf16)
        var result: [(String, String)] = []
        for match in regex.matches(in: source, range: NSRange(location: 0, length: characters.count)) {
            guard let nameRange = Range(match.range(at: 1), in: source) else { continue }
            var index = match.range.location + match.range.length
            guard let open = firstIndex(of: "(", in: characters, from: index), let close = matching(open, in: characters) else { continue }
            index = close + 1
            guard let brace = firstIndex(of: "{", in: characters, from: index), let end = matching(brace, in: characters) else { continue }
            let between = String(utf16CodeUnits: Array(characters[index..<brace]), count: brace - index)
            if between.contains("\n") && between.range(of: #"\b(func|var|let|case)\b|\}"#, options: .regularExpression) != nil { continue }
            let body = String(utf16CodeUnits: Array(characters[brace...end]), count: end - brace + 1)
            result.append((String(source[nameRange]), body))
        }
        return result
    }

    private static func firstIndex(of character: Character, in characters: [UInt16], from start: Int) -> Int? {
        let unit = character.utf16.first!
        return characters[start...].firstIndex(of: unit)
    }

    private static func matching(_ open: Int, in characters: [UInt16]) -> Int? {
        let opening = characters[open]
        let closing: UInt16 = opening == "(".utf16.first! ? ")".utf16.first! : "}".utf16.first!
        var depth = 0
        for index in open..<characters.count {
            if characters[index] == opening { depth += 1 }
            if characters[index] == closing {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    /// Replaces comments, and string literals when `strings` is true, with spaces. Newlines stay.
    private static func blank(_ text: String, strings: Bool) -> [Character] {
        var chars = Array(text)
        var i = 0
        func clear(_ from: Int, _ to: Int) {
            for k in from..<min(to, chars.count) where chars[k] != "\n" { chars[k] = " " }
        }
        func at(_ k: Int, _ s: String) -> Bool {
            k < chars.count && chars[k] == s.first && chars[k...].starts(with: s)
        }
        /// Returns the index after a string literal that starts at `start` (at its first `#` or quote).
        func skipString(_ start: Int) -> Int {
            var k = start
            var hashes = 0
            while k < chars.count, chars[k] == "#" { hashes += 1; k += 1 }
            let pounds = String(repeating: "#", count: hashes)
            let multiline = at(k, "\"\"\"")
            let quote = multiline ? "\"\"\"" : "\""
            let escape = "\\" + pounds
            let closing = quote + pounds
            k += quote.count
            while k < chars.count {
                if at(k, escape) {
                    let next = k + 1 + hashes
                    if next < chars.count, chars[next] == "(" {
                        k = skipCode(next + 1)
                    } else {
                        k = next + 1
                    }
                } else if at(k, closing) {
                    return k + quote.count + hashes
                } else if !multiline, chars[k] == "\n" {
                    return k
                } else {
                    k += 1
                }
            }
            return k
        }
        /// Skips code inside an interpolation up to its closing parenthesis, and returns the index after it.
        func skipCode(_ start: Int) -> Int {
            var k = start
            var depth = 0
            while k < chars.count {
                let c = chars[k]
                if c == "\"" || (c == "#" && (at(k, "#\"") || at(k, "##"))) {
                    k = skipString(k)
                    continue
                }
                if c == "(" { depth += 1 }
                if c == ")" {
                    if depth == 0 { return k + 1 }
                    depth -= 1
                }
                k += 1
            }
            return k
        }
        while i < chars.count {
            if chars[i] == "/", at(i, "//") {
                var end = i
                while end < chars.count, chars[end] != "\n" { end += 1 }
                clear(i, end)
                i = end
            } else if chars[i] == "/", at(i, "/*") {
                var depth = 0
                var end = i
                while end < chars.count {
                    if at(end, "/*") { depth += 1; end += 2; continue }
                    if at(end, "*/") { depth -= 1; end += 2; if depth == 0 { break }; continue }
                    end += 1
                }
                clear(i, end)
                i = end
            } else if chars[i] == "\"" || (chars[i] == "#" && (at(i, "#\"") || at(i, "##\""))) {
                let end = skipString(i)
                if strings { clear(i, end) }
                i = end
            } else {
                i += 1
            }
        }
        return chars
    }
}
