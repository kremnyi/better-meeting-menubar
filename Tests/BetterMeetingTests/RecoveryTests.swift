import AppKit
import AVFoundation
import Combine
import CoreMedia
import Foundation
import ScreenCaptureKit
import SwiftUI
import XCTest
@testable import BetterMeetingApp

final class RecoveryTests: XCTestCase {
    func testUnfinishedAndLegacyRecordingsSurviveReload() throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let date = Date(timeIntervalSince1970: 1_788_530_400)
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Product / sync", recordedAt: date)
        XCTAssertTrue(try MeetingLibrary().meetings(in: root).isEmpty, "A failed start with no recording is not recoverable")
        try Data([1]).write(to: folder.appendingPathComponent("recording.mp4"))
        let pending = try XCTUnwrap(MeetingLibrary().meetings(in: root).first)
        XCTAssertTrue(pending.needsTranscription)
        XCTAssertEqual(pending.title, "Product sync")
        XCTAssertEqual(pending.recordedAt, date)

        try "partial".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try "[]".write(to: folder.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
        XCTAssertTrue(try XCTUnwrap(MeetingLibrary().meetings(in: root).first).needsTranscription)

        try MeetingArtifacts.write(title: pending.title, recordedAt: date, duration: 12, segments: [], to: folder)
        XCTAssertFalse(try XCTUnwrap(MeetingLibrary().meetings(in: root).first).needsTranscription)

        // Completed metadata from earlier app versions has no completion flag.
        let metadataURL = folder.appendingPathComponent("metadata.json")
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any])
        metadata.removeValue(forKey: "transcriptionComplete")
        metadata.removeValue(forKey: "titleWasProvided")
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        XCTAssertFalse(try XCTUnwrap(MeetingLibrary().meetings(in: root).first).needsTranscription)
        XCTAssertTrue(try XCTUnwrap(MeetingLibrary().meetings(in: root).first).titleWasProvided)

        try FileManager.default.removeItem(at: metadataURL)
        let legacy = try XCTUnwrap(MeetingLibrary().meetings(in: root).first)
        XCTAssertTrue(legacy.needsTranscription)
        XCTAssertEqual(legacy.title, "Product sync")
        XCTAssertEqual(legacy.recordedAt, date)
    }

    func testFailedExportKeepsExistingAudio() async throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let audioURL = root.appendingPathComponent("audio.m4a")
        let original = Data("saved meeting audio".utf8)
        try original.write(to: audioURL)
        let corruptURL = root.appendingPathComponent("corrupt.mp4")
        try Data("incomplete recording".utf8).write(to: corruptURL)
        for recordingURL in [root.appendingPathComponent("missing.mp4"), corruptURL] {
            do {
                try await AudioExtractor.extract(from: recordingURL, to: audioURL) { _ in
                    XCTFail("Invalid recordings must be rejected before export starts")
                }
                XCTFail("Exporting an invalid recording must fail")
            } catch {
                XCTAssertEqual(try Data(contentsOf: audioURL), original)
            }
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix(".audio-") })
    }

    func testSuccessfulExportReplacesExistingAudio() async throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let sourceURL = root.appendingPathComponent("source.wav")
        let buffer = try silentBuffer(rate: 48_000, frames: 4_800)
        do {
            let source = try AVAudioFile(forWriting: sourceURL, settings: buffer.format.settings)
            try source.write(from: buffer)
        }
        let audioURL = root.appendingPathComponent("audio.m4a")
        try Data("previous audio".utf8).write(to: audioURL)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await AudioExtractor.extract(from: sourceURL, to: audioURL) { _ in }
        }
        if case .success = await cancelled.result { XCTFail("Cancelled export must not replace saved audio") }
        XCTAssertEqual(try Data(contentsOf: audioURL), Data("previous audio".utf8))
        let stale = root.appendingPathComponent(".audio-\(UUID().uuidString).m4a")
        try Data("partial export".utf8).write(to: stale)
        try await AudioExtractor.extract(from: sourceURL, to: audioURL) { _ in }
        XCTAssertGreaterThan(try AVAudioFile(forReading: audioURL).length, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix(".audio-") })
    }

    func testWaitsForRecordingToFinishWriting() async throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let finishedURL = root.appendingPathComponent("finished.m4a")
        let buffer = try silentBuffer(rate: 48_000, frames: 4_800)
        do {
            let file = try AVAudioFile(forWriting: finishedURL, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            ])
            try file.write(from: buffer)
        }
        // An MP4 still being written: file type and media data, but no index yet.
        let unfinished = Data([0, 0, 0, 16]) + Data("ftypmp42".utf8) + Data(count: 4)
            + Data([0, 0, 0, 0]) + Data("mdat".utf8) + Data(count: 64)
        let recordingURL = root.appendingPathComponent("recording.mp4")
        try unfinished.write(to: recordingURL)

        // A stop from the screen-sharing menu has no finish callback, and a 23-minute MP4 took 82 seconds to finish.
        // At that rate a 3-hour recording needs 641 seconds, so a fixed five-minute wait fails it.
        XCTAssertGreaterThan(AudioExtractor.readableTimeout(recorded: 3 * 3600), .seconds(3 * 3600 * 82 / (23 * 60)))

        do {
            try await AudioExtractor.waitUntilReadable(recordingURL, timeout: .milliseconds(300), interval: .milliseconds(50))
            XCTFail("A recording that never finishes must still fail")
        } catch {}

        // After a stop from the screen-sharing menu, macOS creates the file only after the stop is reported.
        try FileManager.default.removeItem(at: recordingURL)
        let finish = Task {
            try await Task.sleep(for: .milliseconds(150))
            try unfinished.write(to: recordingURL)
            try await Task.sleep(for: .milliseconds(150))
            try Data(contentsOf: finishedURL).write(to: recordingURL)
        }
        try await AudioExtractor.waitUntilReadable(recordingURL, timeout: .seconds(10), interval: .milliseconds(50))
        try await finish.value
    }

    func testEmptyModelDirectoriesAreNotAReadyCache() throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("\(name).mlmodelc"), withIntermediateDirectories: true)
        }
        XCTAssertFalse(LocalTranscriber.hasModelFiles(in: root))
    }

    func testFailedCoreMLLoadClearsOnlyThatModelForRetry() async throws {
        let fm = FileManager.default
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let folder = root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(SpeechModel.turbo.rawValue)")
        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let component = folder.appendingPathComponent("\(name).mlmodelc")
            try fm.createDirectory(at: component, withIntermediateDirectories: true)
            try Data([1]).write(to: component.appendingPathComponent("coremldata.bin"))
        }
        let otherModel = folder.deletingLastPathComponent().appendingPathComponent(SpeechModel.small.rawValue)
        try fm.createDirectory(at: otherModel, withIntermediateDirectories: false)
        let tokenizer = root.appendingPathComponent("tokenizer.json")
        try Data("keep tokenizer".utf8).write(to: tokenizer)
        let transcriber = LocalTranscriber(downloadBase: root)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await transcriber.prepare { _ in }
        }
        if case .success = await cancelled.result { XCTFail("Cancelled setup must stop") }
        XCTAssertNotNil(LocalTranscriber.cachedModelFolder(in: root), "Cancellation must keep the cache")
        do {
            try await transcriber.prepare { progress in
                if case .downloadingModel = progress { XCTFail("Repair downloads happen on retry") }
            }
            XCTFail("Damaged models must not load")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Retry to download"))
        }
        XCTAssertNil(LocalTranscriber.cachedModelFolder(in: root), "Retry must enter the download path")
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertTrue(fm.fileExists(atPath: otherModel.path))
        XCTAssertEqual(try Data(contentsOf: tokenizer), Data("keep tokenizer".utf8))
    }

    @MainActor
    func testBackgroundModelSetupCanRetryWithoutTakingOverRecording() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingSetup")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let model = makeModel(defaults)
        model.meetingTitle = "Next meeting"
        model.prepareSpeechModel { _ in throw URLError(.notConnectedToInternet) }
        let first = try XCTUnwrap(model.modelPreparationTask)
        _ = await first.result
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(model.meetingTitle, "Next meeting")
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(model.modelSetupError)
        XCTAssertFalse(model.modelReady)
        XCTAssertNil(model.modelPreparationTask)

        model.prepareSpeechModel { _ in }
        try await model.modelPreparationTask?.value
        XCTAssertTrue(model.modelReady)
        XCTAssertNil(model.modelSetupError)
        XCTAssertEqual(model.state, .idle)
        model.prepareSpeechModel()
        XCTAssertNil(model.modelPreparationTask, "A ready model needs no further setup")

        model.prepareSpeechModel { _ in try Task.checkCancellation() }
        let cancelled = try XCTUnwrap(model.modelPreparationTask)
        cancelled.cancel()
        _ = await cancelled.result
        XCTAssertFalse(model.modelReady)
        XCTAssertNil(model.modelPreparationTask)
        XCTAssertEqual(model.state, .idle)
    }

    @MainActor
    func testChangingSetupReplacesRunningTask() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingSetupReplace")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let model = makeModel(defaults)
        var replacedRan = false
        model.prepareSpeechModel { _ in
            try await Task.sleep(for: .seconds(30))
        }
        let first = try XCTUnwrap(model.modelPreparationTask)
        model.prepareSpeechModel { _ in replacedRan = true }
        _ = await first.result
        try await model.modelPreparationTask?.value
        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(replacedRan, "A newer setup must replace the running one")
        XCTAssertTrue(model.modelReady)
        XCTAssertNil(model.modelPreparationTask)
    }

    @MainActor
    func testQuitAfterProcessingKeepsTheNormalEventLoop() async throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingQuit")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Quit check", recordedAt: Date())
        try Data([1]).write(to: folder.appendingPathComponent("audio.m4a"))
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        model.retryTranscription(try XCTUnwrap(model.unfinishedRecordings.first))
        let processing = try XCTUnwrap(model.processing.task)
        XCTAssertTrue(model.processing.isProcessing)

        var exits = 0
        let finish: (NSAlert) -> NSApplication.ModalResponse = { _ in .alertFirstButtonReturn }
        XCTAssertEqual(model.terminationReply(confirm: finish), .terminateCancel,
                       "Finishing work must keep the normal event loop instead of entering AppKit's modal shutdown loop")
        model.completeTermination(true) { exits += 1 }
        model.completeTermination(true) { exits += 1 }
        XCTAssertEqual(exits, 1, "Successful completion requests quit only once")

        XCTAssertEqual(model.terminationReply(confirm: finish), .terminateCancel)
        model.completeTermination(false) { XCTFail("Failure must keep the app open") }
        model.completeTermination(true) { XCTFail("Failure must clear the pending quit") }

        XCTAssertEqual(model.terminationReply(confirm: finish), .terminateCancel)
        XCTAssertEqual(model.terminationReply(confirm: { _ in
            model.completeTermination(true) { XCTFail("Completion must not quit while reconsidering the request") }
            return .alertSecondButtonReturn
        }), .terminateCancel)
        model.completeTermination(true) { XCTFail("Keep open must cancel the earlier quit request") }

        XCTAssertEqual(model.terminationReply(confirm: finish), .terminateCancel)
        model.cancelTranscription()
        await processing.value
        XCTAssertEqual(model.state, .idle)
        model.completeTermination(true) { XCTFail("Cancelling processing must clear the pending quit") }
    }

    @MainActor
    func testProcessingIconFramesAreDistinctTemplateImages() throws {
        let frames = BrandAssets.processingMenuBarFrames
        XCTAssertGreaterThan(frames.count, 1)
        let rendered = try frames.map { image in
            XCTAssertTrue(image.isTemplate, "The menu bar must adapt to light and dark appearances")
            return try XCTUnwrap(image.tiffRepresentation)
        }
        XCTAssertEqual(Set(rendered).count, frames.count, "Every animation tick must change the image")
    }

    @MainActor
    func testRecordingColorsOnlyTheExistingDot() throws {
        let source = try menuBarIconAsset()
        let baseline = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            source.draw(in: rect)
            return true
        }
        let original = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(baseline.tiffRepresentation)))
        for scheme: ColorScheme in [.light, .dark] {
            let image = BrandAssets.recordingMenuBarIcon(for: scheme)
            XCTAssertFalse(image.isTemplate)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            XCTAssertEqual(bitmap.pixelsWide, original.pixelsWide)
            XCTAssertEqual(bitmap.pixelsHigh, original.pixelsHigh)
            var redPixels = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let alpha = try XCTUnwrap(original.colorAt(x: x, y: y)).alphaComponent
                    XCTAssertEqual(color.alphaComponent, alpha, accuracy: 0.01, "Recording must preserve the artwork's shape")
                    guard color.alphaComponent > 0.1 else { continue }
                    if color.redComponent > color.greenComponent + 0.2 {
                        redPixels += 1
                        XCTAssertGreaterThan(Double(x) / Double(bitmap.pixelsWide), 0.7)
                        XCTAssertGreaterThan(Double(y) / Double(bitmap.pixelsHigh), 0.7)
                    } else {
                        XCTAssertEqual(color.redComponent, scheme == .dark ? 1 : 0, accuracy: 0.01)
                    }
                }
            }
            XCTAssertGreaterThan(redPixels, 0, "The existing lower-right dot must turn red")
            if let path = ProcessInfo.processInfo.environment["BETTER_MEETING_PANELS_PREVIEW_PATH"] {
                try writePNG(bitmap, to: URL(fileURLWithPath: path).appendingPathComponent("recording-icon-\(scheme).png"))
            }
        }
        for second in [1, 4, 5, 9] {
            XCTAssertEqual(MenuBarStatusLabel.recordingBreath(elapsed: Double(second), reduceMotion: false),
                           MenuBarStatusLabel.recordingBreath(elapsed: 0, reduceMotion: false),
                           "Every second of a phase holds one brightness, so the icon never blinks")
            XCTAssertEqual(MenuBarStatusLabel.recordingBreath(elapsed: Double(second), reduceMotion: true), 1,
                           "Reduce Motion keeps the recording icon at full brightness")
        }
        XCTAssertNotEqual(MenuBarStatusLabel.recordingBreath(elapsed: 2, reduceMotion: false),
                          MenuBarStatusLabel.recordingBreath(elapsed: 0, reduceMotion: false),
                          "A live recording still breathes while the menu is closed")
    }

    @MainActor
    func testHistoryRemainsSearchableDuringProcessingAndCancellationShowsRecovery() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingProcessing")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let date = Date(timeIntervalSince1970: 1_788_530_400)
        let saved = try MeetingArtifacts.createDirectory(in: root, title: "Product sync", recordedAt: date)
        try MeetingArtifacts.write(title: "Product sync", recordedAt: date, duration: 720, segments: [], to: saved)
        let pending = try MeetingArtifacts.createDirectory(in: root, title: "Release planning", recordedAt: date)
        try Data([1]).write(to: pending.appendingPathComponent("recording.mp4"))
        _ = NSApplication.shared
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let item = try XCTUnwrap(model.unfinishedRecordings.first)
        model.retryTranscription(item)
        let processing = try XCTUnwrap(model.processing.task)
        XCTAssertTrue(model.processing.isProcessing)
        let view = hostingView(MenuBarControlView(), model: model)
        let field = try XCTUnwrap(searchField(in: view), "Processing must keep the history search visible")
        XCTAssertTrue(field.isEnabled)
        XCTAssertTrue(model.updates.isBusy())
        XCTAssertFalse(model.isCapturing, "Transcribing must not lock the display and microphone for the next recording")
        try writePanelPreview(view, name: "processing")
        try writePanelPreview(hostingView(CaptureOptionsView(), model: model), name: "options-processing")
        field.stringValue = "Product"
        field.sendAction(field.action, to: field.target)
        XCTAssertEqual(model.historyQuery, "Product")
        model.cancelTranscription()
        await processing.value
        await model.historyRefreshTask?.value
        await model.historySearchTask?.value
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["Product sync"])
        XCTAssertEqual(model.completionMessage, "Transcription cancelled. Recording kept; transcribe it from the menu to resume.")
        XCTAssertEqual(model.unfinishedRecordings.first?.folderURL.resolvingSymlinksInPath(), pending.resolvingSymlinksInPath())
        try writePanelPreview(view, name: "cancelled")
        model.retryTranscription(item)
        await model.processing.task?.value
        XCTAssertEqual(model.state, .idle)
        XCTAssertNotNil(model.failedTranscriptionMeeting)
        XCTAssertFalse(model.updates.isBusy(), "A failure must unlock settings so the user can recover")
        try writePanelPreview(view, name: "failed")
        try writePanelPreview(hostingView(CaptureOptionsView(), model: model), name: "options-failed")
    }

    @MainActor
    func testBackgroundFailurePersistsAndOffersRetry() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingBackgroundFailure")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Background failure", recordedAt: Date())
        try Data([1]).write(to: folder.appendingPathComponent("audio.m4a"))
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let item = try XCTUnwrap(model.unfinishedRecordings.first)
        var announcements: [String] = []
        model.accessibilityAnnouncement = { announcements.append($0) }

        model.retryTranscription(item)
        let task = try XCTUnwrap(model.processing.task)
        model.recording.didStart(at: Date())
        await task.value

        XCTAssertEqual(model.state, .recording)
        XCTAssertFalse(model.processing.isProcessing)
        XCTAssertTrue(model.failedTranscriptionFolders.contains(item.folderURL.standardizedFileURL))
        XCTAssertTrue(announcements.contains { $0.hasPrefix("Transcription failed for Background failure") })
        model.fail(AppError.missingRecording)
        model.dismissFailure()
        await model.historyRefreshTask?.value
        XCTAssertEqual(model.state, .idle)
        XCTAssertTrue(model.failedTranscriptionFolders.contains(item.folderURL.standardizedFileURL))
        let reopened = makeModel(defaults)
        XCTAssertTrue(reopened.failedTranscriptionFolders.contains(item.folderURL.standardizedFileURL))
        await reopened.historyRefreshTask?.value

        let view = hostingView(MenuBarControlView(), model: model)
        XCTAssertEqual(view.fittingSize.width, 304)
        try writePanelPreview(view, name: "background-failure")
    }

    @MainActor
    func testPermissionFailuresKeepRecoveryVisible() throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingPermissions")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        _ = NSApplication.shared
        let model = makeModel(defaults)
        for (error, permission, title, details): (RecorderError, PrivacyPermission, String, String) in [
            (.screenPermissionDenied, .screenRecording, "Restart Better Meeting", "RecorderError.screenPermissionDenied"),
            (.microphonePermissionDenied, .microphone, "Try again", "RecorderError.microphonePermissionDenied")
        ] {
            model.fail(error)
            XCTAssertEqual(model.state, .failed)
            XCTAssertEqual(model.errorDetails, details, "Details name the error case, not a bridged domain and index")
            XCTAssertEqual(model.primaryButtonSymbol, "arrow.clockwise", "A recovery action never shows the record dot")
            XCTAssertEqual(model.privacyPermission, permission)
            XCTAssertFalse(model.captureAccessNotice.isSecondary, "Blocked access must not look like quiet ready status")
            XCTAssertEqual(model.primaryButtonTitle, title, "Keep the existing restart or retry as the secondary action")
            XCTAssertFalse(model.showsRecordingOptionsAction)
            let view = hostingView(MenuBarControlView(), model: model)
            XCTAssertEqual(view.fittingSize.width, 304)
            try writePanelPreview(view, name: "permission-\(permission)")
            model.dismissFailure()
            XCTAssertEqual(model.state, .idle)
            XCTAssertNil(model.privacyPermission)
        }
        for error in [RecorderError.noDisplay, .noMicrophone] {
            model.fail(error)
            XCTAssertTrue(model.showsRecordingOptionsAction)
            try writePanelPreview(hostingView(MenuBarControlView(), model: model), name: "device-failure-\(error)")
            model.dismissFailure()
        }
    }

    @MainActor
    func testPopoversDoNotResizeMenu() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingLayout")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        _ = NSApplication.shared
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let closed = hostingView(MenuBarControlView(), model: model)
        let presented = hostingView(MenuBarControlView(captureOptionsPresented: true), model: model)
        let initialSize = closed.fittingSize
        XCTAssertGreaterThan(initialSize.height, 0)
        XCTAssertEqual(presented.fittingSize, initialSize)
        let statuses: [AppUpdater.Status] = [
            .checking, .current, .available("0.3.26"), .downloading, .downloaded("0.3.26"),
            .preparing, .ready("0.3.26"), .installing, .failed, .unchecked
        ]
        for status in statuses {
            model.updates.status = status
            await Task.yield()
            XCTAssertEqual(closed.fittingSize, initialSize, "\(status) must not resize the menu")
            XCTAssertEqual(presented.fittingSize, initialSize, "\(status) must not move the open Options popover")
        }
    }

    @MainActor
    func testOptionsAndUpdateLayouts() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingPanelLayout")
        defaults.set(root.appendingPathComponent("Better Meetings"), forKey: "outputFolder")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        _ = NSApplication.shared
        // About shows the app icon, which the test runner doesn't have.
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if let icon = NSImage(contentsOf: repository.appendingPathComponent("Assets/AppIconMaster.png")) {
            NSApp.applicationIconImage = icon
        }
        let model = makeModel(defaults)
        await model.refreshStoredModels()
        let meeting = MeetingHistoryItem(
            title: "Design review", recordedAt: Date(), duration: 60,
            folderURL: root,
            needsTranscription: false, titleWasProvided: true
        )
        var panels: [(String, AnyView, CGFloat, AppUpdater.Status)] = [
            ("options", AnyView(CaptureOptionsView(version: "0.3.23")), 360, .unchecked),
            ("options-current", AnyView(CaptureOptionsView(version: "0.3.23")), 360, .current),
            ("options-checking", AnyView(CaptureOptionsView(version: "0.3.23")), 360, .checking),
            ("options-ready", AnyView(CaptureOptionsView(version: "0.3.23")), 360, .ready("0.3.24")),
            ("options-app", AnyView(CaptureOptionsView(page: .appSettings, version: "0.3.23")), 360, .unchecked),
            ("options-about", AnyView(CaptureOptionsView(page: .about, version: "0.3.23")), 360, .unchecked),
            ("options-about-dark", AnyView(CaptureOptionsView(page: .about, version: "0.3.23")), 360, .unchecked),
            ("options-login-enabled", AnyView(CaptureOptionsView(page: .appSettings, launchAtLoginStatus: .enabled, version: "0.3.23")), 360, .unchecked),
            ("options-login-approval", AnyView(CaptureOptionsView(page: .appSettings, launchAtLoginStatus: .requiresApproval, version: "0.3.23")), 360, .unchecked),
            ("options-login-error", AnyView(CaptureOptionsView(page: .appSettings, launchAtLoginStatus: .notRegistered, launchAtLoginError: "The operation was denied.", version: "0.3.23")), 360, .unchecked),
            ("options-login-missing", AnyView(CaptureOptionsView(page: .appSettings, launchAtLoginStatus: .notFound, launchAtLoginError: "Service not found.", version: "0.3.23")), 360, .unchecked),
            ("options-enabled", AnyView(CaptureOptionsView(version: "0.3.23")), 360, .unchecked),
            ("options-single-language", AnyView(CaptureOptionsView(page: .advanced, version: "0.3.23")), 360, .unchecked),
            ("options-many-languages", AnyView(CaptureOptionsView(page: .advanced, version: "0.3.23")), 360, .unchecked),
            ("language-picker", AnyView(TranscriptionLanguagePicker(languages: .constant(["uk", "ru", "en"]))), 300, .unchecked),
            ("language-picker-dark", AnyView(TranscriptionLanguagePicker(languages: .constant(["uk", "ru", "en"]))), 300, .unchecked),
            ("advanced", AnyView(CaptureOptionsView(page: .advanced, version: "0.3.23")), 360, .unchecked),
            ("advanced-models", AnyView(AdvancedTranscriptionView(
                settings: .constant(SpeechSettings()), languages: .constant(["uk", "ru", "en"]), hints: .constant("")
            ).frame(width: 328)), 328, .unchecked),
            ("advanced-models-dark", AnyView(AdvancedTranscriptionView(
                settings: .constant(SpeechSettings()), languages: .constant(["uk", "ru", "en"]), hints: .constant("")
            ).frame(width: 328)), 328, .unchecked),
            ("advanced-decoding", AnyView(AdvancedTranscriptionView(
                settings: .constant(SpeechSettings()), languages: .constant(["uk", "ru", "en"]), hints: .constant("Anna, Approck"), decodingExpanded: true
            ).frame(width: 328)), 328, .unchecked),
            ("retranscribe", AnyView(RetranscriptionView(
                meeting: meeting, languages: ["uk", "ru", "en"],
                hints: "", settings: SpeechSettings(), dismiss: {}, start: { _, _, _ in }
            )), 360, .unchecked),
            ("retranscribe-advanced", AnyView(RetranscriptionView(
                meeting: meeting, languages: ["uk", "ru", "en"],
                hints: "Anna, Approck", settings: SpeechSettings(), advancedPresented: true,
                dismiss: {}, start: { _, _, _ in }
            )), 360, .unchecked)
        ]
        for (name, status): (String, AppUpdater.Status) in [
            ("unchecked", .unchecked), ("checking", .checking), ("current", .current),
            ("available", .available("0.3.24")), ("downloaded", .downloaded("0.3.24")),
            ("downloading", .downloading), ("preparing", .preparing),
            ("ready", .ready("0.3.24")), ("installing", .installing), ("failed", .failed)
        ] {
            panels.append(("updates-\(name)", AnyView(UpdateOptionsView(updates: model.updates, version: "0.3.23").frame(width: 328)), 328, status))
        }
        panels.append(("updates-development", AnyView(UpdateOptionsView(
            updates: model.updates, version: nil
        ).frame(width: 328)), 328, .unchecked))
        panels.append(("options-update-error", AnyView(CaptureOptionsView(page: .appSettings, version: "0.3.23")), 360, .failed))
        var optionsHeight: CGFloat?
        var appHeight: CGFloat?
        var updatesHeight: CGFloat?
        for (name, content, width, status) in panels {
            model.updates.canCheckForUpdates = status != .checking
            if case .ready = status { model.updates.showReady(toInstallAndRelaunch: { _ in }) }
            else { model.updates.dismissUpdateInstallation() }
            model.updates.status = status
            if name == "options-update-error" {
                model.updates.showUpdaterError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
                    userInfo: [NSLocalizedDescriptionKey: "The update could not be downloaded because the internet connection was lost. Check your connection and try again. Your installed version is unchanged."])) {}
            }
            model.speechSettings.speakerLabels = name == "options-enabled"
            model.exportAfterRecording = name == "options-enabled"
            if name == "options-single-language" || name == "options-many-languages" {
                model.speechSettings.engine = .whisper
            } else {
                model.speechSettings.engine = nil
            }
            model.transcriptionLanguages = name == "options-single-language" ? ["uk"]

                : name == "options-many-languages" ? ["uk", "ru", "en", "fr", "de", "es", "pt", "ja"]
                : ["uk", "ru", "en"]
            let view = hostingView(content, model: model, scheme: name.hasSuffix("-dark") ? .dark : .light)
            XCTAssertEqual(view.fittingSize.width, width, "\(name) must keep its panel width")
            XCTAssertGreaterThan(view.fittingSize.height, 0)
            if ["options", "options-current", "options-checking", "options-ready"].contains(name) {
                XCTAssertLessThanOrEqual(view.fittingSize.height, 401, "Options must stay compact")
                if let optionsHeight { XCTAssertEqual(view.fittingSize.height, optionsHeight, "Update states must not resize Options") }
                else { optionsHeight = view.fittingSize.height }
            }
            if name == "advanced" {
                XCTAssertLessThanOrEqual(view.fittingSize.height, 600, "Models stays visible; Decoding must stay collapsed")
            }
            if name.hasPrefix("options-about") {
                XCTAssertLessThanOrEqual(view.fittingSize.height, 420, "About must fit the menu without scrolling")
            }
            if name == "options-app" {
                XCTAssertLessThanOrEqual(view.fittingSize.height, 300, "App settings must stay compact")
                appHeight = view.fittingSize.height
            }
            if name == "options-update-error", let appHeight {
                XCTAssertGreaterThan(view.fittingSize.height, appHeight, "Error details must remain visible inline")
            }
            if ["updates-unchecked", "updates-checking", "updates-current", "updates-failed"].contains(name) {
                XCTAssertLessThanOrEqual(view.fittingSize.height, 60, "Update controls must stay compact")
                if let updatesHeight { XCTAssertEqual(view.fittingSize.height, updatesHeight, "Checking must not resize update controls") }
                else { updatesHeight = view.fittingSize.height }
            }
            try writePanelPreview(view, name: name)
        }
    }

    @MainActor
    func testSearchDoesNotResizeMenu() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingSearchLayout")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        for index in 0..<7 {
            let date = Date(timeIntervalSince1970: Double(index * 60))
            let folder = try MeetingArtifacts.createDirectory(in: root, title: "Meeting \(index)", recordedAt: date)
            try MeetingArtifacts.write(title: "Meeting \(index)", recordedAt: date, duration: 60, segments: [], to: folder)
        }
        _ = NSApplication.shared
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        func size() -> NSSize {
            NSHostingView(rootView: MenuBarControlView()
                .environmentObject(model).environmentObject(model.updates)).fittingSize
        }
        // Each new menu view refreshes history on appear, and a refresh restarts a pending search.
        func searchFinished() async {
            await model.historyRefreshTask?.value
            await model.historySearchTask?.value
        }
        let initial = size()
        let menu = hostingView(MenuBarControlView(), model: model)
        menu.frame = NSRect(origin: .zero, size: initial)
        menu.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(searchField(in: menu))
        XCTAssertEqual(field.bounds.width, initial.width - 24, accuracy: 1, "Search must fill the padded content width")
        let window = NSWindow(contentRect: menu.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = menu
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Meeting 1", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.historyQuery, "", "Typing must wait for the native search delay")
        model.meetingTitle = "Unrelated update"
        menu.layoutSubtreeIfNeeded()
        await Task.yield()
        XCTAssertEqual(field.stringValue, "Meeting 1", "View updates must preserve pending search text")
        let deadline = ContinuousClock.now + .seconds(10)
        while model.historyQuery != "Meeting 1", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.historyQuery, "Meeting 1")
        XCTAssertEqual(size(), initial)
        await searchFinished()
        XCTAssertEqual(model.transcriptionHistory.count, 1)
        XCTAssertEqual(size(), initial)
        model.historyQuery = "no such meeting"
        await searchFinished()
        XCTAssertTrue(model.transcriptionHistory.isEmpty)
        XCTAssertEqual(size(), initial)
        let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
        let clear = try XCTUnwrap(cell.cancelButtonCell)
        clear.performClick(field)
        XCTAssertEqual(model.historyQuery, "")
        XCTAssertEqual(model.transcriptionHistory.count, 7)
        XCTAssertEqual(size(), initial)
    }

    @MainActor
    func testSavedMeetingKeepsTheSameRowHeight() {
        _ = NSApplication.shared
        let cases: [(Bool, Bool, MeetingRowStatus?)] = [
            (false, false, nil), (true, false, nil), (false, true, nil),
            (false, true, .queued), (false, true, .working("Transcribing · 100%"))
        ]
        for (saved, unfinished, status) in cases {
            let item = MeetingHistoryItem(
                title: "2026-09-05 14.39.08", recordedAt: Date(timeIntervalSince1970: 1_788_611_948),
                duration: 3_934, folderURL: URL(fileURLWithPath: "/tmp/layout-preview"),
                needsTranscription: unfinished, titleWasProvided: false
            )
            let row = NSHostingView(rootView: MeetingHistorySection(retranscribingMeeting: .constant(nil)).historyRow(item, isNew: saved, canEdit: true, status: status)
                .environment(\.locale, Locale(identifier: "en_US"))
                .frame(width: 264))
            XCTAssertEqual(row.fittingSize.height, 42, "The status indicators must not wrap meeting details")
        }
    }

    @MainActor
    func testHistoryViewportAdaptsToContent() async throws {
        func height(for count: Int) async throws -> CGFloat {
            let (defaults, suite, root) = try makeTempDefaults("BetterMeetingHistory\(count)")
             defer { removeTempDefaults(defaults, suite: suite, root: root) }
             for index in 0..<count {
                 let recordedAt = Date(timeIntervalSince1970: 1_788_611_948 - Double(index))
                 let folder = try MeetingArtifacts.createDirectory(
                     in: root, title: "Meeting \(index)", recordedAt: recordedAt
                 )
                 try MeetingArtifacts.write(title: "Meeting \(index)", recordedAt: recordedAt, duration: 60, segments: [], to: folder)
             }

            let model = makeModel(defaults)
            await model.historyRefreshTask?.value
            return hostingView(MenuBarControlView(), model: model).fittingSize.height
        }

        let sparse = try await height(for: 1)
        let dense = try await height(for: 7)
        XCTAssertLessThan(sparse, dense, "A sparse history must not reserve the dense viewport")
        XCTAssertLessThan(dense, 700)
    }

    @MainActor
    func testRenderMenuBarPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_PREVIEW_PATH"] else {
            throw XCTSkip("Set BETTER_MEETING_PREVIEW_PATH to render the menu with fictional meetings")
        }
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingPreview")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let output = root.appendingPathComponent("Better Meetings")
        defaults.set(output, forKey: "outputFolder")
        for (index, title) in ["Product sync", "Release planning", "Design review", "Customer interview"].enumerated() {
            // Three meetings on one day and one the day before, so the preview shows day headings.
            let date = Date(timeIntervalSince1970: 1_788_530_400 - Double(index < 3 ? index * 3_600 : 86_400))
            let folder = try MeetingArtifacts.createDirectory(in: output, title: title, recordedAt: date)
            try MeetingArtifacts.write(title: title, recordedAt: date, duration: Double(720 + index * 180), segments: [], to: folder)
        }
        _ = NSApplication.shared
        let model = makeModel(defaults)
        model.captureAccess = { (true, .authorized) }
        // Start on the half hour so the times look scheduled; the menu reads the real clock, so run before 22:00.
        let reader = CalendarReaderFixture()
        reader.authorizationStatus = .fullAccess
        let halfHour = 1_800.0
        let firstStart = Date(timeIntervalSinceReferenceDate: ((Date().timeIntervalSinceReferenceDate + halfHour) / halfHour).rounded(.up) * halfHour)
        reader.events = [
            try calendarEventFixture(id: "preview-standup", date: firstStart, title: "Weekly roadmap review"),
            try calendarEventFixture(id: "preview-demo", date: firstStart.addingTimeInterval(2 * halfHour), title: "Partner demo")
        ]
        model.calendar = CalendarIntegration(defaults: defaults, reader: reader, reminders: CalendarReminders(center: ReminderCenterFixture()))
        model.calendar.setEnabled(true)
        model.calendar.select("fixture-calendar", enabled: true)
        await model.calendar.refresh()
        XCTAssertEqual(model.calendar.events.count, 2, "The README preview must show its fictional calendar meetings")
        await model.historyRefreshTask?.value
        XCTAssertEqual(model.transcriptionHistory.count, 4, "The README preview must show its fictional meetings")
        let view = hostingView(MenuBarControlView(), model: model)
        try writePreview(view, to: URL(fileURLWithPath: path))
        if let panels = ProcessInfo.processInfo.environment["BETTER_MEETING_PANELS_PREVIEW_PATH"] {
            let initialSize = view.fittingSize
            for (name, status): (String, AppUpdater.Status) in [
                ("ready", .ready("0.3.26")), ("ready-dark", .ready("0.3.26")),
                ("ready-busy", .ready("0.3.26")), ("downloading", .downloading),
                ("preparing", .preparing), ("failed", .failed)
            ] {
                let updates = AppUpdater(isBusy: { name == "ready-busy" })
                updates.canCheckForUpdates = true
                if case .ready = status { updates.showReady(toInstallAndRelaunch: { _ in }) }
                updates.status = status
                let updated = hostingView(
                    MenuBarControlView(), model: model, updates: updates,
                    scheme: name == "ready-dark" ? .dark : .light
                )
                XCTAssertEqual(updated.fittingSize.width, initialSize.width)
                XCTAssertEqual(updated.fittingSize.height, initialSize.height, "Update feedback must not resize the menu")
                try writePreview(updated, to: URL(fileURLWithPath: panels).appendingPathComponent("menu-update-\(name).png"))
            }
        }
    }

    @MainActor
    func testPreferencesPersistAndHistoryKeepsOlderUnfinishedMeetings() async throws {
        let (defaults, suite, temp) = try makeTempDefaults("BetterMeetingTests")
        defer { removeTempDefaults(defaults, suite: suite, root: temp) }
        // The saved folder starts elsewhere, so a persisted change of folder is detectable.
        let root = temp.appendingPathComponent("Meetings")
        for index in 0..<12 {
            let date = Date(timeIntervalSince1970: Double(index * 60))
            let folder = try MeetingArtifacts.createDirectory(in: root, title: "Meeting \(index)", recordedAt: date)
            if index == 0 {
                try Data([1]).write(to: folder.appendingPathComponent("audio.m4a"))
            } else {
                try MeetingArtifacts.write(title: "Meeting \(index)", recordedAt: date, duration: 60, segments: [], to: folder)
            }
        }
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        XCTAssertEqual(model.captureResolution, .pixels1440)
        XCTAssertEqual(model.captureQuality, .standard)
        model.setOutputFolder(root)
        model.selectedDisplayID = 42
        model.selectedMicrophoneID = "test-mic"
        model.captureResolution = .pixels1920
        model.captureQuality = .smooth
        let reopened = makeModel(defaults)
        await reopened.historyRefreshTask?.value
        XCTAssertEqual(reopened.outputRoot.path, root.path)
        XCTAssertEqual(reopened.selectedDisplayID, 42)
        XCTAssertEqual(reopened.selectedMicrophoneID, "test-mic")
        XCTAssertEqual(reopened.captureResolution, .pixels1920)
        XCTAssertEqual(reopened.captureQuality, .smooth)
        XCTAssertEqual(reopened.transcriptionHistory.count, 12)
        XCTAssertEqual(reopened.transcriptionHistory.first?.title, "Meeting 11")
        XCTAssertEqual(reopened.transcriptionHistory.last?.title, "Meeting 0", "Unfinished recordings stay in the list")
        XCTAssertEqual(reopened.unfinishedRecordings.map(\.title), ["Meeting 0"])
        XCTAssertEqual(reopened.terminationReply(), .terminateNow)
        defaults.set(999, forKey: "captureResolution")
        defaults.set(999, forKey: "captureQuality")
        let invalidPreferences = makeModel(defaults)
        XCTAssertEqual(invalidPreferences.captureResolution, .pixels1440)
        XCTAssertEqual(invalidPreferences.captureQuality, .standard)
    }

    @MainActor
    func testScreenCaptureStopCallbacksFinishOnceAndAllowAnotherRecording() async throws {
        let root = makeTempRoot()
        defer { removeTempRoot(root) }
        let recorder = MeetingRecorder()
        recorder.startCapture = { _ in
            recorder.recordingOutputDidStartRecording(try XCTUnwrap(recorder.recordingOutput))
        }
        let captureStopped = expectation(description: "finished output releases capture")
        recorder.stopCapture = { _ in captureStopped.fulfill() }
        let first = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        try await recorder.begin(first, to: root.appendingPathComponent("first.mp4"), microphone: nil, mode: .screen)
        let oldOutput = try XCTUnwrap(recorder.recordingOutput)
        var stops = 0
        let externallyStopped = expectation(description: "macOS stop finishes without an output callback")
        recorder.onUnexpectedStop = { error in
            XCTAssertNil(error)
            stops += 1
            externallyStopped.fulfill()
        }
        recorder.stream(first, didStopWithError: NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
        await fulfillment(of: [externallyStopped], timeout: 5)
        XCTAssertNil(recorder.recordingOutput)
        do {
            try await recorder.stop().value
            XCTFail("A stream stopped by macOS must no longer be recording")
        } catch RecorderError.notRecording {}

        let second = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        try await recorder.begin(second, to: root.appendingPathComponent("second.mp4"), microphone: nil, mode: .screen)
        let output = try XCTUnwrap(recorder.recordingOutput)
        let staleStop = expectation(description: "old output must not stop the current recording")
        staleStop.isInverted = true
        recorder.onUnexpectedStop = { _ in staleStop.fulfill() }
        recorder.recordingOutputDidFinishRecording(oldOutput)
        await fulfillment(of: [staleStop], timeout: 0.1)
        XCTAssertTrue(recorder.recordingOutput === output)
        let outputFinished = expectation(description: "next recording finishes once")
        recorder.onUnexpectedStop = { error in
            XCTAssertNil(error)
            stops += 1
            outputFinished.fulfill()
        }
        recorder.recordingOutputDidFinishRecording(output)
        await fulfillment(of: [outputFinished, captureStopped], timeout: 5)
        XCTAssertEqual(stops, 2, "A late callback from the old output must not finish the next recording")
        XCTAssertNil(recorder.recordingOutput)
    }

    @MainActor
    func testVideoPresetsRespectSourceSizeAndFrameRate() {
        for resolution in CaptureResolution.allCases {
            for quality in CaptureQuality.allCases {
                for source in [CGSize(width: 3840, height: 2160), CGSize(width: 2160, height: 3840),
                               CGSize(width: 1025, height: 769), CGSize(width: 5120, height: 1440)] {
                    let configuration = MeetingRecorder.videoConfiguration(
                        sourceSize: source, resolution: resolution, quality: quality
                    )
                    XCTAssertLessThanOrEqual(max(configuration.width, configuration.height), resolution.rawValue)
                    XCTAssertLessThanOrEqual(CGFloat(configuration.width), source.width)
                    XCTAssertLessThanOrEqual(CGFloat(configuration.height), source.height)
                    XCTAssertEqual(configuration.width % 2, 0)
                    XCTAssertEqual(configuration.height % 2, 0)
                    XCTAssertEqual(CGFloat(max(configuration.width, configuration.height)),
                                   min(CGFloat(resolution.rawValue), max(source.width, source.height)), accuracy: 2)
                    XCTAssertEqual(CGFloat(configuration.width) / CGFloat(configuration.height),
                                   source.width / source.height, accuracy: 0.01)
                    XCTAssertEqual(CMTimeGetSeconds(configuration.minimumFrameInterval), 1 / Double(quality.rawValue), accuracy: 0.0001)
                }
            }
        }
    }

    @MainActor
    func testRecordingAudioWarningClearsWithoutResizingOrRepeating() throws {
        _ = NSApplication.shared
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingAudioWarning")
        let model = makeModel(defaults)
        var announcements: [String] = []
        model.accessibilityAnnouncement = { announcements.append($0) }
        defer {
            model.fail(AppError.missingRecording)
            removeTempDefaults(defaults, suite: suite, root: root)
        }
        model.recording.didStart(at: Date())
        var warnings = 0, redraws = 0
        let observations = [model.recording.$audioWarning.sink { if $0 { warnings += 1 } }, model.objectWillChange.sink { redraws += 1 }]
        defer { observations.forEach { $0.cancel() } }
        let view = hostingView(MenuBarControlView(), model: model)
        let initialSize = view.fittingSize
        model.recording.checkAudio(elapsed: 29.99, audioDetected: false)
        XCTAssertFalse(model.recording.audioWarning)
        try writePanelPreview(view, name: "recording-normal")
        let redrawsBefore = redraws
        model.recording.checkAudio(elapsed: 30, audioDetected: false)
        XCTAssertTrue(model.recording.audioWarning)
        XCTAssertGreaterThan(redraws, redrawsBefore, "The menu observes the model, so the recording's warning must reach it")
        XCTAssertEqual(announcements, ["Recording started.", "No audio detected yet. Check your microphone and meeting audio."])
        model.recording.checkAudio(elapsed: 120, audioDetected: false)
        XCTAssertEqual(warnings, 1)
        XCTAssertEqual(model.state, .recording, "A warning must not stop recording")
        let warningView = hostingView(view.rootView, model: model)
        XCTAssertEqual(warningView.fittingSize, initialSize, "The warning must not move the recording controls")
        try writePanelPreview(warningView, name: "recording-audio-warning")
        let dark = hostingView(MenuBarControlView(), model: model, scheme: .dark)
        XCTAssertEqual(dark.fittingSize, initialSize)
        try writePanelPreview(dark, name: "recording-audio-warning-dark")
        let silence = try meterSample(0), tone = try meterSample(0.1)
        for source: SCStreamOutputType in [.microphone, .audio] {
            let recorder = MeetingRecorder()
            try recordLevel(of: silence, on: recorder, type: source)
            XCTAssertFalse(recorder.hasDetectedAudio)
            try recordLevel(of: tone, on: recorder, type: source)
            XCTAssertTrue(recorder.hasDetectedAudio, "Either source must count as detected audio")
            model.recording.checkAudio(elapsed: 120, audioDetected: recorder.hasDetectedAudio)
            XCTAssertFalse(model.recording.audioWarning)
            try recordLevel(of: silence, on: recorder, type: source)
            XCTAssertTrue(recorder.hasDetectedAudio, "Later silence must not erase the earlier signal")
            model.recording.checkAudio(elapsed: 600, audioDetected: recorder.hasDetectedAudio)
            XCTAssertFalse(model.recording.audioWarning)
        }
        XCTAssertEqual(warnings, 1)
        XCTAssertEqual(hostingView(view.rootView, model: model).fittingSize, initialSize)
        model.recording.didStart(at: Date())
        model.recording.checkAudio(elapsed: 30, audioDetected: false)
        XCTAssertEqual(warnings, 2, "A new recording must get its own warning")
        model.fail(AppError.missingRecording)
        XCTAssertFalse(model.recording.audioWarning)
        XCTAssertNil(model.recording.id)
        model.recording.checkAudio(elapsed: 60, audioDetected: false)
        XCTAssertFalse(model.recording.audioWarning, "A late timer callback must not warn after recording stops")
    }

    @MainActor
    func testRecordingHealthDetectsLostSourcesAndRecoveryDuringSilence() throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingSourceHealth")
        let model = makeModel(defaults)
        defer {
            model.fail(AppError.missingRecording)
            removeTempDefaults(defaults, suite: suite, root: root)
        }
        let recorder = MeetingRecorder()
        let silence = try meterSample(0), tone = try meterSample(0.1)
        let date = Date()
        let start = ContinuousClock.now
        for source: SCStreamOutputType in [.microphone, .audio] {
            try recordLevel(of: tone, on: recorder, type: source, at: start)
        }
        model.recording.didStart(at: date)
        let initialSize = hostingView(MenuBarControlView(), model: model).fittingSize
        try recordLevel(of: silence, on: recorder, type: .audio, at: start.advanced(by: .seconds(30)))
        model.recording.checkAudio(elapsed: 30, audioDetected: recorder.hasDetectedAudio,
                                  health: recorder.audioHealth(at: start.advanced(by: .seconds(30))))
        XCTAssertTrue(model.recording.audioWarning, "Audio heard earlier must not hide a disconnected microphone")
        XCTAssertEqual(model.recording.audioWarningTitle, "Microphone stopped sending audio")
        XCTAssertEqual(hostingView(MenuBarControlView(), model: model).fittingSize, initialSize)
        try recordLevel(of: silence, on: recorder, type: .microphone, at: start.advanced(by: .seconds(30)))
        model.recording.checkAudio(elapsed: 30, audioDetected: recorder.hasDetectedAudio,
                                  health: recorder.audioHealth(at: start.advanced(by: .seconds(30))))
        XCTAssertFalse(model.recording.audioWarning, "Silent buffers prove the sources recovered")
        try recordLevel(of: silence, on: recorder, type: .microphone, at: start.advanced(by: .seconds(41)))
        model.recording.checkAudio(elapsed: 41, audioDetected: recorder.hasDetectedAudio,
                                  health: recorder.audioHealth(at: start.advanced(by: .seconds(41))))
        XCTAssertEqual(model.recording.audioWarningTitle, "System audio stopped sending data")
        model.recording.checkAudio(elapsed: 60, audioDetected: recorder.hasDetectedAudio,
                                  health: recorder.audioHealth(at: start.advanced(by: .seconds(60))))
        XCTAssertEqual(model.recording.audioWarningTitle, "Audio sources stopped sending data")
        XCTAssertEqual(hostingView(MenuBarControlView(), model: model).fittingSize, initialSize)
        XCTAssertEqual(model.state, .recording)
    }

    /// A call app that opens the built-in microphone with voice processing leaves other apps a near-silent signal (measured: -44 to
    /// -79 dBFS). Buffers keep arriving, so only the level shows it; the warning must come after a short quiet and leave with speech.
    @MainActor
    func testQuietBuiltInMicrophoneWarnsUntilTheRecordingEnds() throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingQuietMicrophone")
        let model = makeModel(defaults)
        defer {
            model.fail(AppError.missingRecording)
            removeTempDefaults(defaults, suite: suite, root: root)
        }
        let recorder = MeetingRecorder()
        recorder.watchesQuietMicrophone = true
        let ducked = try meterSample(0.0001), tone = try meterSample(0.1)
        let start = ContinuousClock.now
        model.recording.didStart(at: Date())
        func check(_ seconds: Double) {
            let time = start.advanced(by: .seconds(seconds))
            try? recordLevel(of: tone, on: recorder, type: .audio, at: time)
            model.recording.checkAudio(elapsed: 30 + seconds, audioDetected: true, health: recorder.audioHealth(at: time))
        }
        try recordLevel(of: tone, on: recorder, type: .microphone, at: start)
        try recordLevel(of: ducked, on: recorder, type: .microphone, at: start.advanced(by: .seconds(1)))
        try recordLevel(of: ducked, on: recorder, type: .microphone, at: start.advanced(by: .seconds(10.5)))
        check(10.5)
        XCTAssertFalse(model.recording.audioWarning, "A pause in speech is not a silent microphone")
        try recordLevel(of: ducked, on: recorder, type: .microphone, at: start.advanced(by: .seconds(11.5)))
        check(11.5)
        XCTAssertEqual(model.recording.audioWarningTitle, RecordingAudioHealth.quietMicrophoneTitle)
        XCTAssertTrue(model.recording.audioWarning)
        try recordLevel(of: tone, on: recorder, type: .microphone, at: start.advanced(by: .seconds(12)))
        check(12)
        XCTAssertTrue(model.recording.audioWarning, "Voice processing lets loud speech through, so one heard frame keeps the warning")

        recorder.watchesQuietMicrophone = false
        try recordLevel(of: ducked, on: recorder, type: .microphone, at: start.advanced(by: .seconds(59.5)))
        check(60)
        XCTAssertFalse(model.recording.audioWarning, "An external microphone can have a floor below the meter")
    }

    @MainActor
    func testRecordingDiskPreflightAndWarningRecovery() throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingDiskSpace")
        let model = makeModel(defaults)
        defer {
            model.fail(AppError.missingRecording)
            removeTempDefaults(defaults, suite: suite, root: root)
        }
        XCTAssertThrowsError(try RecordingDiskSpace(availableBytes: 249_999_999).preflight())
        XCTAssertNoThrow(try RecordingDiskSpace(availableBytes: 250_000_000).preflight())
        XCTAssertNotNil(RecordingDiskSpace.read(at: root.appendingPathComponent("not-created/yet")))
        model.recording.didStart(at: Date())
        var announcements: [String] = []
        model.accessibilityAnnouncement = { announcements.append($0) }
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 1_900_000_000))
        XCTAssertTrue(try XCTUnwrap(model.recording.diskSpace).isLow)
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 1_800_000_000))
        XCTAssertEqual(announcements.count, 1, "Changing capacity must not repeat the same warning")
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 2_000_000_000))
        XCTAssertFalse(try XCTUnwrap(model.recording.diskSpace).isLow)
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 1_900_000_000))
        XCTAssertEqual(announcements.count, 2, "A new low-space episode must warn again")
        XCTAssertEqual(model.state, .recording)
        model.fail(AppError.missingRecording)
        XCTAssertNil(model.recording.diskSpace)
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 0))
        XCTAssertNil(model.recording.diskSpace, "Late callbacks must not warn after capture ends")
    }

    @MainActor
    func testRecordingStopsBeforeTheDriveFills() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingDiskStop")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let date = Date().addingTimeInterval(-150 * 60)
        let settings = SpeechSettings(engine: .whisper, speakerLabels: false)
        let folder = try MeetingArtifacts.createDirectory(in: root, title: "Long meeting", recordedAt: date)
        try await cacheEnglishTranscript(in: folder, settings: settings, text: "We kept talking.")
        let model = makeModel(defaults)
        model.speechSettings = settings
        model.transcriptionLanguages = ["en"]
        model.meetingTitle = "Long meeting"
        var announcements: [String] = []
        model.accessibilityAnnouncement = { announcements.append($0) }
        var stops = 0
        model.recording.stopCapture = { stops += 1; return Task {} }
        model.recording.activeFolder = folder
        model.recording.didStart(at: Date())
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 250_000_000))
        XCTAssertEqual(model.state, .recording, "Low space only warns while a recording can still start")
        // After 150 minutes the stop must also leave room for the audio export: 250 MB plus 2 MB per minute.
        model.recording.didStart(at: date)
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 550_000_000))
        XCTAssertEqual(model.state, .recording)
        model.recording.checkDiskSpace(RecordingDiskSpace(availableBytes: 549_999_999))
        XCTAssertEqual(model.state, .stopping, "A long recording must stop while its audio export still fits")
        XCTAssertEqual(announcements.last?.hasPrefix("Recording stopped with"), true)
        await model.processing.task?.value
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(MeetingArtifacts.meeting(in: folder)?.needsTranscription, false, "The stopped recording transcribes as usual")
    }

    @MainActor
    private func searchField(in view: NSView) -> NSSearchField? {
        (view as? NSSearchField) ?? view.subviews.lazy.compactMap { self.searchField(in: $0) }.first
    }

    private func meterSample(_ value: Float) throws -> CMSampleBuffer {
        let buffer = try silentBuffer(rate: 48_000, frames: 100)
        try XCTUnwrap(buffer.floatChannelData)[0].update(repeating: value, count: 100)
        return try audioSampleBuffer(buffer)
    }

    private func measured(_ buffer: AVAudioPCMBuffer) throws -> Double {
        try XCTUnwrap(MeetingRecorder.meterReading(audioSampleBuffer(buffer))?.level)
    }

    private func recordLevel(
        of sample: CMSampleBuffer, on recorder: MeetingRecorder, type: SCStreamOutputType,
        at time: ContinuousClock.Instant = .now
    ) throws {
        recorder.recordLevel(try XCTUnwrap(MeetingRecorder.meterReading(sample)?.level), type: type, at: time)
    }

    @MainActor
    func testAudioMeterHandlesSilenceStereoAndClipping() throws {
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: interleaved))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100))
            buffer.frameLength = 100
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<100 {
                channels[0][frame * buffer.stride] = 0
                channels[1][frame * buffer.stride] = 0
            }
            XCTAssertEqual(try measured(buffer), 0)
            for frame in 0..<100 { channels[1][frame * buffer.stride] = 0.1 }
            XCTAssertEqual(try measured(buffer), 2.0 / 3, accuracy: 0.001)
            for frame in 0..<100 { channels[1][frame * buffer.stride] = 2 }
            XCTAssertEqual(try measured(buffer), 1)
        }
        for commonFormat: AVAudioCommonFormat in [.pcmFormatInt16, .pcmFormatInt32] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: commonFormat, sampleRate: 48_000, channels: 1, interleaved: false))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100))
            buffer.frameLength = 100
            buffer.int16ChannelData?[0].update(repeating: 16384, count: 100)
            buffer.int32ChannelData?[0].update(repeating: 1073741824, count: 100)
            XCTAssertEqual(try measured(buffer), (20 * log10(0.5) + 60) / 60, accuracy: 0.001)
        }
    }

    @MainActor
    func testSearchFindsOlderTitlesAndEditedTranscripts() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingSearch")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        var oldest: URL?
        for index in 0..<12 {
            let date = Date(timeIntervalSince1970: Double(index * 60))
            let title = index == 0 ? "Café planning" : "Meeting \(index)"
            let folder = try MeetingArtifacts.createDirectory(in: root, title: title, recordedAt: date)
            try MeetingArtifacts.write(title: title, recordedAt: date, duration: 0, segments: [], to: folder)
            if index == 0 { oldest = folder }
        }
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        XCTAssertEqual(model.transcriptionHistory.count, 12)
        model.historyQuery = "cafe"
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["Café planning"])
        try "Edited notes about pricing".write(to: try XCTUnwrap(oldest).appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        model.historyQuery = "PRICING"
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["Café planning"])
        model.historyQuery = "missing"
        model.historyQuery = "  "
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.count, 12, "Cancelled search must not replace newer results")
        XCTAssertFalse(model.searchingHistory)
    }

    @MainActor
    func testHistoryRefreshKeepsResultsAndIgnoresAnOldFolderScan() async throws {
        let (defaults, suite, root) = try makeTempDefaults("BetterMeetingHistory")
        defer { removeTempDefaults(defaults, suite: suite, root: root) }
        let oldRoot = root.appendingPathComponent("old")
        let newRoot = root.appendingPathComponent("new")
        for (destination, title) in [(oldRoot, "Old meeting"), (newRoot, "New meeting")] {
            let folder = try MeetingArtifacts.createDirectory(in: destination, title: title, recordedAt: Date())
            try MeetingArtifacts.write(title: title, recordedAt: Date(), duration: 60, segments: [], to: folder)
        }
        defaults.set(oldRoot, forKey: "outputFolder")
        let model = makeModel(defaults)
        await model.historyRefreshTask?.value
        let started = expectation(description: "Scanning away from the main thread")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let oldResults = model.transcriptionHistory
        model.refreshHistory { _ in
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            release.wait()
            return oldResults
        }
        let oldScan = try XCTUnwrap(model.historyRefreshTask)
        await fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(model.transcriptionHistory, oldResults, "Keep results visible during a refresh")
        model.setOutputFolder(newRoot)
        XCTAssertTrue(model.transcriptionHistory.isEmpty, "A different folder must not show stale actions")
        model.historyQuery = "New"
        await model.historyRefreshTask?.value
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["New meeting"])
        release.signal()
        await oldScan.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["New meeting"], "An old scan must not replace the new folder")

        let disconnected = root.appendingPathComponent("disconnected")
        try FileManager.default.moveItem(at: newRoot, to: disconnected)
        model.refreshHistory()
        await model.historyRefreshTask?.value
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["New meeting"], "An unavailable folder must not look like an empty library")
        XCTAssertNotNil(model.historyError)
        try FileManager.default.moveItem(at: disconnected, to: newRoot)
        model.refreshHistory()
        await model.historyRefreshTask?.value
        await model.historySearchTask?.value
        XCTAssertEqual(model.transcriptionHistory.map(\.title), ["New meeting"])
        XCTAssertNil(model.historyError)
    }

    func testModelPreparationAcrossColdLaunches() async throws {
        guard let mode = ProcessInfo.processInfo.environment["BETTER_MEETING_MODEL_CHECK"] else {
            throw XCTSkip("Set BETTER_MEETING_MODEL_CHECK=prepare, then offline in a separate process to check the real model cache")
        }
        let cache = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/model-check")
        if mode == "offline" {
            XCTAssertNotNil(LocalTranscriber.cachedModelFolder(in: cache))
            URLProtocol.registerClass(OfflineRequests.self)
        }
        defer { URLProtocol.unregisterClass(OfflineRequests.self) }
        try await LocalTranscriber(downloadBase: cache).prepare { _ in }
        XCTAssertNotNil(LocalTranscriber.cachedModelFolder(in: cache))
    }
}

private final class OfflineRequests: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Cached model setup attempted a network request")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
