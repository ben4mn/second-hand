import CoreGraphics
import SecondHandCore

/// Builds tagged `CGEvent`s from one private `CGEventSource`.
///
/// The source has private state (our posts do not change what the system thinks
/// the hardware holds), carries `EventTag.value` as its user data, and turns off
/// local-event suppression so the user's real mouse and keyboard are never muted
/// while we post (the default suppresses them for 0.25 s after each post).
/// Every event is also stamped explicitly, so the tag never depends on the source.
final class EventFactory {
    let source: CGEventSource?

    init() {
        source = CGEventSource(stateID: .privateState)
        if let s = source {
            s.userData = EventTag.value
            s.localEventsSuppressionInterval = 0
            let permit: CGEventFilterMask = [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents]
            s.setLocalEventsFilterDuringSuppressionState(permit, state: .eventSuppressionStateSuppressionInterval)
            s.setLocalEventsFilterDuringSuppressionState(permit, state: .eventSuppressionStateRemoteMouseDrag)
        }
    }

    enum MousePhase { case down, up, drag }

    static func type(_ button: MouseButton, _ phase: MousePhase) -> CGEventType {
        switch (button, phase) {
        case (.left, .down): .leftMouseDown
        case (.left, .up): .leftMouseUp
        case (.left, .drag): .leftMouseDragged
        case (.right, .down): .rightMouseDown
        case (.right, .up): .rightMouseUp
        case (.right, .drag): .rightMouseDragged
        case (.middle, .down): .otherMouseDown
        case (.middle, .up): .otherMouseUp
        case (.middle, .drag): .otherMouseDragged
        }
    }

    static func cgButton(_ button: MouseButton) -> CGMouseButton {
        switch button {
        case .left: .left
        case .right: .right
        case .middle: .center
        }
    }

    func move(to p: CGPoint, dragging button: MouseButton?, flags: CGEventFlags) -> CGEvent? {
        if let button { return mouse(Self.type(button, .drag), at: p, button: button, clickState: 1, flags: flags) }
        return mouse(.mouseMoved, at: p, button: .left, clickState: 0, flags: flags)
    }

    /// A tap-sync marker: a pointer move to where the pointer already is, carrying `userData`
    /// (`EventTag.marker`) instead of the tag.
    /// Built here, not through `mouse`: a `CGEvent`'s user data can be set only once (a
    /// later set is ignored), so it must never carry the tag first.
    func marker(_ userData: Int64, at p: CGPoint, flags: CGEventFlags) -> CGEvent? {
        guard let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return nil }
        e.setIntegerValueField(.mouseEventClickState, value: 0)
        e.flags = flags
        e.setIntegerValueField(.eventSourceUserData, value: userData)
        return e.getIntegerValueField(.eventSourceUserData) == userData ? e : nil
    }

    func mouse(_ type: CGEventType, at p: CGPoint, button: MouseButton, clickState: Int, flags: CGEventFlags) -> CGEvent? {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p,
                              mouseButton: Self.cgButton(button)) else { return nil }
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(Self.cgButton(button).rawValue))
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        e.flags = flags
        return stamped(e)
    }

    func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) -> CGEvent? {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return nil }
        e.flags = CGEventFlags(rawValue: flags.rawValue | CGEventFlags.maskNonCoalesced.rawValue)
        return stamped(e)
    }

    func modifier(_ key: NamedKey, flags: CGEventFlags) -> CGEvent? {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: KeyCodes.code(for: key), keyDown: true) else { return nil }
        e.type = .flagsChanged
        e.flags = CGEventFlags(rawValue: flags.rawValue | CGEventFlags.maskNonCoalesced.rawValue)
        return stamped(e)
    }

    /// A typed character's key (`TypingPlanner`): its real key code and modifier flags, and
    /// its character as the event's text, so apps that read key codes and apps that read text
    /// both see it. Keypad keys carry the numeric-pad flag, as real hardware sets it.
    func typed(_ code: CGKeyCode, text: String, down: Bool, flags: CGEventFlags) -> CGEvent? {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return nil }
        let units = Array(text.utf16)
        e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        let pad: CGEventFlags = SystemKeyboardLayout.isKeypad(code) ? .maskNumericPad : []
        e.flags = CGEventFlags(rawValue: flags.rawValue | pad.rawValue | CGEventFlags.maskNonCoalesced.rawValue)
        return stamped(e)
    }

    /// A key event carrying `text` (at most `TextChunker.maxUnitsPerEvent` UTF-16 units).
    func unicode(_ text: String, down: Bool) -> CGEvent? {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { return nil }
        let units = Array(text.utf16)
        e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        e.flags = .maskNonCoalesced
        return stamped(e)
    }

    /// A scroll event. `lines` uses line units; otherwise pixel units.
    func scroll(wheel1: Int32, wheel2: Int32, lines: Bool, at p: CGPoint, flags: CGEventFlags) -> CGEvent? {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: lines ? .line : .pixel, wheelCount: 2,
                              wheel1: wheel1, wheel2: wheel2, wheel3: 0) else { return nil }
        e.location = p
        e.flags = flags
        return stamped(e)
    }

    private func stamped(_ e: CGEvent) -> CGEvent {
        EventTag.stamp(e)
        return e
    }
}
