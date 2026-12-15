import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SecondHandCore

/// Virtual key codes and flags for named keys and modifiers (ANSI hardware positions).
public enum KeyCodes {
    public static let escape = CGKeyCode(kVK_Escape)

    /// The virtual key code of a named key.
    public static func code(for key: NamedKey) -> CGKeyCode {
        let v: Int
        switch key {
        case .return: v = kVK_Return
        case .tab: v = kVK_Tab
        case .space: v = kVK_Space
        case .delete: v = kVK_Delete
        case .forwardDelete: v = kVK_ForwardDelete
        case .escape: v = kVK_Escape
        case .left: v = kVK_LeftArrow
        case .right: v = kVK_RightArrow
        case .up: v = kVK_UpArrow
        case .down: v = kVK_DownArrow
        case .home: v = kVK_Home
        case .end: v = kVK_End
        case .pageUp: v = kVK_PageUp
        case .pageDown: v = kVK_PageDown
        case .capsLock: v = kVK_CapsLock
        case .cmd: v = kVK_Command
        case .ctrl: v = kVK_Control
        case .opt: v = kVK_Option
        case .shift: v = kVK_Shift
        case .fn: v = kVK_Function
        case .f1: v = kVK_F1
        case .f2: v = kVK_F2
        case .f3: v = kVK_F3
        case .f4: v = kVK_F4
        case .f5: v = kVK_F5
        case .f6: v = kVK_F6
        case .f7: v = kVK_F7
        case .f8: v = kVK_F8
        case .f9: v = kVK_F9
        case .f10: v = kVK_F10
        case .f11: v = kVK_F11
        case .f12: v = kVK_F12
        case .f13: v = kVK_F13
        case .f14: v = kVK_F14
        case .f15: v = kVK_F15
        case .f16: v = kVK_F16
        case .f17: v = kVK_F17
        case .f18: v = kVK_F18
        case .f19: v = kVK_F19
        case .f20: v = kVK_F20
        }
        return CGKeyCode(v)
    }

    /// Flags real hardware sets on these keys: arrows carry numeric-pad and fn,
    /// the navigation block and F-keys carry fn. Some apps check them.
    public static func implicitFlags(for key: NamedKey) -> CGEventFlags {
        switch key {
        case .left, .right, .up, .down: [.maskNumericPad, .maskSecondaryFn]
        case .home, .end, .pageUp, .pageDown, .forwardDelete: .maskSecondaryFn
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10,
             .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20: .maskSecondaryFn
        default: []
        }
    }

    /// Device-independent flag for one modifier, plus the left-hand device bit real
    /// keyboards set (NX_DEVICEL*KEYMASK).
    public static func flags(for modifier: KeyModifiers) -> CGEventFlags {
        var f: CGEventFlags = []
        if modifier.contains(.cmd) { f.formUnion(CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x08)) }
        if modifier.contains(.ctrl) { f.formUnion(CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x01)) }
        if modifier.contains(.opt) { f.formUnion(CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)) }
        if modifier.contains(.shift) { f.formUnion(CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x02)) }
        if modifier.contains(.fn) { f.formUnion(.maskSecondaryFn) }
        return f
    }

    /// The modifier keys, as named keys, in canonical press order.
    public static let modifierKeys: [(KeyModifiers, NamedKey)] = [
        (.cmd, .cmd), (.ctrl, .ctrl), (.opt, .opt), (.shift, .shift), (.fn, .fn),
    ]

    /// The named key for a single modifier flag.
    public static func namedKey(for modifier: KeyModifiers) -> NamedKey? {
        modifierKeys.first { $0.0 == modifier }?.1
    }
}

/// How to produce one character with a physical key.
public struct KeyStroke: Hashable, Sendable {
    public var keyCode: CGKeyCode
    public var shift: Bool
    public var option: Bool

    public init(_ keyCode: CGKeyCode, shift: Bool = false, option: Bool = false) {
        self.keyCode = keyCode
        self.shift = shift
        self.option = option
    }

    /// Modifiers the layout needs for this character.
    public var modifiers: KeyModifiers {
        var m: KeyModifiers = []
        if shift { m.insert(.shift) }
        if option { m.insert(.opt) }
        return m
    }
}

/// Maps characters to physical keys for `key` chords. Typing does not use this
/// (it sends Unicode strings), so any character can be typed on any layout.
public protocol KeyboardLayout: Sendable {
    func stroke(for character: Character) -> KeyStroke?
}

/// A fixed character table.
public struct TableKeyboardLayout: KeyboardLayout {
    public let table: [Character: KeyStroke]

    public init(_ table: [Character: KeyStroke]) {
        self.table = table
    }

    public func stroke(for character: Character) -> KeyStroke? { table[character] }
}

/// Tries each layout in order.
public struct LayeredKeyboardLayout: KeyboardLayout {
    public let layers: [any KeyboardLayout]

    public init(_ layers: [any KeyboardLayout]) {
        self.layers = layers
    }

    public func stroke(for character: Character) -> KeyStroke? {
        for layer in layers {
            if let s = layer.stroke(for: character) { return s }
        }
        return nil
    }
}

/// The US ANSI layout. The fallback when the system layout has no key for a character.
public struct USKeyboardLayout: KeyboardLayout {
    public init() {}

