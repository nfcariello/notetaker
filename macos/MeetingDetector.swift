// MeetingDetector.swift: notices when a call app starts or stops using the microphone.
//
// Core Audio lists which processes are using audio input; no permission is
// needed to read it. Only known call apps and browsers count, so things like
// Siri listening in the background never trigger an offer.

import AppKit
import CoreAudio

struct MeetingApp: Equatable {
    let name: String
    let family: String   // the matched bundle ID prefix; one entry per app
}

final class MeetingDetector {
    /// Bundle ID prefixes of apps that host calls. Browsers cover Google Meet and
    /// other web calls; they need longer mic use before they count.
    private static let callApps: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"),
        ("com.microsoft.teams", "Microsoft Teams"),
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
        ("com.gotomeeting", "GoTo Meeting"),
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

    /// Bundle IDs of processes using the microphone (replaceable for testing).
    var microphoneUsers: () -> [String] = MeetingDetector.bundleIDsUsingMicrophone

    private var timer: Timer?
    private var usingMic: [String: (app: MeetingApp, since: Date, isBrowser: Bool)] = [:]
    private var inCall: [String: (app: MeetingApp, lastSeen: Date)] = [:]
    private let ownBundleID = Bundle.main.bundleIdentifier ?? ""

    /// Apps currently in a call.
    var activeCalls: [MeetingApp] { inCall.values.map(\.app) }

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
        var seen = Set<String>()
        for bundleID in microphoneUsers() where bundleID != ownBundleID {
            guard let (app, isBrowser) = Self.match(bundleID) else { continue }
            seen.insert(app.family)
            if inCall[app.family] != nil {
                inCall[app.family]?.lastSeen = now
            } else if let entry = usingMic[app.family] {
                let delay = entry.isBrowser ? browserStartDelay : startDelay
                if now.timeIntervalSince(entry.since) >= delay {
                    usingMic[app.family] = nil
                    inCall[app.family] = (app, now)
                    onCallStarted?(app)
                }
            } else {
                usingMic[app.family] = (app, now, isBrowser)
            }
        }
        for family in usingMic.keys where !seen.contains(family) {
            usingMic[family] = nil
        }
        for (family, entry) in inCall where !seen.contains(family) && now.timeIntervalSince(entry.lastSeen) >= endDelay {
            inCall[family] = nil
            onCallEnded?(entry.app)
        }
    }

    private static func match(_ bundleID: String) -> (MeetingApp, Bool)? {
        if let hit = callApps.first(where: { bundleID.hasPrefix($0.prefix) }) {
            return (MeetingApp(name: hit.name, family: hit.prefix), false)
        }
        if let hit = browsers.first(where: { bundleID.hasPrefix($0.prefix) }) {
            return (MeetingApp(name: hit.name, family: hit.prefix), true)
        }
        return nil
    }

    private static func bundleIDsUsingMicrophone() -> [String] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return [] }

        return processes.compactMap { process in
            var inputAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                          mScope: kAudioObjectPropertyScopeGlobal,
                                                          mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &inputAddress, 0, nil, &runningSize, &running) == noErr,
                  running != 0 else { return nil }

            var bundleAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                           mScope: kAudioObjectPropertyScopeGlobal,
                                                           mElement: kAudioObjectPropertyElementMain)
            var bundleID: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(process, &bundleAddress, 0, nil, &bundleSize, &bundleID) == noErr,
               let value = bundleID?.takeRetainedValue() as String?, !value.isEmpty {
                return value
            }
            // Some helper processes report no bundle ID; ask the process instead.
            var pidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                        mScope: kAudioObjectPropertyScopeGlobal,
                                                        mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == noErr else { return nil }
            return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        }
    }
}
