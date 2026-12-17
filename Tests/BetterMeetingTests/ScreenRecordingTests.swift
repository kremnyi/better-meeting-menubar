import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import XCTest
@testable import BetterMeetingApp

final class ScreenRecordingTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = makeTempRoot("ScreenRecording")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Direct VFR HEVC capture must drop idle & duplicate frames, extend the final static slide to match audio
    /// duration, mix both audio sources (even across differing sample rates) into one universal stereo track,
    /// decode cleanly with AVAssetImageGenerator, and tag the MP4 so VideoCompressor skips a redundant second pass.
    func testDirectVFRScreenRecordingDropsStaticFramesMixesAudioAndSkipsReencode() async throws {
        let url = root.appendingPathComponent("recording.mp4")
        let width = 640, height = 360
        var settings = ScreenRecording.Settings()
        settings.frameRate = 10
        let writer = try ScreenRecording(to: url, width: width, height: height, settings: settings) { error in
            XCTFail("Unexpected writer failure: \(error)")
        }

        // Feed 30 video frames over 3.0 s (10 fps), where only 3 distinct slides occur:
        // frames 0..9 = slide 0 (frame 0 new, 1..9 byte-identical duplicates)
        // frames 10..19 = slide 1 (frame 10 new, 11..14 idle attachment, 15..19 byte-identical duplicates)
        // frames 20..29 = slide 2 (frame 20 new, 21..29 byte-identical duplicates)
        let slides = [
            try makeNV12Buffer(width: width, height: height, luma: 40, stripeLuma: 220),
            try makeNV12Buffer(width: width, height: height, luma: 120, stripeLuma: 30),
            try makeNV12Buffer(width: width, height: height, luma: 200, stripeLuma: 60),
        ]
        for index in 0..<30 {
            let pts = CMTime(value: CMTimeValue(index), timescale: 10)
            let slide = slides[index / 10]
            let isIdle = (11...14).contains(index)
            let sample = try makeVideoSample(buffer: slide, pts: pts, status: isIdle ? .idle : .complete)
            writer.appendVideoSync(sample)
        }

        // Feed 3.0 s of 48 kHz stereo system audio (440 Hz, with a dropout at 1.0..1.5 s)
        // and 44.1 kHz mono microphone audio (880 Hz, starting at 0.3 s).
        for index in 0..<150 {
            let time = Double(index) * 0.02
            if !(50..<75).contains(index) {
                let sys = try makeAudioSample(at: time, frequency: 440, channels: 2, rate: 48_000, amplitude: 0.25)
                writer.appendAudioSync(sys, type: .audio)
            }
            if index >= 15 {
                let mic = try makeAudioSample(at: time, frequency: 880, channels: 1, rate: 44_100, amplitude: 0.25)
                writer.appendAudioSync(mic, type: .microphone)
            }
        }

        try await writer.finish()

        let stats = writer.stats
        XCTAssertEqual(stats.receivedVideoFrames, 30)
        XCTAssertEqual(stats.droppedIdleFrames, 4)
        XCTAssertEqual(stats.droppedDuplicateFrames, 23)
        // 3 changed slides + 1 final hold frame extending to 3.0 s = 4 frames total instead of 30!
        XCTAssertEqual(stats.writtenVideoFrames, 4)

        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1, "Universal MP4 must expose one mixed stereo audio track")

        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 3.0, accuracy: 0.2)

        let decodedFrames = try await VideoCompressor.frameCount(of: url)
        XCTAssertEqual(decodedFrames, 4)

        // AVAssetImageGenerator (used by ScreenExtractor) must decode the Main10 VFR HEVC frames cleanly.
        let generator = AVAssetImageGenerator(asset: asset)
        let (image, _) = try await generator.image(at: CMTime(seconds: 1.2, preferredTimescale: 600))
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)

        // Direct VFR recording is tagged so VideoCompressor never re-encodes it a second time.
        let tagged = await VideoCompressor.isCompressed(url)
        XCTAssertTrue(tagged)
        let outcome = try await VideoCompressor.compress(url)
        XCTAssertEqual(outcome, .skipped(.alreadyCompressed))

        // Verify mixed audio contains both 440 Hz system and 880 Hz mic at their proper times.
        let audioURL = root.appendingPathComponent("extracted.m4a")
        try await AudioExtractor.extract(from: url, to: audioURL) { _ in }
        let audioFile = try AVAudioFile(forReading: audioURL)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: audioFile.processingFormat,
            frameCapacity: AVAudioFrameCount(audioFile.length)
        ))
        try audioFile.read(into: pcm)
        let samples = try XCTUnwrap(pcm.floatChannelData)[0]
        let rate = pcm.format.sampleRate
        XCTAssertEqual(Double(pcm.frameLength) / rate, 3.0, accuracy: 0.15)
        XCTAssertGreaterThan(toneAmplitude(samples, rate: rate, frequency: 440, from: 0.4, to: 0.9), 0.10)
        XCTAssertGreaterThan(toneAmplitude(samples, rate: rate, frequency: 880, from: 0.4, to: 0.9), 0.10)
        XCTAssertLessThan(toneAmplitude(samples, rate: rate, frequency: 880, from: 0.05, to: 0.22), 0.03,
                          "Late microphone must stay silent before 0.3 s")
        XCTAssertLessThan(toneAmplitude(samples, rate: rate, frequency: 440, from: 1.05, to: 1.45), 0.03,
                          "System dropout must stay silent from 1.0 to 1.5 s")
        XCTAssertGreaterThan(toneAmplitude(samples, rate: rate, frequency: 440, from: 1.7, to: 2.2), 0.10,
                             "System audio must resume at its true timestamp after the dropout")
    }

    /// Mixer must handle 16 kHz AirPods-style mic input and prevent hard clipping when two loud voices overlap.
    func testLiveAudioMixerResamples16kHzAndSoftLimitsLoudOverlaps() throws {
        let mixer = LiveAudioMixer()
        var emitted: [CMSampleBuffer] = []
        for index in 0..<25 {
            let time = Double(index) * 0.02
            let sys = try makeAudioSample(at: time, frequency: 440, channels: 2, rate: 48_000, amplitude: 0.7)
            let mic = try makeAudioSample(at: time, frequency: 880, channels: 1, rate: 16_000, amplitude: 0.7)
            emitted.append(contentsOf: mixer.append(sys, type: .audio))
            emitted.append(contentsOf: mixer.append(mic, type: .microphone))
        }
        emitted.append(contentsOf: mixer.flushRemaining())
        XCTAssertFalse(emitted.isEmpty)

        var totalFrames = 0
        var maxSample: Float = 0
        for sb in emitted {
            totalFrames += sb.numSamples
            try sb.withAudioBufferList { buffers, _ in
                guard let ptr = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
                let count = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                var peak: Float = 0
                vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(count))
                maxSample = max(maxSample, peak)
            }
        }
        XCTAssertEqual(Double(totalFrames) / 48_000.0, 0.5, accuracy: 0.03)
        XCTAssertGreaterThan(maxSample, 0.85, "Loud overlapping voices should engage the soft knee")
        XCTAssertLessThanOrEqual(maxSample, 1.0, "Soft limiter must prevent clipping above 1.0")
    }

    // MARK: - Helpers

    private func makeNV12Buffer(width: Int, height: Int, luma: UInt8, stripeLuma: UInt8) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        guard status == kCVReturnSuccess, let buffer = pb else { throw RecorderError.audioWrite }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for row in 0..<height {
                memset(yBase + row * stride, Int32(row % 16 < 4 ? stripeLuma : luma), width)
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let uvHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
            for row in 0..<uvHeight {
                memset(uvBase + row * stride, 128, width)
            }
        }
        return buffer
    }

    private func makeVideoSample(buffer: CVPixelBuffer, pts: CMTime, status: SCFrameStatus) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format) == noErr,
              let format else { throw RecorderError.audioWrite }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { throw RecorderError.audioWrite }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            let key = SCStreamFrameInfo.status.rawValue as CFString
            var raw = status.rawValue
            let num = CFNumberCreate(nil, .intType, &raw)!
            CFDictionarySetValue(dict, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(num).toOpaque())
        }
        return sample
    }

    private func makeAudioSample(
        at time: Double, frequency: Double, channels: AVAudioChannelCount, rate: Double, amplitude: Double
    ) throws -> CMSampleBuffer {
        let frames = Int(rate * 0.02)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for ch in 0..<Int(channels) {
            for i in 0..<frames {
                data[ch][i] = Float(amplitude * sin(2 * .pi * frequency * (time + Double(i) / rate)))
            }
        }
        return try audioSampleBuffer(buffer, at: time)
    }

    private func toneAmplitude(_ samples: UnsafePointer<Float>, rate: Double, frequency: Double, from: Double, to: Double) -> Double {
        let start = Int(from * rate)
        let end = Int(to * rate)
        var real = 0.0, imag = 0.0
        for index in start..<end {
            let phase = 2 * .pi * frequency * Double(index) / rate
            real += Double(samples[index]) * cos(phase)
            imag += Double(samples[index]) * sin(phase)
        }
        return 2 * hypot(real, imag) / Double(end - start)
    }
}