    public func stroke(for character: Character) -> KeyStroke? { Self.table[character] }

    public static let table: [Character: KeyStroke] = {
        let base: [(Character, Int)] = [
            ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
            ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
            ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O),
            ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
            ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y),
            ("z", kVK_ANSI_Z),
            ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3), ("4", kVK_ANSI_4),
            ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7), ("8", kVK_ANSI_8), ("9", kVK_ANSI_9),
            ("-", kVK_ANSI_Minus), ("=", kVK_ANSI_Equal), ("[", kVK_ANSI_LeftBracket), ("]", kVK_ANSI_RightBracket),
            ("\\", kVK_ANSI_Backslash), (";", kVK_ANSI_Semicolon), ("'", kVK_ANSI_Quote), (",", kVK_ANSI_Comma),
            (".", kVK_ANSI_Period), ("/", kVK_ANSI_Slash), ("`", kVK_ANSI_Grave), (" ", kVK_Space),
        ]
        let shifted: [(Character, Character)] = [
            ("!", "1"), ("@", "2"), ("#", "3"), ("$", "4"), ("%", "5"), ("^", "6"), ("&", "7"), ("*", "8"),
            ("(", "9"), (")", "0"), ("_", "-"), ("+", "="), ("{", "["), ("}", "]"), ("|", "\\"), (":", ";"),
            ("\"", "'"), ("<", ","), (">", "."), ("?", "/"), ("~", "`"),
        ]
        var t: [Character: KeyStroke] = [:]
        for (c, code) in base { t[c] = KeyStroke(CGKeyCode(code)) }
        for (c, code) in base where c.isLetter {
            t[Character(c.uppercased())] = KeyStroke(CGKeyCode(code), shift: true)
        }
        for (c, b) in shifted { t[c] = KeyStroke(t[b]!.keyCode, shift: true) }
        return t
    }()
}

/// The user's current keyboard layout, read with `TISCopyCurrentKeyboardLayoutInputSource`
/// and `UCKeyTranslate`.
public enum SystemKeyboardLayout {
    /// Current layout, then the current ASCII-capable layout (what shortcuts use on
    /// non-Latin layouts), then US ANSI. Text Input Sources must be read on the main thread.
    @MainActor
    public static func current() -> any KeyboardLayout {
        var layers: [any KeyboardLayout] = []
        if let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(), let t = layout(of: src) {
            layers.append(t)
        }
        if let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(), let t = layout(of: src) {
            layers.append(t)
        }
        layers.append(USKeyboardLayout())
        return LayeredKeyboardLayout(layers)
    }

    @MainActor
    static func layout(of source: TISInputSource) -> TableKeyboardLayout? {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        let table = translate(layoutData: data, keyboardType: UInt32(LMGetKbdType()))
        return table.isEmpty ? nil : TableKeyboardLayout(table)
    }

    /// Builds a character table from `uchr` data by translating key codes 0..<128
    /// with no modifiers, shift, option and shift+option (first match wins, so plain
    /// keys beat shifted ones and the main block beats the keypad).
    public static func translate(layoutData: Data, keyboardType: UInt32) -> [Character: KeyStroke] {
        var table: [Character: KeyStroke] = [:]
        let states: [(UInt32, Bool, Bool)] = [(0, false, false), (UInt32(shiftKey >> 8), true, false),
                                              (UInt32(optionKey >> 8), false, true),
                                              (UInt32((shiftKey | optionKey) >> 8), true, true)]
        layoutData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
            for (state, shift, option) in states {
                for code in 0..<128 {
                    var dead: UInt32 = 0
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(base, UInt16(code), UInt16(kUCKeyActionDown), state, keyboardType,
                                                OptionBits(1 << kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
                    guard status == noErr, length > 0 else { continue }
                    let s = String(utf16CodeUnits: chars, count: length)
                    guard s.count == 1, let c = s.first, !c.isNewline,
                          !(c.unicodeScalars.first.map { CharacterSet.controlCharacters.contains($0) } ?? true),
                          table[c] == nil else { continue }
                    table[c] = KeyStroke(CGKeyCode(code), shift: shift, option: option)
                }
            }
        }
        return table
    }
}

/// Supplies the layout for `key` chords.
public protocol KeyboardLayoutProviding: Sendable {
    func layout() async -> any KeyboardLayout
}

/// A fixed layout (tests, or when the system layout should be ignored).
public struct FixedKeyboardLayoutProvider: KeyboardLayoutProviding {
    public let fixed: any KeyboardLayout
    public init(_ layout: any KeyboardLayout = USKeyboardLayout()) { fixed = layout }
    public func layout() async -> any KeyboardLayout { fixed }
}

/// Reads the system layout on the main actor, cached for `refreshInterval` seconds.
public actor SystemKeyboardLayoutProvider: KeyboardLayoutProviding {
    private var cached: (any KeyboardLayout, MonotonicInstant)?
    private let refreshInterval: Double

    public init(refreshInterval: Double = 2) {
        self.refreshInterval = refreshInterval
    }

    public func layout() async -> any KeyboardLayout {
        let now = MonotonicInstant.now()
        if let (l, at) = cached, now.seconds(since: at) < refreshInterval { return l }
        let l = await MainActor.run { SystemKeyboardLayout.current() }
        cached = (l, now)
        return l
    }
}
