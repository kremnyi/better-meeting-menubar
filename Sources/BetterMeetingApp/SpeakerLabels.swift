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

    static func run(
        audioURL: URL, segments: [TranscriptSegment], enabled: Bool,
        audioReady: (@Sendable () async throws -> Void)? = nil,
        detect: () async throws -> [Turn]
    ) async throws -> [TranscriptSegment] {
        try Task.checkCancellation()
        guard enabled, !segments.isEmpty else { return segments }
        let backend = "SpeakerKit-1.1.0-pyannote-defaults"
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

    // shortcut: one label per transcript segment; use word timings if mid-segment speaker changes need splitting.
    static func assign(_ turns: [Turn], to segments: [TranscriptSegment]) -> [TranscriptSegment] {
        // Sweep by start time, so one long turn never makes us revisit all the shorter turns that ended under it.
        var pending = turns.lazy.filter(\.isValid).sorted { $0.start < $1.start }[...]
        var active: [Turn] = []
        var overlap: [Int: Double] = [:]
        var labeled = segments
        for index in segments.indices.sorted(by: { segments[$0].start < segments[$1].start }) {
            let segment = segments[index]
            guard segment.source == nil else { continue }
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
}
