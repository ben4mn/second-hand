import AppKit
import Carbon.HIToolbox
import SecondHandCore
import SecondHandRuntime

/// A system-wide shortcut through Carbon's hot key API (no Accessibility needed).
@MainActor
final class HotkeyCenter {
    static let shared = HotkeyCenter()

    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: (() -> Void)?

    /// Registers `spec`, replacing the previous one. False if the system refused it
    /// (another app owns the combination).
    @discardableResult
    func register(_ spec: HotkeySpec) -> Bool {
        unregister()
        installHandlerOnce()
        let id = EventHotKeyID(signature: OSType(0x5348_4E44), id: 1) // "SHND"
        let status = RegisterEventHotKey(spec.keyCode, Self.carbonModifiers(spec.modifiers), id, GetApplicationEventTarget(), 0, &ref)
        if status != noErr {
            Log.app.error("Hotkey \(spec.display, privacy: .public) not registered: \(status)")
            ref = nil
            return false
        }
        return true
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }

    private func installHandlerOnce() {
        guard handler == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in HotkeyCenter.shared.action?() }
            return noErr
        }, 1, &type, nil, &handler)
    }

    static func carbonModifiers(_ m: KeyModifiers) -> UInt32 {
        var c: UInt32 = 0
        if m.contains(.cmd) { c |= UInt32(cmdKey) }
        if m.contains(.shift) { c |= UInt32(shiftKey) }
        if m.contains(.opt) { c |= UInt32(optionKey) }
        if m.contains(.ctrl) { c |= UInt32(controlKey) }
        return c
    }

    /// A `HotkeySpec` from a key-down event (the shortcut recorder).
    static func spec(from event: NSEvent) -> HotkeySpec {
        var m: KeyModifiers = []
        let f = event.modifierFlags
        if f.contains(.command) { m.insert(.cmd) }
        if f.contains(.shift) { m.insert(.shift) }
        if f.contains(.option) { m.insert(.opt) }
        if f.contains(.control) { m.insert(.ctrl) }
        return HotkeySpec(keyCode: UInt32(event.keyCode), modifiers: m, keyLabel: label(for: event))
    }

    private static let named: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    private static func label(for event: NSEvent) -> String {
        if let n = named[Int(event.keyCode)] { return n }
        return (event.charactersIgnoringModifiers ?? "?").uppercased()
    }
}
