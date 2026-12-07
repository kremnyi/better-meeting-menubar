import AppKit
import CoreAudio
import Foundation
import UserNotifications

enum MicrophoneMeeting {
    static let categoryID = "microphone-meeting"
    static let startActionID = "start-microphone-recording"
    static let requestID = "microphone-meeting"

    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: categoryID, actions: [
            UNNotificationAction(identifier: startActionID, title: "Start recording", options: [.foreground, .authenticationRequired])
        ], intentIdentifiers: [])
    }

    /// Names the app when Core Audio says which one holds the microphone.
    static func request(app: String?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "A call seems to be running"
        content.body = app.map { "\($0) is using the microphone. Record the call?" }
            ?? "Another app has been using the microphone. Record it?"
        content.categoryIdentifier = categoryID
        content.sound = .default
        return UNNotificationRequest(identifier: requestID, content: content, trigger: nil)
    }
}

/// The offer to stop a recording when the call behind it is over. It names the recording it was posted for.
enum CallEnded {
    static let categoryID = "call-ended"
    static let stopActionID = "stop-call-recording"
    static let recordingKey = "recordingID"

    static func requestID(_ recording: UUID) -> String { "call-ended-" + recording.uuidString }

    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: categoryID, actions: [
            UNNotificationAction(identifier: stopActionID, title: "Stop recording", options: [.foreground, .authenticationRequired])
        ], intentIdentifiers: [])
    }

    static func request(recording: UUID, app: String?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "The call seems to have ended"
        content.body = app.map { "\($0) stopped using the microphone. Stop recording?" }
            ?? "Other apps stopped using the microphone. Stop recording?"
        content.categoryIdentifier = categoryID
        content.userInfo = [recordingKey: recording.uuidString]
        content.sound = .default
        return UNNotificationRequest(identifier: requestID(recording), content: content, trigger: nil)
    }

    static func recording(in request: UNNotificationRequest) -> UUID? {
        (request.content.userInfo[recordingKey] as? String).flatMap(UUID.init(uuidString:))
    }
}

/// Decides from samples of the apps on the microphone when the call behind a recording is over. It is armed once an
/// app has held the microphone as long as a call would, so a recording that starts before the call still works.
struct CallEndWatch {
    enum Step: Equatable {
        case offer(apps: [String])
        case withdraw
    }

    let grace: Duration
    /// A longer gap between samples means the loop stalled; the apps may have come and gone unseen.
    let maxGap: Duration
    /// How long the apps must hold the microphone before their leaving counts: a voice note or dictation is no call.
    let hold: ([String]) -> Duration
    private var lastApps: [String] = []
    private var onSince: SuspendingClock.Instant?
    private var offSince: SuspendingClock.Instant?
    private var lastSample: SuspendingClock.Instant?
    private var offered = false

    init(grace: Duration, maxGap: Duration, hold: @escaping ([String]) -> Duration = { _ in .zero }) {
        self.grace = grace
        self.maxGap = maxGap
        self.hold = hold
    }

    /// The suspending clock stops while the Mac sleeps, so sleep does not count as time off the microphone.
    mutating func observe(_ apps: [String], at now: SuspendingClock.Instant) -> Step? {
        let stalled = lastSample.map { $0.duration(to: now) > maxGap } ?? false
        lastSample = now
        guard apps.isEmpty else {
            let since = onSince ?? now
            onSince = since
            if since.duration(to: now) >= hold(apps) { lastApps = apps }
            offSince = nil
            defer { offered = false }
            return offered ? .withdraw : nil
        }
        onSince = nil
        guard !lastApps.isEmpty else { return nil }
        guard let since = offSince, !stalled else { offSince = now; return nil }
        guard !offered, since.duration(to: now) >= grace else { return nil }
        offered = true
        return .offer(apps: lastApps)
    }
}

@MainActor
protocol MicrophoneUse: AnyObject {
    func start(_ onChange: @escaping (Bool) -> Void)
    func stop()
    /// Other apps recording from an input now, as bundle IDs or process names. Empty when Core Audio cannot tell.
    func apps() -> [String]
}

extension MicrophoneUse {
    func apps() -> [String] { [] }
}

