import AVFoundation
import CoreMedia
import ScreenCaptureKit
import XCTest
@testable import BetterMeetingApp

/// A microphone that sends exact zeros is a fault on any device; a quiet one is only a fault on the built-in microphone.
final class MicrophoneSilenceTests: XCTestCase {
    private func sample(_ value: Float) throws -> CMSampleBuffer {
        let buffer = try silentBuffer(rate: 48_000, frames: 100)
        try XCTUnwrap(buffer.floatChannelData)[0].update(repeating: value, count: 100)
        return try audioSampleBuffer(buffer)
    }

    @MainActor
    private func feed(_ value: Float, to recorder: MeetingRecorder, at time: ContinuousClock.Instant) throws {
        let reading = try XCTUnwrap(MeetingRecorder.meterReading(sample(value)))
        recorder.recordLevel(reading.level, type: .microphone, at: time, digitalSilence: reading.digitalSilence)
    }

    func testOnlyExactZerosAreDigitalSilence() throws {
        XCTAssertEqual(try XCTUnwrap(MeetingRecorder.meterReading(sample(0))).digitalSilence, true)
        for value: Float in [0.0001, 1e-7, -1e-7, 0.1] {
            let reading = try XCTUnwrap(MeetingRecorder.meterReading(sample(value)))
            XCTAssertFalse(reading.digitalSilence, "\(value) is a signal, however quiet")
        }
        XCTAssertEqual(try XCTUnwrap(MeetingRecorder.meterReading(sample(0.0001))).level, 0, "Quiet still meters as 0")
    }

    @MainActor
    func testAnyMicrophoneWarnsAfterTheLimitOfDigitalSilence() throws {
        for builtIn in [false, true] {
            let recorder = MeetingRecorder()
            recorder.watchesQuietMicrophone = builtIn
            let start = ContinuousClock.now
            func health(_ seconds: Double) -> RecordingAudioHealth {
                recorder.audioHealth(at: start.advanced(by: .seconds(seconds)))
            }
            let system = try XCTUnwrap(MeetingRecorder.meterReading(sample(0.1))?.level)
            for seconds in stride(from: 0.0, through: 12, by: 0.5) {
                let time = start.advanced(by: .seconds(seconds))
                recorder.recordLevel(system, type: .audio, at: time)
                try feed(0, to: recorder, at: time)
                if seconds < 10 { XCTAssertNil(health(seconds).warning, "built-in \(builtIn) at \(seconds) s") }
            }
            XCTAssertEqual(health(12).warning, RecordingAudioHealth.silentMicrophoneTitle, "built-in \(builtIn)")
            XCTAssertNotEqual(RecordingAudioHealth.silentMicrophoneTitle, RecordingAudioHealth.quietMicrophoneTitle)

            try feed(0.01, to: recorder, at: start.advanced(by: .seconds(12.5)))
            XCTAssertNil(health(12.5).warning, "Samples returning end the fault; it is not sticky")
            XCTAssertFalse(health(12.5).microphoneQuiet, "Exact zeros must not arm the quiet warning on a built-in microphone")

            // After sound, zeros are likely a noise gate while the user listens, so they warn only much later.
            try feed(0, to: recorder, at: start.advanced(by: .seconds(13)))
            recorder.recordLevel(system, type: .audio, at: start.advanced(by: .seconds(60)))
            try feed(0, to: recorder, at: start.advanced(by: .seconds(60)))
            XCTAssertFalse(health(60).microphoneSilent, "A gated microphone after speech is not a fault after 47 s")
            recorder.recordLevel(system, type: .audio, at: start.advanced(by: .seconds(313)))
            try feed(0, to: recorder, at: start.advanced(by: .seconds(313)))
            XCTAssertEqual(health(313).warning, RecordingAudioHealth.silentMicrophoneTitle, "Five minutes of zeros still warn")
        }
    }

    @MainActor
    func testQuietMicrophoneIsNotDigitalSilence() throws {
        let recorder = MeetingRecorder()
        let start = ContinuousClock.now
        let system = try XCTUnwrap(MeetingRecorder.meterReading(sample(0.1))?.level)
        for seconds in stride(from: 0.0, through: 60, by: 1) {
            recorder.recordLevel(system, type: .audio, at: start.advanced(by: .seconds(seconds)))
            try feed(0.0001, to: recorder, at: start.advanced(by: .seconds(seconds)))
        }
        let outside = recorder.audioHealth(at: start.advanced(by: .seconds(60)))
        XCTAssertFalse(outside.microphoneSilent)
        XCTAssertNil(outside.warning, "An external microphone can sit below the meter's floor")

        recorder.watchesQuietMicrophone = true
        let builtIn = recorder.audioHealth(at: start.advanced(by: .seconds(60)))
        XCTAssertFalse(builtIn.microphoneSilent)
        XCTAssertEqual(builtIn.warning, RecordingAudioHealth.quietMicrophoneTitle, "The quiet built-in check stays")
    }
}
