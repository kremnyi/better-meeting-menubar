import Foundation
import SpeakerKit

enum SpeakerLabels {
    struct Turn: Codable, Sendable {
        let start: Double
        let end: Double
        let speaker: Int

        var isValid: Bool {
            start.isFinite && end.isFinite && start >= 0 && end > start && speaker >= 0
        }
    }

    private struct Cache: Codable {
        let backend: String
        let audioSize: Int?
        let audioModified: Date?
        let turns: [Turn]
    }

    private static let cacheBackend = "SpeakerKit-1.1.0-pyannote-defaults"

    static func hasValidCache(for audioURL: URL) -> Bool {
        guard let stamp = try? AudioStamp(of: audioURL) else { return false }
        let cacheURL = audioURL.deletingLastPathComponent().appendingPathComponent("speaker_turns.json")
        guard let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(Cache.self, from: data) else { return false }
        return cache.backend == cacheBackend && cache.audioSize == stamp.size
            && cache.audioModified == stamp.modified && cache.turns.allSatisfy(\.isValid)
    }

    static func run(
        audioURL: URL, segments: [TranscriptSegment], enabled: Bool,
        audioReady: (@Sendable () async throws -> Void)? = nil,
        detect: () async throws -> [Turn]
    ) async throws -> [TranscriptSegment] {
        try Task.checkCancellation()
        guard enabled, !segments.isEmpty else { return segments }
        let backend = cacheBackend
        // A pending export has no cache yet; its turns are keyed on the m4a once it is written.
        let stamp = try audioReady == nil ? AudioStamp(of: audioURL) : nil
        let cacheURL = audioURL.deletingLastPathComponent().appendingPathComponent("speaker_turns.json")
        let turns: [Turn]
        if let stamp, let data = try? Data(contentsOf: cacheURL), let cache = try? JSONDecoder().decode(Cache.self, from: data),
           cache.backend == backend, cache.audioSize == stamp.size,
           cache.audioModified == stamp.modified, cache.turns.allSatisfy(\.isValid) {
            turns = cache.turns
        } else {
            // One malformed turn must not cost every label; only valid turns are kept, so the cache passes its own check.
            let detected = try await detect()
            turns = detected.filter(\.isValid)
            try Task.checkCancellation()
            // Nothing usable is a failed detection: report it and leave no cache, so a re-run detects again.
            guard !turns.isEmpty || detected.isEmpty else { throw MeetingActionError.invalidMeeting }
            try await audioReady?()
            let written = try stamp ?? AudioStamp(of: audioURL)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(Cache(backend: backend, audioSize: written.size, audioModified: written.modified, turns: turns))
                .write(to: cacheURL, options: .atomic)
        }
        try Task.checkCancellation()
        return assign(turns, to: segments)
    }

