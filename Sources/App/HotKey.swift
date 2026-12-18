// HotKey.swift: a system-wide keyboard shortcut (no Accessibility permission needed).

import AppKit
import Carbon.HIToolbox

/// The shortcuts offered in the menu.
struct HotKeyPreset: Equatable {
    let id: String
    let keyCode: UInt32
    let carbonModifiers: UInt32
    let key: String                          // for NSMenuItem.keyEquivalent
    let modifiers: NSEvent.ModifierFlags     // for NSMenuItem.keyEquivalentModifierMask
    let label: String

    static let all: [HotKeyPreset] = [
        HotKeyPreset(id: "ctrl-opt-cmd-r", keyCode: UInt32(kVK_ANSI_R),
                     carbonModifiers: UInt32(controlKey | optionKey | cmdKey),
                     key: "r", modifiers: [.control, .option, .command], label: "⌃⌥⌘R"),
        HotKeyPreset(id: "ctrl-opt-cmd-n", keyCode: UInt32(kVK_ANSI_N),
                     carbonModifiers: UInt32(controlKey | optionKey | cmdKey),
                     key: "n", modifiers: [.control, .option, .command], label: "⌃⌥⌘N"),
        HotKeyPreset(id: "shift-opt-cmd-r", keyCode: UInt32(kVK_ANSI_R),
                     carbonModifiers: UInt32(shiftKey | optionKey | cmdKey),
                     key: "r", modifiers: [.shift, .option, .command], label: "⌥⇧⌘R"),
    ]
    static let defaultID = "ctrl-opt-cmd-r"
    static let offID = "off"

    static func with(id: String) -> HotKeyPreset? { all.first { $0.id == id } }
}

/// Registers one global shortcut and calls `action` on the main thread when it's pressed.
final class HotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void

    /// Returns nil if the shortcut couldn't be registered (e.g. another app owns it).
    init?(_ preset: HotKeyPreset, action: @escaping () -> Void) {
        self.action = action
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { hotKey.action() }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        guard installed == noErr else { return nil }

        let id = EventHotKeyID(signature: OSType(0x4E54_4B59), id: 1) // 'NTKY'
        let registered = RegisterEventHotKey(preset.keyCode, preset.carbonModifiers, id,
                                             GetApplicationEventTarget(), 0, &hotKeyRef)
        guard registered == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
