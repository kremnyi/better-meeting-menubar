@preconcurrency import AVFoundation
import Foundation

/// Finds which labeled speaker is the user, from the microphone alone against the mix that was transcribed.
///
/// The user's speech reaches the microphone directly, so while they talk the microphone carries about as much energy as
/// the mix. A remote speaker reaches the microphone only through the speakers (tens of dB down) or not at all with
/// headphones. A meeting in one room has every voice on the microphone, so no speaker stands out and nobody is labeled.
enum OwnVoice {
    /// 20 ms frames at WhisperKit's 16 kHz.
    static let frameSamples = 320
    static let framesPerSecond = 50.0
    /// The You speaker must be this much more present on the microphone than every other speaker.
    static let margin: Float = 10
    /// Speakers heard for less than this are too few frames to compare.
    static let minimumSeconds = 5.0
    /// The sidecar starts with its first microphone buffer and the MP4 with its first frame; they differ by well under this.
    static let maximumLagFrames = 150

    /// The microphone alone: the screen recording's sidecar, or the second track of an audio-only recording.
    /// A track holds its asset only weakly, so the asset is returned with it.
    static func microphoneTrack(in folder: URL) async throws -> (asset: AVURLAsset, track: AVAssetTrack)? {
        let sidecar = folder.appendingPathComponent(CaptureMode.microphoneFilename)
        if FileManager.default.fileExists(atPath: sidecar.path) {
            let asset = AVURLAsset(url: sidecar)
            return try await asset.loadTracks(withMediaType: .audio).first.map { (asset, $0) }
        }
        let audioOnly = folder.appendingPathComponent(CaptureMode.audioOnly.filename)
        guard FileManager.default.fileExists(atPath: audioOnly.path) else { return nil }
        let asset = AVURLAsset(url: audioOnly)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        // AudioOnlyRecording adds system audio (stereo) first and the microphone (mono) second.
        guard tracks.count == 2 else { return nil }
        return (asset, tracks[1])
    }

    /// Marks the segments of the speaker who is the user. Returns the segments unchanged when that cannot be told.
    /// `mix` is read only when the folder has a microphone file, so older meetings do not decode their audio again.
    static func label(_ segments: [TranscriptSegment], folder: URL, mix: () async throws -> [Float]) async throws -> [TranscriptSegment] {
        guard segments.contains(where: { $0.speaker != nil }), let source = try await microphoneTrack(in: folder) else {
            return segments
        }
        let microphone = try await energies(of: source.track, in: source.asset)
        try Task.checkCancellation()
        return label(segments, microphone: microphone, mix: energies(of: try await mix()))
    }

    static func label(_ segments: [TranscriptSegment], microphone: [Float], mix: [Float]) -> [TranscriptSegment] {
        guard let lag = lag(of: microphone, in: mix),
              let you = speaker(segments, microphone: microphone, mix: mix, lag: lag) else { return segments }
        return segments.map { segment in
            var labeled = segment
            labeled.you = segment.speaker == you ? true : nil
            return labeled
        }
    }

    /// The labeled speaker whose speech the microphone carries most, if it stands clear of every other speaker.
    static func speaker(_ segments: [TranscriptSegment], microphone: [Float], mix: [Float], lag: Int) -> Int? {
        var ratios: [Int: [(ratio: Float, seconds: Double)]] = [:]
        for segment in segments {
            guard let speaker = segment.speaker, segment.end > segment.start else { continue }
            let first = max(0, Int(segment.start * framesPerSecond))
            let last = min(mix.count, Int(segment.end * framesPerSecond))
            var heard: Float = 0, total: Float = 0
            for frame in first..<max(first, last) {
                let index = frame - lag
                guard index >= 0, index < microphone.count else { continue }
                heard += microphone[index]
                total += mix[frame]
            }
            guard total > 0, heard > 0 else { continue }
            ratios[speaker, default: []].append((10 * log10(heard / total), segment.end - segment.start))
        }
        let medians: [(speaker: Int, ratio: Float)] = ratios.compactMap { speaker, values in
            guard values.reduce(0, { $0 + $1.seconds }) >= minimumSeconds else { return nil }
            return (speaker, weightedMedian(values))
        }.sorted { $0.ratio > $1.ratio }
        guard medians.count >= 2, medians[0].ratio - medians[1].ratio >= margin else { return nil }
        return medians[0].speaker
    }