/// Apps that hold the microphone, by the bundle ID of the process that holds it.
enum CallApps {
    /// These hold the microphone only for calls, so they are offered sooner. Messengers (Telegram, WhatsApp, Slack) also
    /// record voice notes and wait the full delay like any other app.
    private static let callOnly: [(prefix: String, name: String)] = [
        ("us.zoom.", "Zoom"),
        ("com.microsoft.teams", "Microsoft Teams"),
        ("com.apple.FaceTime", "FaceTime"),
        ("com.apple.avconferenced", "FaceTime"),
        ("com.cisco.webex", "Webex"),
        ("com.webex.", "Webex"),
    ]
    /// Safari records the microphone in WebKit's GPU process, which is no app NSWorkspace can name.
    private static let names = callOnly + [("com.apple.WebKit", "Safari")]

    static func isCall(_ app: String) -> Bool {
        callOnly.contains { app.hasPrefix($0.prefix) }
    }

    /// A macOS service such as Siri or dictation, or one that may capture the microphone for our own recording; never
    /// a call. FaceTime and Safari's WebKit process are Apple's too, but they carry calls.
    static func isSystem(_ app: String) -> Bool {
        app.hasPrefix("com.apple.") && !names.contains { app.hasPrefix($0.prefix) }
    }

    /// A known name, else the installed app's name, else the bundle ID or process name itself.
    static func name(of app: String) -> String {
        if let match = names.first(where: { app.hasPrefix($0.prefix) }) { return match.name }
        // A helper such as `com.example.App.helper` belongs to the app its ID starts with.
        var parts = app.split(separator: ".").map(String.init)
        while parts.count >= 2 {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: parts.joined(separator: ".")) {
                return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            }
            parts.removeLast()
        }
        return app
    }

    /// The app to name in an offer: a call app first, else the only other app on the microphone.
    static func offered(_ apps: [String]) -> String? {
        if let call = apps.first(where: isCall) { return name(of: call) }
        let names = Set(apps.map(name(of:)))
        return names.count == 1 ? names.first : nil
    }
}

/// Core Audio says only whether a device is recording somewhere, so this needs no microphone access.
@MainActor
final class SystemMicrophoneUse: MicrophoneUse {
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var report: ((Bool) -> Void)?

    func start(_ onChange: @escaping (Bool) -> Void) {
        guard report == nil else { return }
        report = onChange
        // Registered on the main queue, so the block already runs on the main actor.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.followDefaultDevice() }
        }
        defaultDeviceListener = listener
        var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        followDefaultDevice()
    }

    func stop() {
        leaveDevice()
        if let defaultDeviceListener {
            var address = Self.address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, defaultDeviceListener
            )
        }
        defaultDeviceListener = nil
        report = nil
    }

    private func followDefaultDevice() {
        guard report != nil else { return }
        leaveDevice()
        device = Self.defaultInputDevice()
        guard device != AudioObjectID(kAudioObjectUnknown) else { return report?(false) ?? () }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.publish() }
        }
        deviceListener = listener
        var address = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectAddPropertyListenerBlock(device, &address, .main, listener)
        publish()
    }

    private func leaveDevice() {
        guard let deviceListener, device != AudioObjectID(kAudioObjectUnknown) else { return }
        var address = Self.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        AudioObjectRemovePropertyListenerBlock(device, &address, .main, deviceListener)
        self.deviceListener = nil
        device = AudioObjectID(kAudioObjectUnknown)
    }

    private func publish() {
        report?(Self.isRecording(device))
    }

    func apps() -> [String] {
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        var size = UInt32(0)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        return processes.compactMap { process in
            var running = UInt32(0)
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddress = Self.address(kAudioProcessPropertyIsRunningInput)
            guard AudioObjectGetPropertyData(process, &runningAddress, 0, nil, &runningSize, &running) == noErr,
                  running != 0 else { return nil }
            var pid = pid_t(0)
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddress = Self.address(kAudioProcessPropertyPID)
            guard AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == noErr, pid != own else { return nil }
            var bundle: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var bundleAddress = Self.address(kAudioProcessPropertyBundleID)
            if AudioObjectGetPropertyData(process, &bundleAddress, 0, nil, &bundleSize, &bundle) == noErr,
               let id = bundle?.takeRetainedValue() as String?, !id.isEmpty {
                return id
            }
            // A command-line tool has no bundle ID; its process name is all there is to show.
            return NSRunningApplication(processIdentifier: pid)?.localizedName
                ?? ProcessInfo.processName(of: pid)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
    }

    static func defaultInputDevice() -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        return status == noErr ? device : AudioObjectID(kAudioObjectUnknown)
    }

    static func isRecording(_ device: AudioObjectID) -> Bool {
        var running = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }
}

