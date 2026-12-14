import Accelerate
import Foundation
import WhisperKit

/// Cut only in a pause. A new decoder state lets the next speaker change languages.
/// If there is no safe cut, the engine handles the long stretch with its usual chunker.
struct SpeechWindows {
    let samples: [Float]
    private var count: Int { samples.count }
    let energy: [Float]

    init(_ samples: [Float]) {
        self.samples = samples
        energy = OwnVoice.energies(of: samples)
    }

    /// Whisper can supply confident text over padding or a steady, quiet noise floor.
    func hasSpeech(from start: Int, to end: Int) -> Bool {
        let first = max(0, start / OwnVoice.frameSamples)
        let last = min(energy.count, (end + OwnVoice.frameSamples - 1) / OwnVoice.frameSamples)
        guard first < last else { return false }
        let frames = energy[first..<last]
        if frames.count < 50 { return frames.contains { $0 >= 1e-9 } }
        // After leveling, require 120 ms above -44 dBFS. A single click
        // surrounded by silence is not enough to substantiate a long line.
        return frames.lazy.filter { $0 > 0.00004 }.prefix(6).count == 6
    }

    /// Voice processing can lower a microphone by about 35 dB. Lift only quiet,
    /// varying signals in the recognizer's input. Leave the mix used for speaker ID alone.
    func leveled(window: Int = .max) -> (speech: Self, quiet: [Range<Int>]) {
        let step = 25  // half a second
        let block = step * OwnVoice.frameSamples
        let gains = stride(from: 0, to: energy.count, by: step).map { frame -> Float in
            // Look ahead and behind so both ends of a ramp are safe for this block.
            let region = energy[max(0, frame - step)..<min(energy.count, frame + 2 * step)]
            guard let peak = region.max(), peak >= 4e-8, peak < 0.0004,
                  let floor = region.min(), peak > floor * 16 else { return 1 }
            return min(56, 0.02 / peak.squareRoot())
        }
        guard gains.contains(where: { $0 > 1 }) else { return (self, []) }
        var quiet: [Range<Int>] = []
        var first = 0
        for i in 0...gains.count where i == gains.count || gains[i] < 4 {
            let end = min(i * block, samples.count)
            if end - first >= window { quiet.append(first..<end) }
            first = (i + 1) * block
        }
        var result = samples
        result.withUnsafeMutableBufferPointer { data in
            for index in gains.indices {
                var gain = gains[max(0, index - 1)]
                guard gain > 1 || gains[index] > 1 else { continue }
                let offset = index * block
                let count = min(block, data.count - offset)
                var delta = (gains[index] - gain) / Float(count)
                let base = data.baseAddress! + offset
                vDSP_vrampmul(base, 1, &gain, &delta, base, 1, vDSP_Length(count))
            }
        }
        return (Self(result), quiet)
    }

    /// Keep rolling context on both sides of a sustained drop in level.
    /// A quiet ending must not change the decode of the entire meeting.
    func sections(_ turns: [Range<Int>], quiet: [Range<Int>]) -> [(range: Range<Int>, boost: Bool)] {
        var sections: [(Range<Int>, Bool)] = []
        var pending = quiet[...]
        var start = 0
        for turn in turns {
            while let next = pending.first, next.upperBound <= turn.lowerBound { pending.removeFirst() }
            guard let next = pending.first else { break }
            guard turn.overlaps(next) else { continue }
            if start < turn.lowerBound { sections.append((start..<turn.lowerBound, false)) }
            sections.append((turn, true))
            start = turn.upperBound
        }
        if start < count { sections.append((start..<count, false)) }
        return sections
    }

    func ranges(window: Int = .max, minimumSeconds: Int = 5, pauseFrames: Int = 25) -> [Range<Int>] {
        let minimum = minimumSeconds * WhisperKit.sampleRate
        guard count >= 2 * minimum else { return [0..<count] }
        // A quiet microphone must not look like a pause. Cap the threshold at -50 dBFS.
        let threshold = min(0.00001, (energy.max() ?? 0) * 0.0001)
        var ranges: [Range<Int>] = []
        var start = 0, lastPause = 0, quiet = 0
        for frame in energy.indices {
            if energy[frame] <= threshold {
                quiet += 1
                continue
            }
            defer { quiet = 0 }
            // Frames are 20 ms. Also accept a shorter sentence break near the model limit.
            guard quiet >= 9, quiet < frame else { continue }
            let middle = (frame - quiet / 2) * OwnVoice.frameSamples
            if middle - start > window, lastPause - start >= minimum {
                ranges.append(start..<lastPause)
                start = lastPause
            }
            guard middle - start >= minimum, count - middle >= minimum else { continue }
            lastPause = middle
            if quiet >= pauseFrames || middle - start >= window {
                ranges.append(start..<middle)
                start = middle
            }
        }
        if count - start > window, lastPause - start >= minimum {
            ranges.append(start..<lastPause)
            start = lastPause
        }
        ranges.append(start..<count)
        return ranges
    }

    /// A short turn between languages can disappear entirely. Only retry uncovered
    /// time with sustained, varying audio. Leave a margin around recognized words.
    func gaps(in lines: [TranscriptSegment], offset: Double) -> [Range<Int>] {
        var gaps: [Range<Int>] = []
        func check(_ start: Int, _ end: Int) {
            guard end - start >= 100 else { return }
            let frames = energy[(start + 5)..<(end - 5)]
            guard let peak = frames.max(), let floor = frames.min(), peak > floor * 32,
                  frames.count(where: { $0 > 0.00001 }) >= max(30, frames.count / 10) else { return }
            gaps.append((frames.startIndex * OwnVoice.frameSamples)..<(frames.endIndex * OwnVoice.frameSamples))
        }
        func frame(_ time: Double) -> Int {
            Int(min(Double(energy.count), max(0, (time - offset) * OwnVoice.framesPerSecond)))
        }
        var cursor = 0
        for line in lines {
            check(cursor, frame(line.start))
            cursor = max(cursor, frame(line.end))
        }
        check(cursor, energy.count)
        return gaps
    }
}