    private static func weightedMedian(_ values: [(ratio: Float, seconds: Double)]) -> Float {
        let sorted = values.sorted { $0.ratio < $1.ratio }
        let half = sorted.reduce(0) { $0 + $1.seconds } / 2
        var seen = 0.0
        for value in sorted {
            seen += value.seconds
            if seen >= half { return value.ratio }
        }
        return sorted.last?.ratio ?? 0
    }

    /// Frames by which the microphone runs ahead of the mix (mix frame = microphone frame + lag). The microphone is part of
    /// the mix, so their loudness rises and falls together; nil when it never does, as with a muted microphone.
    /// It compares the `frames` where the microphone is loudest, so a call where the user speaks only late still aligns.
    static func lag(of microphone: [Float], in mix: [Float], frames: Int = 30_000) -> Int? {
        let floor: Float = 1e-10
        let start = loudestWindow(of: microphone, frames: frames)
        let a = microphone[start..<min(microphone.count, start + frames)].map { log10($0 + floor) }
        let mixStart = max(0, start - maximumLagFrames)
        guard mixStart < mix.count else { return nil }
        let b = mix[mixStart..<min(mix.count, start + frames + maximumLagFrames)].map { log10($0 + floor) }
        let offset = start - mixStart
        var best: (lag: Int, score: Float)?
        for lag in -maximumLagFrames...maximumLagFrames {
            var pairs: [(Float, Float)] = []
            pairs.reserveCapacity(a.count)
            for index in a.indices where index + offset + lag >= 0 && index + offset + lag < b.count {
                pairs.append((a[index], b[index + offset + lag]))
            }
            guard pairs.count >= 250, let score = correlation(pairs) else { continue }
            if score > best?.score ?? -.infinity { best = (lag, score) }
        }
        guard let best, best.score >= 0.3 else { return nil }
        return best.lag
    }

    /// The start of the `frames` with the most microphone energy, checked once a minute.
    private static func loudestWindow(of energies: [Float], frames: Int) -> Int {
        guard energies.count > frames else { return 0 }
        let step = Int(framesPerSecond) * 60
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

    /// Mean square of each 20 ms frame.
    static func energies(of samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count - frameSamples + 1, by: frameSamples).map { start in
            var sum: Float = 0
            for index in start..<(start + frameSamples) { sum += samples[index] * samples[index] }
            return sum / Float(frameSamples)
        }
    }

    /// Decodes in pieces, so an hour of microphone never sits in memory as samples.
    static func energies(of track: AVAssetTrack, in asset: AVURLAsset) async throws -> [Float] {
        try await MeetingAudio.blocking { isCancelled in try readEnergies(of: track, in: asset, isCancelled: isCancelled) }
    }

    private static func readEnergies(of track: AVAssetTrack, in asset: AVURLAsset, isCancelled: () -> Bool) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? AudioExtractionError.cannotCreateExporter }
        defer { reader.cancelReading() }
        var energies: [Float] = []
        var sum: Float = 0
        var filled = 0
        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled() { throw CancellationError() }
            try buffer.withAudioBufferList { list, _ in
                guard let data = list.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
                for index in 0..<(Int(list[0].mDataByteSize) / MemoryLayout<Float>.size) {
                    sum += data[index] * data[index]
                    filled += 1
                    if filled == frameSamples {
                        energies.append(sum / Float(frameSamples))
                        sum = 0
                        filled = 0
                    }
                }
            }
        }
        if reader.status == .failed { throw reader.error ?? AudioExtractionError.cannotCreateExporter }
        return energies
    }
}
