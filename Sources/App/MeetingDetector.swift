// MeetingDetector.swift: notices when a call app starts or stops using the microphone.
//
// Core Audio lists which processes are using audio input; no permission is
// needed to read it. Only known call apps and browsers count, so things like
// Siri listening in the background never trigger an offer. Calls often run in a
// helper process (Chrome's audio service, Teams' media host, WebKit's GPU
// process), so each process is traced back to the app responsible for it.

import AppKit
import CoreAudio

struct MeetingApp: Equatable {
    let name: String
    let family: String   // the matched bundle ID prefix; one entry per app
    let isBrowser: Bool
}

/// A process that is using the microphone right now.
struct MicrophoneUser {
    var bundleIDs: [String]          // the app responsible for it, then its own
    var microphone: InputDevice?     // the microphone it's using, when known
}

final class MeetingDetector {
    /// Bundle ID prefixes of apps that host calls. Browsers cover Google Meet,
    /// Teams and Zoom on the web; they need longer mic use before they count.
    private static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"),
        ("com.microsoft.teams", "Microsoft Teams"),   // new Teams (teams2) and classic
        ("com.apple.FaceTime", "FaceTime"),
        ("com.cisco.webex", "Webex"),
        ("Cisco-Systems.Spark", "Webex"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.hnc.Discord", "Discord"),
        ("net.whatsapp.WhatsApp", "WhatsApp"),
        ("desktop.WhatsApp", "WhatsApp"),
        ("ru.keepcoder.Telegram", "Telegram"),
        ("com.skype", "Skype"),
        ("com.ringcentral", "RingCentral"),
        ("com.logmein.GoToMeeting", "GoTo Meeting"),
        ("com.gotomeeting", "GoTo Meeting"),
        ("com.amazon.Amazon-Chime", "Amazon Chime"),
    ]
    private static let browsers: [(prefix: String, name: String)] = [
        ("com.google.Chrome", "Google Chrome"),
        ("com.apple.Safari", "Safari"),
        ("com.apple.WebKit", "Safari"),
        ("company.thebrowser", "Arc"),
        ("org.mozilla.firefox", "Firefox"),
        ("com.microsoft.edgemac", "Microsoft Edge"),
        ("com.brave.Browser", "Brave"),
        ("com.vivaldi.Vivaldi", "Vivaldi"),
        ("com.operasoftware.Opera", "Opera"),
    ]

    private let startDelay: TimeInterval = 4       // call apps: mic in use this long = a call
    private let browserStartDelay: TimeInterval = 10
    private let endDelay: TimeInterval = 15        // mic released this long = the call ended

    var onCallStarted: ((MeetingApp) -> Void)?
    var onCallEnded: ((MeetingApp) -> Void)?
    /// The microphone a call is using changed (e.g. headphones picked in Teams).
    var onCallMicrophoneChanged: ((MeetingApp, InputDevice) -> Void)?

    /// Processes using the microphone (replaceable for testing).
    var microphoneUsers: () -> [MicrophoneUser] = MeetingDetector.currentMicrophoneUsers

    private var timer: Timer?
    private var usingMic: [String: (app: MeetingApp, since: Date)] = [:]
    private var inCall: [String: (app: MeetingApp, lastSeen: Date, microphone: InputDevice?)] = [:]
    private let ownBundleID = Bundle.main.bundleIdentifier ?? ""

    /// Apps currently in a call.
    var activeCalls: [MeetingApp] { inCall.values.map(\.app) }

    /// The microphone a call app is using, when Core Audio says.
    func microphone(for app: MeetingApp) -> InputDevice? { inCall[app.family]?.microphone }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        usingMic.removeAll()
        inCall.removeAll()
    }

    func poll(now: Date = Date()) {
        var seen: [String: (app: MeetingApp, microphone: InputDevice?)] = [:]
        for user in microphoneUsers() where !user.bundleIDs.contains(ownBundleID) {
            guard let app = Self.match(user.bundleIDs) else { continue }
            seen[app.family] = (app, seen[app.family]?.microphone ?? user.microphone)
        }

        for (family, user) in seen {
            if var call = inCall[family] {
                call.lastSeen = now
                let previous = call.microphone
                if let microphone = user.microphone { call.microphone = microphone }
                inCall[family] = call
                if let previous, let microphone = user.microphone, microphone != previous {
                    onCallMicrophoneChanged?(user.app, microphone)
                }
            } else if let pending = usingMic[family] {
                let delay = user.app.isBrowser ? browserStartDelay : startDelay
                if now.timeIntervalSince(pending.since) >= delay {
                    usingMic[family] = nil
                    inCall[family] = (user.app, now, user.microphone)
                    onCallStarted?(user.app)
                }
            } else {
                usingMic[family] = (user.app, now)
            }
        }
        for family in usingMic.keys where seen[family] == nil {
            usingMic[family] = nil
        }
        for (family, call) in inCall where seen[family] == nil && now.timeIntervalSince(call.lastSeen) >= endDelay {
            inCall[family] = nil
            onCallEnded?(call.app)
        }
    }

    /// The first bundle ID that belongs to a call app wins; browsers only if none does.
    private static func match(_ bundleIDs: [String]) -> MeetingApp? {
        for id in bundleIDs {
            if let hit = callApps.first(where: { id.hasPrefix($0.prefix) }) {
                return MeetingApp(name: hit.name, family: hit.prefix, isBrowser: false)
            }
        }
        for id in bundleIDs {
            if let hit = browsers.first(where: { id.hasPrefix($0.prefix) }) {
                return MeetingApp(name: hit.name, family: hit.prefix, isBrowser: true)
            }
        }
        return nil
    }

    // MARK: - Core Audio

    private static func currentMicrophoneUsers() -> [MicrophoneUser] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return [] }

        return processes.compactMap { process -> MicrophoneUser? in
            var running: UInt32 = 0
            guard read(process, kAudioProcessPropertyIsRunningInput, &running), running != 0 else { return nil }
            var ids: [String] = []
            var pid: pid_t = 0
            if read(process, kAudioProcessPropertyPID, &pid), pid > 0 {
                ids += owningAppBundleIDs(of: pid)
            }
            if let own = bundleID(of: process) { ids.append(own) }
            guard !ids.isEmpty else { return nil }
            return MicrophoneUser(bundleIDs: ids, microphone: inputDevice(of: process))
        }
    }

    /// Bundle IDs of the app responsible for a process (for helpers and XPC
    /// services, the app that launched them) and of the outermost .app it lives in.
    private static func owningAppBundleIDs(of pid: pid_t) -> [String] {
        var ids: [String] = []
        if let responsiblePID, case let owner = responsiblePID(pid), owner > 0,
           let id = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier
                ?? bundleIDOfApp(containing: executablePath(of: owner)) {
            ids.append(id)
        }
        if let id = bundleIDOfApp(containing: executablePath(of: pid)) { ids.append(id) }
        return ids
    }

    private typealias ResponsiblePIDFunction = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: ResponsiblePIDFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePIDFunction.self)
    }()

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func bundleIDOfApp(containing path: String?) -> String? {
        guard let path, let range = path.range(of: ".app/") else { return nil }
        return Bundle(path: String(path[..<range.lowerBound]) + ".app")?.bundleIdentifier
    }

    private static func bundleID(of process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr,
              let id = value?.takeRetainedValue() as String?, !id.isEmpty else { return nil }
        return id
    }

    private static func inputDevice(of process: AudioObjectID) -> InputDevice? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(process, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.lazy.compactMap { AudioDevices.microphone(behind: $0) }.first
    }

    private static func read(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr
    }

    private static func read(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout pid_t) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr
    }
}
