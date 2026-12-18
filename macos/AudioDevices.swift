// AudioDevices.swift: lists microphones and looks devices up by UID.

import CoreAudio
import Foundation

struct InputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum AudioDevices {
    /// Virtual devices that call apps install to share computer sound. They carry
    /// the call's audio, not a microphone, so they're never offered as one.
    private static let callAppLoopbackUIDs = ["MSLoopbackDriverDevice", "ZoomAudioDevice", "zoom.us.zoomaudiodevice"]

    /// Microphones a person could pick, in Core Audio's order.
    static func inputs() -> [InputDevice] {
        deviceIDs().compactMap { id -> InputDevice? in
            guard hasInput(id), let uid = uid(of: id), isSelectable(uid: uid) else { return nil }
            return InputDevice(id: id, uid: uid, name: name(of: id) ?? uid)
        }
    }

    static func defaultInput() -> InputDevice? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        guard get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &id),
              id != kAudioObjectUnknown, let uid = uid(of: id) else { return nil }
        return InputDevice(id: id, uid: uid, name: name(of: id) ?? uid)
    }

    static func device(uid: String) -> InputDevice? {
        inputs().first { $0.uid == uid }
    }

    static func isSelectable(uid: String) -> Bool {
        !uid.hasPrefix("notetaker.") && !callAppLoopbackUIDs.contains { uid.hasPrefix($0) }
    }

    /// The real microphone behind a device another process is using. Apps that use
    /// Apple's voice processing (FaceTime, some web calls) record through a private
    /// aggregate device; this looks inside it for a microphone we can open too.
    static func microphone(behind id: AudioDeviceID) -> InputDevice? {
        if let uid = uid(of: id), let device = device(uid: uid) { return device }
        var address = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var subdevices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &subdevices) == noErr else { return nil }
        let candidates = inputs()
        return subdevices.lazy.compactMap { sub in candidates.first { $0.id == sub } }.first
    }

    // MARK: - Core Audio helpers

    private static func deviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    static func uid(of id: AudioDeviceID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }
    static func name(of id: AudioDeviceID) -> String? { string(id, kAudioObjectPropertyName) }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty else { return nil }
        return string
    }

    private static func get(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout UInt32) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
    }
}
