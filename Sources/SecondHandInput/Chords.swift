import CoreGraphics
import SecondHandCore

/// One low-level keyboard step of a chord.
public enum KeyStep: Hashable, Sendable {
    /// A modifier key goes down (`down == true`) or up: a `flagsChanged` event carrying `flags`.
    case modifier(NamedKey, down: Bool, flags: CGEventFlags)
    /// A key down or up carrying `flags`.
    case key(CGKeyCode, down: Bool, flags: CGEventFlags)
    /// Type this text with Unicode key events (a chord without modifiers whose
    /// character has no key on the layout).
    case text(String)

    public static func == (a: KeyStep, b: KeyStep) -> Bool {
        switch (a, b) {
        case let (.modifier(k1, d1, f1), .modifier(k2, d2, f2)): k1 == k2 && d1 == d2 && f1.rawValue == f2.rawValue
        case let (.key(c1, d1, f1), .key(c2, d2, f2)): c1 == c2 && d1 == d2 && f1.rawValue == f2.rawValue
        case let (.text(t1), .text(t2)): t1 == t2
        default: false
        }
    }

    public func hash(into h: inout Hasher) {
        switch self {
        case let .modifier(k, d, f): h.combine(0); h.combine(k); h.combine(d); h.combine(f.rawValue)
        case let .key(c, d, f): h.combine(1); h.combine(c); h.combine(d); h.combine(f.rawValue)
        case let .text(t): h.combine(2); h.combine(t)
        }
    }
}

/// Turns `KeyChord`s into key steps.
public enum ChordPlanner {
    /// Plans one chord press. Modifiers already held (`held`) are neither pressed
    /// nor released; they only contribute their flags.
    ///
    /// Order: modifier downs (canonical order), key down, key up, modifier ups (reverse).
    /// A named modifier as the key (`key shift`, `cmd+shift`) is tapped with `flagsChanged`.
    /// Characters use the layout; if the layout needs shift/option for a character
    /// (for example `+` on US), those are added. A modifier-free character with no
    /// key on the layout is typed as text instead.
    public static func plan(_ chord: KeyChord, held: KeyModifiers = [], layout: any KeyboardLayout) throws(HandsError) -> [KeyStep] {
        var mods = chord.modifiers
        let keyCode: CGKeyCode
        var implicit: CGEventFlags = []
        var tappedModifier: NamedKey?

        switch chord.key {
        case .named(let named):
            if named.modifier != nil {
                tappedModifier = named
                keyCode = KeyCodes.code(for: named)
            } else {
                keyCode = KeyCodes.code(for: named)
                implicit = KeyCodes.implicitFlags(for: named)
            }
        case .character(let c):
            if let stroke = layout.stroke(for: c) {
                keyCode = stroke.keyCode
                mods.formUnion(stroke.modifiers)
            } else if mods.isEmpty {
                return [.text(String(c))]
            } else {
                throw .unmappableKey(String(c))
            }
        }

        var steps: [KeyStep] = []
        var active = held
        let toPress = KeyCodes.modifierKeys.filter { mods.contains($0.0) && !held.contains($0.0) }
        for (flag, name) in toPress {
            active.insert(flag)
            steps.append(.modifier(name, down: true, flags: KeyCodes.flags(for: active)))
        }
        if let m = tappedModifier, let flag = m.modifier {
            let wasActive = active.contains(flag)
            var with = active
            with.insert(flag)
            steps.append(.modifier(m, down: true, flags: KeyCodes.flags(for: with)))
            steps.append(.modifier(m, down: false, flags: KeyCodes.flags(for: wasActive ? active : active.subtracting(flag))))
        } else {
            let f = KeyCodes.flags(for: active).union(implicit)
            steps.append(.key(keyCode, down: true, flags: f))
            steps.append(.key(keyCode, down: false, flags: f))
        }
        for (flag, name) in toPress.reversed() {
            active.remove(flag)
            steps.append(.modifier(name, down: false, flags: KeyCodes.flags(for: active)))
        }
        return steps
    }
}
