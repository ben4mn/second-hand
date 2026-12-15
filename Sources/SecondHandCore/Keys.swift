/// Modifier keys held during a chord.
public struct KeyModifiers: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let cmd = KeyModifiers(rawValue: 1 << 0)
    public static let ctrl = KeyModifiers(rawValue: 1 << 1)
    public static let opt = KeyModifiers(rawValue: 1 << 2)
    public static let shift = KeyModifiers(rawValue: 1 << 3)
    public static let fn = KeyModifiers(rawValue: 1 << 4)

    /// Canonical wire order and names: `cmd+ctrl+opt+shift+fn`.
    public static let canonicalOrder: [(KeyModifiers, String)] = [
        (.cmd, "cmd"), (.ctrl, "ctrl"), (.opt, "opt"), (.shift, "shift"), (.fn, "fn"),
    ]

    /// The modifier names in canonical order.
    public var names: [String] { Self.canonicalOrder.filter { contains($0.0) }.map(\.1) }
}

/// Keys with a name. Raw values are the canonical wire names.
/// Modifier keys are included so they can be pressed, held or released alone.
public enum NamedKey: String, Hashable, Sendable, Codable, CaseIterable {
    case `return`, tab, space, delete
    case forwardDelete = "forwarddelete"
    case escape
    case left, right, up, down
    case home, end
    case pageUp = "pageup"
    case pageDown = "pagedown"
    case capsLock = "capslock"
    case cmd, ctrl, opt, shift, fn
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10
    case f11, f12, f13, f14, f15, f16, f17, f18, f19, f20

    /// The modifier flag this key represents, if it is a modifier key.
    public var modifier: KeyModifiers? {
        switch self {
        case .cmd: .cmd
        case .ctrl: .ctrl
        case .opt: .opt
        case .shift: .shift
        case .fn: .fn
        default: nil
        }
    }
}

/// One key: either named, or a single printable character as it appears on the
/// US layout without shift (letters are lowercase in canonical form).
public enum Key: Hashable, Sendable {
    case named(NamedKey)
    case character(Character)
}

/// Modifiers plus one key, for example `cmd+shift+t`.
public struct KeyChord: Hashable, Sendable {
    public var modifiers: KeyModifiers
    public var key: Key

    public init(_ modifiers: KeyModifiers = [], _ key: Key) {
        self.modifiers = modifiers
        self.key = key
    }
}

/// What `hold` presses and keeps down.
public enum HoldTarget: Hashable, Sendable {
    case key(Key)
    case mouse(MouseButton)
}

/// What `release` lets go of.
public enum ReleaseTarget: Hashable, Sendable {
    case key(Key)
    case mouse(MouseButton)
    /// Every key and button this session is holding.
    case all
}