@MainActor
final class MeetingDetector {
    var delay: TimeInterval = 30
    /// A known call app keeps the microphone for the whole call, so it needs less time to tell a call from a voice note.
    var callAppDelay: TimeInterval = 5
    /// Core Audio reports only changes, so a call that starts while the app is busy is re-checked at this interval.
    var busyRecheckInterval: TimeInterval = 5
    /// Core Audio lists processes, not changes of one, while we hold the microphone ourselves, so a recording is polled.
    var endPollInterval: TimeInterval = 3
    /// Long enough for a call to reconnect or switch rooms, short enough to still be useful. A drop shorter than this
    /// never fires.
    var endGrace: TimeInterval = 10
    private(set) var enabled = false
    private var endWatch: Task<Void, Never>?
    private var endOfferID: String?
    private let source: MicrophoneUse
    private let isBusy: () -> Bool
    private let post: (UNNotificationRequest) async -> Void
    private let remove: (String) -> Void
    private var waiting: Task<Void, Never>?
    private var suggested = false

    init(
        source: MicrophoneUse? = nil,
        isBusy: @escaping () -> Bool,
        post: @escaping (UNNotificationRequest) async -> Void = { await MeetingNotifications.post($0) },
        remove: @escaping (String) -> Void = MeetingNotifications.remove
    ) {
        self.source = source ?? SystemMicrophoneUse()
        self.isBusy = isBusy
        self.post = post
        self.remove = remove
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        guard enabled else { return withdraw(stopping: true) }
        Task { await MeetingNotifications.requestPermission() }
        source.start { [weak self] inUse in self?.microphoneUse(inUse) }
    }

    func microphoneUse(_ inUse: Bool) {
        guard enabled else { return }
        guard inUse else { return withdraw(stopping: false) }
        guard waiting == nil, !suggested else { return }
        let wait = source.apps().contains(where: CallApps.isCall) ? min(callAppDelay, delay) : delay
        waiting = Task { [busyRecheckInterval] in
            try? await Task.sleep(for: .seconds(wait))
            // Our own recording and a pending transcription also hold the microphone; wait them out.
            while !Task.isCancelled, isBusy() {
                try? await Task.sleep(for: .seconds(busyRecheckInterval))
            }
            guard !Task.isCancelled else { return }
            waiting = nil
            await suggest()
        }
    }

    /// Marked as suggested so the call is not offered again when the user's own recording ends mid-call.
    /// Only a recording on the watched default input ends with an idle event that clears the mark.
    func ownRecordingStarted(onWatchedMicrophone: Bool) {
        guard enabled else { return }
        withdraw(stopping: false)
        suggested = onWatchedMicrophone
    }

    /// Offers to stop this recording once the apps that used the microphone during it have left. Never stops it.
    func watchCallEnd(recordingID: UUID) {
        guard enabled else { return }
        endWatch?.cancel()
        let interval = endPollInterval
        let grace = endGrace
        let (callHold, otherHold) = (min(callAppDelay, delay), delay)
        endWatch = Task {
            var watch = CallEndWatch(grace: .seconds(grace), maxGap: .seconds(max(interval * 3, 1))) { apps in
                .seconds(apps.contains(where: CallApps.isCall) ? callHold : otherHold)
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                switch watch.observe(source.apps().filter { !CallApps.isSystem($0) }, at: .now) {
                case .offer(let apps)?:
                    let id = CallEnded.requestID(recordingID)
                    endOfferID = id
                    await post(CallEnded.request(recording: recordingID, app: CallApps.offered(apps)))
                    if Task.isCancelled { remove(id) }
                case .withdraw?: withdrawEndOffer()
                case nil: break
                }
            }
        }
    }

    func recordingEnded() {
        endWatch?.cancel()
        endWatch = nil
        withdrawEndOffer()
    }

    private func withdrawEndOffer() {
        if let endOfferID { remove(endOfferID) }
        endOfferID = nil
    }

    private func suggest() async {
        guard enabled, !isBusy() else { return }
        suggested = true
        await post(MicrophoneMeeting.request(app: CallApps.offered(source.apps())))
    }

    private func withdraw(stopping: Bool) {
        if stopping { recordingEnded() }
        waiting?.cancel()
        waiting = nil
        if suggested { remove(MicrophoneMeeting.requestID) }
        suggested = false
        if stopping { source.stop() }
    }
}

extension ProcessInfo {
    /// The short name the kernel keeps for a process, for one with no bundle.
    static func processName(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
