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

    /// Adaptive mean-square pause threshold that follows room tone while never treating
    /// a quiet microphone as silence.
    var pauseThreshold: Float {
        guard !energy.isEmpty else { return 0.00001 }
        let sorted = energy.sorted()
        let peak = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let maxEnergy = sorted.last ?? 0
        let base = min(0.00001, maxEnergy * 0.0001)
        // Use the 2nd percentile so brief pauses (~2%+ of a clip) still anchor the room floor.
        let floor = sorted[min(sorted.count - 1, sorted.count / 50)]
        guard peak > max(floor * 25, 1e-6) else { return base }
        return max(base, min(floor * 3, peak * 0.01))
    }

    /// RMS threshold for WhisperKit's EnergyVAD. It sits above the room floor, so a pause in room
    /// noise counts as silence, and no lower than 12 dB under the median frame: leveling lifts the
    /// short pauses between phrases far above the floor of long pauses, and the chunker must still
    /// find them. Digital silence must not hide the floor. WhisperKit's default of 0.02 is the cap.
    var vadThreshold: Float {
        let sounding = energy.filter { $0 > 1e-9 }.sorted()
        guard !sounding.isEmpty else { return 0.002 }
        let floor = sounding[sounding.count / 50], typical = sounding[sounding.count / 2]
        return min(0.02, max(0.002, (3 * floor).squareRoot(), 0.25 * typical.squareRoot()))
    }

    /// Any 20 ms frame above -50 dBFS. Whisper text over a stretch without one never passes
    /// `hasSpeech`, so the stretch need not be decoded.
    func hasSound(from start: Int, to end: Int) -> Bool {
        let first = max(0, start / OwnVoice.frameSamples)
        let last = min(energy.count, (end + OwnVoice.frameSamples - 1) / OwnVoice.frameSamples)
        return first < last && energy[first..<last].contains { $0 > 0.00001 }
    }

    /// Split around extended dead silence (≥ `minimumSilenceSeconds` with every frame at or below
    /// `energyThreshold` in both `self` and an optional un-leveled `raw` signal), keeping
    /// `padSeconds` of context on each side of active speech. Continuous speech with normal pauses
    /// stays a single span so rolling recognizer context is preserved.
    func activeSpans(
        raw: SpeechWindows? = nil,
        energyThreshold: Float = 0.00001,
        minimumSilenceSeconds: Double = 4.0,
        padSeconds: Double = 0.5
    ) -> [Range<Int>] {
        guard !energy.isEmpty, count > 0 else { return [] }
        let minQuietFrames = max(1, Int((minimumSilenceSeconds * OwnVoice.framesPerSecond).rounded()))
        let padFrames = max(0, Int((padSeconds * OwnVoice.framesPerSecond).rounded()))
        let rawEnergy = raw?.energy
        func isActive(_ frame: Int) -> Bool {
            if energy[frame] > energyThreshold { return true }
            if let rawEnergy, frame < rawEnergy.count, rawEnergy[frame] > energyThreshold { return true }
            return false
        }
        var spans: [Range<Int>] = []
        var activeStart: Int?
        var lastActive = -1
        for frame in energy.indices {
            if isActive(frame) {
                if activeStart == nil { activeStart = frame }
                lastActive = frame
            } else if let startFrame = activeStart, frame - lastActive > minQuietFrames {
                let low = max(0, startFrame - padFrames) * OwnVoice.frameSamples
                let high = min(count, (lastActive + 1 + padFrames) * OwnVoice.frameSamples)
                if high > low { spans.append(low..<high) }
                activeStart = nil
            }
        }
        if let startFrame = activeStart {
            let low = max(0, startFrame - padFrames) * OwnVoice.frameSamples
            let high = min(count, (lastActive + 1 + padFrames) * OwnVoice.frameSamples)
            if high > low { spans.append(low..<high) }
        }
        // Merge any adjacent spans whose padding overlapped.
        var merged: [Range<Int>] = []
        for span in spans {
            if let last = merged.indices.last, span.lowerBound <= merged[last].upperBound {
                merged[last] = merged[last].lowerBound..<max(merged[last].upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    /// Microphone stretches worth echo cancellation. Leveling lifts quiet speech above the gate,
    /// while steady room tone and a muted microphone stay below it.
    func echoCancellationSpans() -> [Range<Int>] {
        leveled(window: 3 * WhisperKit.sampleRate).speech
            .activeSpans(energyThreshold: 1e-6, minimumSilenceSeconds: 5.0, padSeconds: 0.5)
    }

    /// Whisper can supply confident text over padding or a steady, quiet noise floor.
    func hasSpeech(from start: Int, to end: Int) -> Bool {
        let first = max(0, start / OwnVoice.frameSamples)
        let last = min(energy.count, (end + OwnVoice.frameSamples - 1) / OwnVoice.frameSamples)
        guard first < last else { return false }
        let frames = energy[first..<last]
        // After leveling, a real short word carries at least 40 ms above -50 dBFS;
        // trailing silence or a single -85 dBFS decay frame must not validate a hallucination.
        if frames.count < 50 {
            let needed = min(2, frames.count)
            return frames.lazy.filter { $0 > 0.00001 }.prefix(needed).count == needed
        }
        // Require 120 ms above -44 dBFS. A single click
        // surrounded by silence is not enough to substantiate a long line.
        return frames.lazy.filter { $0 > 0.00004 }.prefix(6).count == 6
    }

    /// Voice processing can lower a microphone by about 35 dB. Lift only quiet,
    /// varying signals in the recognizer's input. Leave the mix used for speaker ID alone.
    func leveled(window: Int = .max) -> (speech: Self, quiet: [Range<Int>]) {
        let step = 25  // half a second
        let block = step * OwnVoice.frameSamples
        let floorRadius = 8 * step  // +/- 4 seconds so continuous quiet speech keeps its gain
        let targetRMS: Float = 0.04
        let targetEnergy = targetRMS * targetRMS
        let gains = stride(from: 0, to: energy.count, by: step).map { frame -> Float in
            // Look ahead and behind so both ends of a ramp are safe for this block.
            let region = energy[max(0, frame - step)..<min(energy.count, frame + 2 * step)]
            guard let peak = region.max(), peak >= 4e-8, peak < targetEnergy else { return 1 }
            let wide = energy[max(0, frame - floorRadius)..<min(energy.count, frame + floorRadius + step)]
            guard let floor = wide.min(), peak > floor * 16 else { return 1 }
            // No sample in a frame of mean square `peak` exceeds sqrt(320 * peak), and the ramps
            // into and out of this block stay inside `region`, so the result stays below 0.72.
            // Only a final part frame (under 20 ms) has no energy to bound it.
            return min(56, targetRMS / peak.squareRoot())
        }
        guard gains.contains(where: { $0 > 1.05 }) else { return (self, []) }
        var quiet: [Range<Int>] = []
        var first = 0
        for i in 0...gains.count where i == gains.count || gains[i] < 3 {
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
                guard count > 0 else { continue }
                var delta = (gains[index] - gain) / Float(count)
                let base = data.baseAddress! + offset
                vDSP_vrampmul(base, 1, &gain, &delta, base, 1, vDSP_Length(count))
            }
        }
        return (Self(result), quiet)
    }

    /// Normalize a short recovered gap slice when its speech is still quiet. The slice is
    /// frame-aligned, so the bound in `leveled` also keeps this gain below clipping.
    func normalizedForRecovery() -> [Float] {
        guard let peak = energy.max(), let floor = energy.min(),
              peak >= 4e-8, peak < 0.0016, peak > floor * 16 else { return samples }
        var gain = min(56, 0.04 / peak.squareRoot())
        guard gain > 1.2 else { return samples }
        var output = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &gain, &output, 1, vDSP_Length(samples.count))
        return output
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
        let threshold = pauseThreshold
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
            guard end - start >= 70 else { return }
            let margin = end - start >= 100 ? 5 : 3
            let frames = energy[(start + margin)..<(end - margin)]
            guard let peak = frames.max(), let floor = frames.min(), peak > floor * 24 else { return }
            let activeThreshold = max(1e-6, min(0.00001, peak * 0.05), floor * 6)
            guard frames.count(where: { $0 > activeThreshold }) >= max(20, frames.count / 10) else { return }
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
