import Foundation

enum CallTranscript {
    /// Keep 50 levels per second so the first track's audio can be released before reading the second.
    struct Signal {
        private let levels: [Float]
        private let start: Int

        init(_ speech: SpeechWindows, start: Double) {
            levels = speech.energy.map { $0.squareRoot() }
            self.start = Int((start * OwnVoice.framesPerSecond).rounded())
        }

        func echoes(_ system: Signal, during line: TranscriptSegment) -> Bool {
            let first = Int(line.start * OwnVoice.framesPerSecond) - start
            let last = Int(line.end * OwnVoice.framesPerSecond) - start
            // Allow up to 400 ms for playback. Compare at least half a second of both tracks.
            for delay in 0...20 {
                let shift = start - system.start - delay
                let lower = max(0, first, -shift)
                let upper = min(levels.count, last, system.levels.count - shift)
                guard upper - lower >= 25 else { continue }
                if OwnVoice.correlation(levels, system.levels, shift: shift, range: lower..<upper) >= 0.55 { return true }
            }
            return false
        }

        /// Returns the estimated acoustic playback echo delay (in 20 ms frames, 0...20) when loud far-end
        /// playback visibly leaks into the microphone (speakers rather than headphones), or `nil` otherwise.
        /// Checks up to 12 evenly-spaced active 5-second windows so headphone calls skip AEC cleanly while
        /// talkative speakerphone calls still find far-end windows.
        func playbackEchoDelayFrames(of system: Signal) -> Int? {
            let window = 250  // 5 seconds
            guard levels.count >= 50, system.levels.count >= 50 else { return nil }
            var candidates: [Int] = []
            for offset in stride(from: 0, to: system.levels.count, by: window) {
                let end = min(system.levels.count, offset + window)
                let slice = system.levels[offset..<end]
                if slice.count(where: { $0 > 0.01 }) >= 25 {
                    candidates.append(offset)
                }
            }
            guard !candidates.isEmpty else { return nil }
            let probeCount = min(candidates.count, 12)
            let probes = (0..<probeCount).map { candidates[$0 * candidates.count / probeCount] }
            for sysStart in probes {
                let sysEnd = min(system.levels.count, sysStart + window)
                let micFirst = sysStart + system.start - start
                let micLast = sysEnd + system.start - start
                let overlapLow = max(0, micFirst)
                let overlapHigh = min(levels.count, micLast)
                guard overlapHigh - overlapLow >= 50,
                      levels[overlapLow..<overlapHigh].contains(where: { $0 > 0.004 }) else { continue }
                var best: (delay: Int, score: Float)?
                for delay in 0...20 {
                    let shift = start - system.start - delay
                    let lower = max(0, micFirst, -shift)
                    let upper = min(levels.count, micLast, system.levels.count - shift)
                    guard upper - lower >= 50 else { continue }
                    let score = OwnVoice.correlation(levels, system.levels, shift: shift, range: lower..<upper)
                    if score >= 0.55, score > (best?.score ?? -.infinity) {
                        best = (delay, score)
                    }
                }
                if let best { return best.delay }
            }
            return nil
        }
    }

