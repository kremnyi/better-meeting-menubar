import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

struct ScreenEvent: Codable, Sendable {
    let time: TimeInterval
    let added: [String]
    var screenshot: String?
}

enum ScreenExtractor {
    // Match OG's 16×16 grid comparison, two-second sampling, and 90-second refresh.
    static func extract(
        video: URL, to folder: URL, languages: [String],
        progress: @Sendable (Double) -> Void
    ) async throws -> [ScreenEvent] {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: video)
        // Audio often outlasts the last video frame, so only the video track's span has screens to read.
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ScreenExtractionError.invalidVideo
        }
        let duration = try await track.load(.timeRange).end.seconds
        guard duration.isFinite, duration > 0 else { throw ScreenExtractionError.invalidVideo }
        let thumbnails = generator(for: asset, width: 320)
        let frames = generator(for: asset, width: 1920)
        defer { thumbnails.cancelAllCGImageGeneration(); frames.cancelAllCGImageGeneration() }
        let recognitionLanguages = try recognitionLanguages(for: languages)
        var previousSignature: [UInt8]?
        var previousTime = -90.0
        var keptTimes: [CMTime] = []
        var decoded = 0
        let times = stride(from: 0.0, to: duration, by: 2.0).map { CMTime(seconds: $0, preferredTimescale: 600) }
        // Phase 1: scan lightweight 320 px thumbnails without stalling the hardware video decoder on Vision OCR.
        for await sample in thumbnails.images(for: times) {
            try Task.checkCancellation()
            let timestamp = sample.requestedTime
            let time = timestamp.seconds
            // A frame that can't be decoded only costs that sample, not the whole export.
            guard let thumbnail = try? sample.image else { continue }
            decoded += 1
            let signature = try signature(of: thumbnail)
            if shouldKeep(signature, previous: previousSignature, gap: time - previousTime) {
                keptTimes.append(timestamp)
                previousSignature = signature
                previousTime = time
            }
            progress(0.25 * min((time + 2) / duration, 1))
        }
        try Task.checkCancellation()
        // A video that yields no frame at all is broken, not merely shorter than its audio.
        guard decoded > 0 else { throw ScreenExtractionError.invalidVideo }

        // Phase 2: stream full-resolution keyframes chronologically (avoiding random-access seeks) and run
        // Vision OCR concurrently across up to 4 workers while bounding in-flight CGImages to cap memory.
        var ocrResults = [(time: Double, lines: [String])?](repeating: nil, count: keptTimes.count)
        if !keptTimes.isEmpty {
            let maxInFlight = 4
            try await withThrowingTaskGroup(of: (Int, Double, [String]?).self) { group in
                var inFlight = 0
                var completed = 0
                var nextIndex = 0
                for await sample in frames.images(for: keptTimes) {
                    try Task.checkCancellation()
                    let index = nextIndex
                    nextIndex += 1
                    let time = sample.requestedTime.seconds
                    guard let image = try? sample.image else {
                        completed += 1
                        progress(0.25 + 0.65 * Double(completed) / Double(keptTimes.count))
                        continue
                    }
                    if inFlight >= maxInFlight, let (doneIdx, doneTime, doneLines) = try await group.next() {
                        inFlight -= 1
                        completed += 1
                        if let doneLines { ocrResults[doneIdx] = (doneTime, doneLines) }
                        progress(0.25 + 0.65 * Double(completed) / Double(keptTimes.count))
                    }
                    inFlight += 1
                    group.addTask {
                        do {
                            let lines = try recognizeText(in: image, recognitionLanguages: recognitionLanguages)
                            return (index, time, lines)
                        } catch {
                            try Task.checkCancellation()
                            return (index, time, nil)
                        }
                    }
                }
                while let (doneIdx, doneTime, doneLines) = try await group.next() {
                    completed += 1
                    if let doneLines { ocrResults[doneIdx] = (doneTime, doneLines) }
                    progress(0.25 + 0.65 * Double(completed) / Double(keptTimes.count))
                }
            }
        }
        var previousText: [String] = []
        var keyframes: [ScreenEvent] = []
        keyframes.reserveCapacity(ocrResults.count)
        for item in ocrResults {
            guard let item else { continue }
            keyframes.append(ScreenEvent(time: item.time, added: addedLines(item.lines, previous: previousText)))
            previousText = item.lines
        }
        try Task.checkCancellation()
        let screens = folder.appendingPathComponent("screens", isDirectory: true)
        try FileManager.default.createDirectory(at: screens, withIntermediateDirectories: true)
        let selected = selectedIndices(in: keyframes, duration: duration, limit: 30)
        if !selected.isEmpty {
            frames.maximumSize = CGSize(width: 1400, height: 1400)
            let selectedTimes = selected.map { CMTime(seconds: keyframes[$0].time, preferredTimescale: 600) }
            // Phase 3: decode selected screenshots chronologically and encode JPEGs in parallel.
            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                var inFlight = 0
                var written = 0
                var position = 0
                for await sample in frames.images(for: selectedTimes) {
                    try Task.checkCancellation()
                    let number = position
                    position += 1
                    let keyframeIndex = selected[number]
                    let image = try sample.image
                    let name = String(format: "%03d_", number + 1)
                        + Timecode.string(keyframes[keyframeIndex].time).replacingOccurrences(of: ":", with: "-") + ".jpg"
                    let destination = screens.appendingPathComponent(name)
                    if inFlight >= 4, let (doneIdx, doneName) = try await group.next() {
                        inFlight -= 1
                        written += 1
                        keyframes[doneIdx].screenshot = "screens/" + doneName
                        progress(0.9 + 0.1 * Double(written) / Double(selected.count))
                    }
                    inFlight += 1
                    group.addTask {
                        try writeJPEG(image, to: destination)
                        return (keyframeIndex, name)
                    }
                }
                while let (doneIdx, doneName) = try await group.next() {
                    written += 1
                    keyframes[doneIdx].screenshot = "screens/" + doneName
                    progress(0.9 + 0.1 * Double(written) / Double(selected.count))
                }
            }
        }
        try Task.checkCancellation()
        let events = keyframes.filter { !$0.added.isEmpty || $0.screenshot != nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(events).write(to: folder.appendingPathComponent("screen.json"), options: .atomic)
        progress(1)
        return events
    }

    private static func generator(for asset: AVAsset, width: CGFloat) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: width)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    private static let grayColorSpace = CGColorSpaceCreateDeviceGray()

    static func signature(of image: CGImage) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 256)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 16, height: 16,
                                          bitsPerComponent: 8, bytesPerRow: 16,
                                          space: grayColorSpace, bitmapInfo: 0) else {
                throw ScreenExtractionError.imageEncoding
            }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        return pixels
    }

    static func shouldKeep(_ signature: [UInt8], previous: [UInt8]?, gap: Double) -> Bool {
        guard let previous else { return true }
        if gap >= 90 { return true }
        var changed = 0
        for (a, b) in zip(signature, previous) {
            let diff = abs(Int(a) - Int(b))
            if diff > 60 { return true }
            if diff > 14 {
                changed += 1
                if changed >= 3 { return true }
            }
        }
        return false
    }

    static func recognitionLanguages(for languages: [String]) throws -> [String] {
        let supported = try textRequest().supportedRecognitionLanguages()
        return languages.compactMap { language in
            supported.first { $0 == language || $0.hasPrefix(language + "-") }
        }
    }

    static func recognizeText(in image: CGImage, recognitionLanguages: [String]) throws -> [String] {
        try Task.checkCancellation()
        let request = textRequest()
        if !recognitionLanguages.isEmpty { request.recognitionLanguages = recognitionLanguages }
        try VNImageRequestHandler(cgImage: image).perform([request])
        try Task.checkCancellation()
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    private static func textRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        return request
    }

    static func addedLines(_ lines: [String], previous: [String]) -> [String] {
        func normalized(_ text: String) -> String {
            text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        var seen = Set(previous.map(normalized))
        return lines.filter { line in
            let text = normalized(line)
            return text.count > 1 && seen.insert(text).inserted
        }
    }

    static func selectedIndices(in events: [ScreenEvent], duration: Double, limit: Int) -> [Int] {
        guard limit > 0 else { return [] }
        let text = events.indices.filter { !events[$0].added.isEmpty }
        let candidates = text.isEmpty ? Array(events.indices) : text
        guard candidates.count > limit else { return candidates }
        if text.isEmpty {
            return (0..<limit).map { candidates[$0 * candidates.count / limit] }
        }
        let scores = events.map { $0.added.reduce(0) { $0 + $1.count } }
        let ranked = candidates.sorted { scores[$0] > scores[$1] }
        var buckets = Set<Int>()
        var chosen = ranked.filter { index in
            let bucket = min(Int(events[index].time / max(duration, 1) * Double(limit)), limit - 1)
            return buckets.insert(bucket).inserted
        }
        if chosen.count < limit {
            let selected = Set(chosen)
            chosen += ranked.lazy.filter { !selected.contains($0) }.prefix(limit - chosen.count)
        }
        return chosen.sorted()
    }

    private static func writeJPEG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ScreenExtractionError.imageEncoding
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ScreenExtractionError.imageEncoding }
    }
}

enum ScreenExtractionError: LocalizedError {
    case missingRecording, invalidVideo, imageEncoding
    var errorDescription: String? {
        switch self {
        case .missingRecording: "This meeting has no screen recording to export."
        case .invalidVideo: "The recording has no readable video."
        case .imageEncoding: "A screenshot could not be saved. Check the meeting folder and free disk space."
        }
    }
}