    static func detect(
        audio: MeetingAudio, kit: SpeakerKit,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [Turn] {
        try Task.checkCancellation()
        let samples = try await audio.load()
        try Task.checkCancellation()
        let result = try await kit.diarize(audioArray: samples, progressCallback: { progress($0.fractionCompleted) })
        try Task.checkCancellation()
        return result.segments.compactMap { segment in
            guard let speaker = segment.speaker.speakerId else { return nil }
            return Turn(start: Double(segment.startTime), end: Double(segment.endTime), speaker: speaker)
        }
    }

    /// Assign speaker turns to transcript segments, splitting a segment at word boundaries when
    /// transient word timings span a clear speaker change.
    static func assign(_ turns: [Turn], to segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let validTurns = turns.filter(\.isValid).sorted { $0.start < $1.start }
        // First expand any segment whose word timings cross a sustained speaker turn change.
        var expanded: [TranscriptSegment] = []
        var splitIndices = Set<Int>()
        if !validTurns.isEmpty, segments.contains(where: { $0.source == nil && ($0.words?.count ?? 0) >= 4 }) {
            expanded.reserveCapacity(segments.count)
            for segment in segments {
                if segment.source == nil, let words = segment.words, words.count >= 4,
                   let pieces = split(segment, words: words, using: validTurns) {
                    for piece in pieces {
                        splitIndices.insert(expanded.count)
                        expanded.append(piece)
                    }
                } else {
                    expanded.append(segment)
                }
            }
        } else {
            expanded = segments
        }
        // Sweep by start time, so one long turn never makes us revisit all the shorter turns that ended under it.
        var pending = validTurns[...]
        var active: [Turn] = []
        var overlap: [Int: Double] = [:]
        var labeled = expanded
        for index in expanded.indices.sorted(by: { expanded[$0].start < expanded[$1].start }) {
            let segment = expanded[index]
            guard segment.source == nil, !splitIndices.contains(index) else { continue }
            active.removeAll { $0.end <= segment.start }
            while let turn = pending.first, turn.start <= segment.start {
                if turn.end > segment.start { active.append(turn) }
                pending.removeFirst()
            }
            if active.count <= 1, (pending.first?.start ?? .infinity) >= segment.end {
                labeled[index].speaker = segment.end > segment.start ? active.first?.speaker : nil
                continue
            }
            overlap.removeAll(keepingCapacity: true)
            func add(_ turn: Turn) {
                let seconds = min(segment.end, turn.end) - max(segment.start, turn.start)
                if seconds > 0 { overlap[turn.speaker, default: 0] += seconds }
            }
            for turn in active { add(turn) }
            for turn in pending {
                guard turn.start < segment.end else { break }
                add(turn)
            }
            var best = 0.0
            labeled[index].speaker = nil
            for (speaker, seconds) in overlap {
                if seconds > best {
                    best = seconds
                    labeled[index].speaker = speaker
                } else if seconds == best {
                    labeled[index].speaker = nil
                }
            }
        }
        return labeled
    }

    /// Split a segment at word boundaries when two or more speakers each hold a sustained run.
    private static func split(
        _ segment: TranscriptSegment, words: [TimedWord], using turns: [Turn]
    ) -> [TranscriptSegment]? {
        // Assign each word its dominant overlapping speaker.
        var owners: [Int?] = words.map { word in
            var bestSpeaker: Int?
            var bestOverlap = 0.0
            for turn in turns {
                if turn.start >= word.end { break }
                guard turn.end > word.start else { continue }
                let span = min(word.end, turn.end) - max(word.start, turn.start)
                if span > bestOverlap {
                    bestOverlap = span
                    bestSpeaker = turn.speaker
                } else if span == bestOverlap {
                    bestSpeaker = nil
                }
            }
            return bestSpeaker
        }
        // Bridge unlabeled words using the original speaker assignments so pauses assign to the closer turn.
        let rawOwners = owners
        for i in owners.indices where rawOwners[i] == nil {
            let prevIdx = rawOwners[..<i].lastIndex { $0 != nil }
            let nextIdx = rawOwners[(i + 1)...].firstIndex { $0 != nil }
            switch (prevIdx, nextIdx) {
            case let (p?, n?):
                if rawOwners[p] == rawOwners[n] {
                    owners[i] = rawOwners[p]
                } else {
                    let toPrev = words[i].start - words[p].end
                    let toNext = words[n].start - words[i].end
                    owners[i] = toNext < toPrev ? rawOwners[n] : rawOwners[p]
                }
            case let (p?, nil): owners[i] = rawOwners[p]
            case let (nil, n?): owners[i] = rawOwners[n]
            case (nil, nil): break
            }
        }
        struct Run {
            var speaker: Int?
            var range: Range<Int>
            func duration(in words: [TimedWord]) -> Double {
                words[range.upperBound - 1].end - words[range.lowerBound].start
            }
            func endsSentence(in words: [TimedWord]) -> Bool {
                words[range.upperBound - 1].word.last.map { ".!?…".contains($0) } == true
            }
        }
        var runs: [Run] = []
        for i in words.indices {
            if let last = runs.indices.last, runs[last].speaker == owners[i] {
                runs[last].range = runs[last].range.lowerBound..<(i + 1)
            } else {
                runs.append(Run(speaker: owners[i], range: i..<(i + 1)))
            }
        }
        // Absorb brief diarization blips (< 2 words or < 0.5 s without a sentence break) into neighbors.
        var changed = true
        while changed, runs.count > 1 {
            changed = false
            for idx in runs.indices {
                let run = runs[idx]
                let isShort = run.range.count < 2 || (run.duration(in: words) < 0.5 && !run.endsSentence(in: words))
                guard isShort else { continue }
                if idx > 0 {
                    runs[idx - 1].range = runs[idx - 1].range.lowerBound..<run.range.upperBound
                    runs.remove(at: idx)
                } else if idx + 1 < runs.count {
                    runs[idx + 1].range = run.range.lowerBound..<runs[idx + 1].range.upperBound
                    runs.remove(at: idx)
                }
                // Merge adjacent runs that now share the same speaker.
                if idx > 0, idx < runs.count, runs[idx - 1].speaker == runs[idx].speaker {
                    runs[idx - 1].range = runs[idx - 1].range.lowerBound..<runs[idx].range.upperBound
                    runs.remove(at: idx)
                }
                changed = true
                break
            }
        }
        let distinctSpeakers = Set(runs.compactMap(\.speaker))
        guard runs.count >= 2, distinctSpeakers.count >= 2 else { return nil }
        return runs.compactMap { run in
            let slice = Array(words[run.range])
            let text = Self.joinWords(slice.map(\.word))
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(
                start: slice.first!.start, end: slice.last!.end, text: text,
                language: segment.language, speaker: run.speaker, words: slice
            )
        }
    }

    private static func joinWords(_ words: [String]) -> String {
        var text = words.joined(separator: " ")
        for mark in [",", ".", "?", "!", ";", ":", "…"] {
            text = text.replacingOccurrences(of: " \(mark)", with: mark)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