    /// Turn the system track into a far-end reference on the microphone's timeline and length, in
    /// place: a copy would hold one more full track of a long call in memory.
    /// A positive `delaySeconds` shifts the reference later so high-latency playback stays inside causal AEC windows.
    static func alignReference(
        _ samples: inout [Float], systemStart: Double, toMicrophoneCount count: Int, microphoneStart: Double,
        delaySeconds: Double = 0, sampleRate: Double = 16_000
    ) {
        let delta = Int(((microphoneStart - systemStart - delaySeconds) * sampleRate).rounded())
        if delta > 0 { samples.removeFirst(min(delta, samples.count)) }
        if samples.count < count { samples.append(contentsOf: repeatElement(0, count: count - samples.count)) }
        samples.removeLast(samples.count - count)
        guard delta < 0 else { return }
        let shift = min(-delta, count)
        samples.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            (base + shift).update(from: base, count: count - shift)
            base.update(repeating: 0, count: shift)
        }
    }

    /// Require both an aligned microphone and evidence of another source in the mix.
    /// A meeting recorded in one room should never get a second copy of the room audio.
    static func alignedMicrophone(_ microphone: [Float], in mix: SpeechWindows) -> (samples: [Float], start: Double)? {
        let mic = OwnVoice.energies(of: microphone)
        let mixed = mix.energy
        guard let peak = mic.max(), peak > 0 else { return nil }
        // A loud remote voice can hide the correlation. Try the quieter parts of
        // the mix alone, still requiring the same alignment score.
        let aligned = OwnVoice.lag(of: mic, in: mixed)
        guard let lag = aligned ?? OwnVoice.lag(of: mic, in: mixed.map { $0 > peak * 4 ? 0 : $0 }) else { return nil }
        var remote = 0
        for i in mixed.indices where mic.indices.contains(i - lag) {
            if mixed[i] > 0.00001 && mixed[i] > 32 * mic[i - lag] { remote += 1 }
            if remote >= 50 {
                // A sidecar can start before or end after the recording. Only decode their intersection.
                let offset = lag * OwnVoice.frameSamples
                let range = max(0, -offset)..<min(microphone.count, mix.samples.count - offset)
                let samples = range == microphone.indices ? microphone : Array(microphone[range])
                return (samples, Double(max(lag, 0)) / OwnVoice.framesPerSecond)
            }
        }
        return nil
    }

    /// The microphone can pick up playback through the speakers. Compare only
    /// simultaneous lines, so a later repeat stays.
    static func merge(
        system: [TranscriptSegment], microphone: [TranscriptSegment], labelSources: Bool, alreadyMixed: Bool = false,
        signals: (system: Signal, microphone: Signal)? = nil
    ) -> [TranscriptSegment] {
        guard !system.isEmpty else { return microphone }
        guard !microphone.isEmpty else { return system }
        var result = system
        var first = 0
        for var line in microphone {
            let heard = words(line.text)
            while first < system.count, system[first].end <= line.start { first += 1 }
            var last = first
            while last < system.count, system[last].start < line.end { last += 1 }
            if alreadyMixed, heard.count < 3 {
                // Both decodes often catch the same short reply with slightly different times.
                var near = first
                while near > 0, system[near - 1].start > line.start - 5 { near -= 1 }
                let nearby = system[near...].prefix { $0.start < line.end + 1 }
                if nearby.contains(where: { $0.end > line.start - 1 && words($0.text) == heard }) { continue }
            }
            if first < last {
                let simultaneous = system[first..<last]
                if alreadyMixed {
                    // When overlapping an already-transcribed mix line, only insert missing phrases,
                    // never a competing 1-2 word spelling. Short replies in silent mix gaps stay.
                    if heard.count < 3 { continue }
                    let playing = simultaneous.flatMap { words($0.text) }
                    if let recovered = simultaneous.lazy.compactMap({ prefix(of: line, before: $0) }).first {
                        line = recovered
                        if playing.contains(words(line.text)) { continue }
                    } else {
                        let known = Set(playing)
                        if heard.count(where: known.contains) * 2 >= heard.count { continue }
                    }
                } else {
                    if simultaneous.contains(where: { overlaps($0, line) && sameLine($0.text, line.text) }) { continue }
                    // A reply such as "No" can also appear inside the other speaker's sentence.
                    // Only remove a partial or slightly misheard echo when the audio also matches playback.
                    if let signals, isEcho(heard, of: simultaneous.flatMap { words($0.text) }),
                       signals.microphone.echoes(signals.system, during: line) { continue }
                }
                if labelSources {
                    for i in first..<last where overlaps(system[i], line) {
                        if !alreadyMixed { result[i].source = .system }
                        line.source = .microphone
                    }
                }
            }
            result.append(line)
        }
        return result.sorted { $0.start < $1.start }
    }

    /// Two sources or two language passes may share part of a sentence.
    /// Require three consecutive matching words before joining them.
    static func prefix(of line: TranscriptSegment, before next: TranscriptSegment) -> TranscriptSegment? {
        guard next.start > line.start + 0.5, line.end - next.start >= 0.2 else { return nil }
        let heard = words(line.text)
        guard heard.count >= 5 else { return nil }
        let other = words(next.text)
        for count in stride(from: min(heard.count - 2, other.count), through: 3, by: -1)
        where heard.suffix(count).elementsEqual(other.prefix(count)) {
            let original = line.text.split { !$0.isLetter && !$0.isNumber }
            guard original.count == heard.count else { return nil }
            let end = original[original.count - count].startIndex
            let text = line.text[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            return TranscriptSegment(start: line.start, end: next.start, text: text, language: line.language)
        }
        return nil
    }

    static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    private static func overlaps(_ a: TranscriptSegment, _ b: TranscriptSegment) -> Bool {
        let overlap = min(a.end, b.end) - max(a.start, b.start)
        return overlap > min(0.2, (a.end - a.start) / 2, (b.end - b.start) / 2)
    }

    /// Acoustic echo can slightly distort a word compared to the clean system track.
    /// Called only after audio-envelope correlation already confirmed playback bleed.
    /// The words must still run in order through the simultaneous system lines: a reply that reuses
    /// some of their words ("No, I can't make it" to "I can make it on Friday") is speech, not echo.
    private static func isEcho(_ heard: [Substring], of played: [Substring]) -> Bool {
        guard heard.count >= 3 else { return false }
        return played.indices.contains { follows(heard, played[$0...]) }
    }

    /// Each heard word matches the next played word: exactly, as the two halves of a compound
    /// that echo split ("dead line" for "deadline"), or, for one word in three, within one edit.
    /// Echo can also lose a quiet word ("send report" for "send the report"), so one played word
    /// in four heard words may go unheard after the first match. A negation never goes unheard:
    /// "I can make it" to "I can't make it" is a reply.
    private static func follows(_ heard: [Substring], _ played: ArraySlice<Substring>) -> Bool {
        var i = 0, j = played.startIndex, fuzzy = 0, lost = 0
        while i < heard.count {
            guard j < played.endIndex else { return false }
            if heard[i] == played[j] {
                i += 1
            } else if i + 1 < heard.count, heard[i] + heard[i + 1] == played[j] {
                i += 2
            } else if heard[i].count >= 4, (fuzzy + 1) * 3 <= heard.count, withinOneEdit(heard[i], played[j]) {
                fuzzy += 1
                i += 1
            } else if i > 0, (lost + 1) * 4 <= heard.count, !negations.contains(played[j]) {
                lost += 1
            } else {
                return false
            }
            j += 1
        }
        return true
    }

    /// "t" is what remains of "can't" or "don't" after `words` splits at the apostrophe.
    /// shortcut: English, Ukrainian, Russian and a few common European negations only.
    private static let negations: Set<Substring> = [
        "t", "not", "no", "never", "nor", "не", "ні", "нет", "ни", "nie", "nicht", "kein", "keine", "pas", "ne",
    ]

    private static func withinOneEdit(_ lhs: Substring, _ rhs: Substring) -> Bool {
        if lhs == rhs { return true }
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0, j = 0, edits = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] {
                i += 1
                j += 1
            } else {
                edits += 1
                if edits > 1 { return false }
                if a.count > b.count {
                    i += 1
                } else if b.count > a.count {
                    j += 1
                } else {
                    i += 1
                    j += 1
                }
            }
        }
        return edits + (a.count - i) + (b.count - j) <= 1
    }

    static func sameLine(_ lhs: String, _ rhs: String) -> Bool {
        let boundary = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?…"))
        return lhs.trimmingCharacters(in: boundary).caseInsensitiveCompare(rhs.trimmingCharacters(in: boundary)) == .orderedSame
    }
}
