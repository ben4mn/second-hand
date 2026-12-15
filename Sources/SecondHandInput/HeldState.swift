import CoreGraphics
import SecondHandCore

/// Every key and mouse button Hands currently holds down, including transient
/// presses inside a click or chord. `releaseAll` walks this table, so an abort at
/// any point leaves nothing stuck.
public struct HeldState: Hashable, Sendable {
    /// Held modifier keys, in press order.
    public private(set) var modifiers: [NamedKey] = []
    /// Held non-modifier keys by key code, in press order.
    public private(set) var keys: [CGKeyCode] = []
    /// Held mouse buttons, in press order.
    public private(set) var buttons: [MouseButton] = []

    public init() {}

    public var isEmpty: Bool { modifiers.isEmpty && keys.isEmpty && buttons.isEmpty }

    /// The modifier set the held modifier keys add up to.
    public var modifierSet: KeyModifiers {
        modifiers.reduce(into: KeyModifiers()) { set, k in if let m = k.modifier { set.insert(m) } }
    }

    /// Flags to put on events while these modifiers are held.
    public var flags: CGEventFlags { KeyCodes.flags(for: modifierSet) }

    public mutating func press(modifier k: NamedKey) { if !modifiers.contains(k) { modifiers.append(k) } }
    public mutating func release(modifier k: NamedKey) { modifiers.removeAll { $0 == k } }
    public mutating func press(key c: CGKeyCode) { if !keys.contains(c) { keys.append(c) } }
    public mutating func release(key c: CGKeyCode) { keys.removeAll { $0 == c } }
    public mutating func press(button b: MouseButton) { if !buttons.contains(b) { buttons.append(b) } }
    public mutating func release(button b: MouseButton) { buttons.removeAll { $0 == b } }

    public func isHolding(button b: MouseButton) -> Bool { buttons.contains(b) }
    public func isHolding(key c: CGKeyCode) -> Bool { keys.contains(c) }
    public func isHolding(modifier k: NamedKey) -> Bool { modifiers.contains(k) }

    /// The button drags should report, if any (first held).
    public var dragButton: MouseButton? { buttons.first }
}
