import AppKit
import AVFoundation
import CoreMedia
import Foundation
import SwiftUI
import XCTest
@testable import BetterMeetingApp

@MainActor
func hostingView(
    _ content: some View, model: AppModel, updates: AppUpdater? = nil, scheme: ColorScheme = .light
) -> NSHostingView<some View> {
    let view = NSHostingView(rootView: content
        .environmentObject(model)
        .environmentObject(updates ?? model.updates)
        .environment(\.colorScheme, scheme)
        .background(Color(nsColor: .windowBackgroundColor)))
    view.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    view.layoutSubtreeIfNeeded()
    return view
}

/// Writes a panel to `BETTER_MEETING_PANELS_PREVIEW_PATH/<name>.png`; without that variable the view is never built.
@MainActor
func writePanelPreview(_ view: @autoclosure () -> NSView, name: String) throws {
    guard let path = ProcessInfo.processInfo.environment["BETTER_MEETING_PANELS_PREVIEW_PATH"] else { return }
    try writePreview(view(), to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
}

@MainActor
func writePreview(_ view: NSView, to output: URL) throws {
    if view.appearance == nil { view.appearance = NSAppearance(named: .aqua) }
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    view.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    try writePNG(bitmap, to: output)
}

func writePNG(_ bitmap: NSBitmapImageRep, to output: URL) throws {
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output)
}

/// The test bundle has no asset catalog, and `BrandAssets.menuBarIcon` loads once per process. Every test that
/// draws the menu bar icon calls `menuBarIconAsset()` first, so the icon is the real artwork in any test order.
private let namedMenuBarIcon: NSImage? = {
    let asset = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Assets/MenuBarIconTemplate.png")
    let image = NSImage(contentsOf: asset)
    image?.setName("MenuBarIconTemplate")
    return image
}()

func menuBarIconAsset() throws -> NSImage {
    try XCTUnwrap(namedMenuBarIcon)
}

func makeTempRoot(_ label: String = "BetterMeeting") -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// The suite is a path inside the temp root. A named suite leaves an empty plist in
/// ~/Library/Preferences even after `removePersistentDomain`, one per test run.
func makeTempDefaults(_ label: String) throws -> (defaults: UserDefaults, suite: String, root: URL) {
    let root = makeTempRoot(label)
    let suite = root.appendingPathComponent("defaults").path
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defaults.set(root, forKey: "outputFolder")
    return (defaults, suite, root)
}

func removeTempRoot(_ root: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
    try? FileManager.default.removeItem(at: root)
}

/// Models made by `makeModel`, by the defaults they use. `removeTempDefaults` stops them first, so no timer,
/// meeting detector or model task outlives its test.
@MainActor private var modelsByDefaults: [ObjectIdentifier: [AppModel]] = [:]

/// Use instead of `AppModel(defaults:)`: the model is stopped when the test removes its temp defaults.
@MainActor
func makeModel(_ defaults: UserDefaults) -> AppModel {
    let model = AppModel(defaults: defaults)
    modelsByDefaults[ObjectIdentifier(defaults), default: []].append(model)
    return model
}

@MainActor
private func stopBackgroundWork(of model: AppModel) {
    model.recording.cancelStart()
    model.recording.stopTimer()
    if model.detectsMeetings { model.detectsMeetings = false }
    model.modelPreparationTask?.cancel()
    model.modelDownloadTask?.cancel()
    model.searchWarmupTask?.cancel()
    model.cancelModelUnload()
    model.processing.task?.cancel()
}

func removeTempDefaults(_ defaults: UserDefaults, suite: String, root: URL) {
    let stopModels = {
        MainActor.assumeIsolated {
            for model in modelsByDefaults.removeValue(forKey: ObjectIdentifier(defaults)) ?? [] {
                stopBackgroundWork(of: model)
            }
        }
    }
    // Async tests that are not on the main actor reach their defer on another thread.
    if Thread.isMainThread { stopModels() } else { DispatchQueue.main.sync(execute: stopModels) }
    defaults.removePersistentDomain(forName: suite)
    removeTempRoot(root)
}

extension XCTestCase {
    func temporaryRoot(_ label: String = "BetterMeeting") -> URL {
        let root = makeTempRoot(label)
        addTeardownBlock { removeTempRoot(root) }
        return root
    }

    func temporaryDefaults(_ label: String) throws -> (defaults: UserDefaults, root: URL) {
        let (defaults, suite, root) = try makeTempDefaults(label)
        addTeardownBlock { removeTempDefaults(defaults, suite: suite, root: root) }
        return (defaults, root)
    }

    @MainActor
    func temporaryModel(_ label: String) throws -> AppModel {
        try makeModel(temporaryDefaults(label).defaults)
    }
}

func silentBuffer(rate: Double, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    try XCTUnwrap(buffer.floatChannelData)[0].update(repeating: 0, count: Int(frames))
    return buffer
}

func audioSampleBuffer(_ buffer: AVAudioPCMBuffer, at time: Double = 0) throws -> CMSampleBuffer {
    var sample: CMSampleBuffer?
    XCTAssertEqual(CMAudioSampleBufferCreateWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
        makeDataReadyCallback: nil, refcon: nil, formatDescription: buffer.format.formatDescription,
        sampleCount: CMItemCount(buffer.frameLength),
        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: Int32(buffer.format.sampleRate)),
        packetDescriptions: nil, sampleBufferOut: &sample
    ), noErr)
    let result = try XCTUnwrap(sample)
    XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList), noErr)
    return result
}

/// The cached pass lets the production queue transcribe the meeting without a model.
func cacheEnglishTranscript(in folder: URL, settings: SpeechSettings, text: String) async throws {
    let scratch = makeTempRoot("Sample")
    defer { removeTempRoot(scratch) }
    let source = scratch.appendingPathComponent("sample.wav")
    let buffer = try silentBuffer(rate: 16_000, frames: 1_600)
    do { let file = try AVAudioFile(forWriting: source, settings: buffer.format.settings); try file.write(from: buffer) }
    let audio = folder.appendingPathComponent("audio.m4a")
    try await AudioExtractor.extract(from: source, to: audio) { _ in }
    _ = try await TranscriptionPasses.run(audioURL: audio, languages: ["en"], settings: settings, progressHandler: { _ in }) { _, _ in
        [ScoredSegment(start: 0, end: 0.1, text: text, lang: "en", score: -0.1, nospeech: 0)]
    }
}

@MainActor
func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}
