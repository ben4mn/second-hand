import SecondHandCore

// Parses one complete line. Works on UTF-8 bytes; all syntax is ASCII.

private let space: UInt8 = 0x20
private let tab: UInt8 = 0x09
private func isSpace(_ c: UInt8) -> Bool { c == space || c == tab }
private func isDigit(_ c: UInt8) -> Bool { (0x30...0x39).contains(c) }
private func lower(_ c: UInt8) -> UInt8 { (0x41...0x5A).contains(c) ? c + 32 : c }

/// Leading list markers models like to add: `- `, `* `, `+ `, `> `, `1. `, `1) `.
enum LinePrefix {
    enum Match: Equatable { case start(Int), needMore }

    static func skip(_ b: [UInt8], end: Int, final: Bool) -> Match {
        var i = 0
        while i < end, isSpace(b[i]) { i += 1 }
        guard i < end else { return final ? .start(i) : .needMore }
        let c = b[i]
        var markerEnd: Int?
        if c == 0x2D || c == 0x2A || c == 0x2B || c == 0x3E { // - * + >
            markerEnd = i + 1
        } else if isDigit(c) {
            var j = i
            while j < end, isDigit(b[j]) { j += 1 }
            guard j < end else { return final ? .start(i) : .needMore }
            if b[j] == 0x2E || b[j] == 0x29 { markerEnd = j + 1 } // . )
        }
        if let m = markerEnd {
            guard m < end else { return final ? .start(i) : .needMore }
            if isSpace(b[m]) {
                i = m
                while i < end, isSpace(b[i]) { i += 1 }
            }
        }
        return .start(i)
    }

    enum TypeOpen: Equatable { case body(Int), maybe, no }

    /// For streaming: does this partial line open a `type "` command, and where does
    /// the string body start? Must agree exactly with `LineParser`.
    static func typeOpen(_ b: [UInt8], end: Int) -> TypeOpen {
        guard case .start(let s) = skip(b, end: end, final: false) else { return .maybe }
        let kw: [UInt8] = Array("type".utf8)
        for k in 0..<4 {
            guard s + k < end else { return .maybe }
            if lower(b[s + k]) != kw[k] { return .no }
        }
        var j = s + 4
        guard j < end else { return .maybe }
        guard isSpace(b[j]) else { return .no }
        while j < end, isSpace(b[j]) { j += 1 }
        guard j < end else { return .maybe }
        return b[j] == 0x22 ? .body(j + 1) : .no
    }
}

struct ArgError: Error { let message: String }

/// Argument scanner over one line's bytes.
struct ArgScanner {
    let b: [UInt8]
    var i: Int
    let end: Int
    var notes: [String] = []

    mutating func skipSpaces() { while i < end, isSpace(b[i]) { i += 1 } }

    func peek() -> UInt8? { i < end ? b[i] : nil }

    /// True at end of line or at a `#` comment.
    mutating func isDone() -> Bool {
        skipSpaces()
        return i >= end || b[i] == 0x23
    }

    mutating func eat(_ c: UInt8) -> Bool {
        if i < end, b[i] == c { i += 1; return true }
        return false
    }

    mutating func requireEnd() throws {
        if !isDone() {
            throw ArgError(message: "unexpected text: \(String(decoding: b[i..<end], as: UTF8.self))")
        }
    }

    /// The next whitespace-delimited word, lowercased.
    mutating func word() -> String? {
        skipSpaces()
        let start = i
        while i < end, !isSpace(b[i]) { i += 1 }
        guard i > start else { return nil }
        return String(decoding: b[start..<i].map(lower), as: UTF8.self)
    }

    func startsNumber() -> Bool {
        guard let c = peek() else { return false }
        if isDigit(c) { return true }
        if c == 0x2D || c == 0x2B, i + 1 < end, isDigit(b[i + 1]) { return true }
        return false
    }

    /// A decimal number at the cursor (no leading space skip).
    mutating func number() -> Double? {
        let start = i
        var j = i
        if j < end, b[j] == 0x2D || b[j] == 0x2B { j += 1 }
        let digitsStart = j
        while j < end, isDigit(b[j]) { j += 1 }
        guard j > digitsStart else { return nil }
        if j + 1 < end, b[j] == 0x2E, isDigit(b[j + 1]) {
            j += 1
            while j < end, isDigit(b[j]) { j += 1 }
        }
        i = j
        return Double(String(decoding: b[start..<j], as: UTF8.self))
    }

    mutating func int(_ what: String) throws -> Int {
        skipSpaces()
        guard let v = number() else { throw ArgError(message: "expected \(what)") }
        guard abs(v) < 1_000_000_000 else { throw ArgError(message: "\(what) out of range") }
        if v != v.rounded() { notes.append("rounded \(what) \(v)") }
        return Int(v.rounded())
    }

    mutating func point() throws -> ActionPoint {
        skipSpaces()
        let paren = eat(0x28)
        let x = try int("x")
        skipSpaces()
        let y: Int
        if eat(0x2C) {
            y = try int("y")
        } else if startsNumber() {
            notes.append("missing comma in point")
            y = try int("y")
        } else {
            throw ArgError(message: "expected x,y")
        }
        if paren { skipSpaces(); _ = eat(0x29) }
        return ActionPoint(x, y)
    }

    mutating func optionalPoint() throws -> ActionPoint? {
        skipSpaces()
        guard startsNumber() || peek() == 0x28 else { return nil }
        return try point()
    }

    /// Optional `,` separator between numbers (spaces also separate).
    mutating func comma() { skipSpaces(); _ = eat(0x2C) }

    /// Optional `->`, `→` or `to` between two points.
    mutating func arrow() {
        skipSpaces()
        if i + 1 < end, b[i] == 0x2D, b[i + 1] == 0x3E { i += 2; return }
        if i + 2 < end, b[i] == 0xE2, b[i + 1] == 0x86, b[i + 2] == 0x92 { i += 3; return }
        if i + 2 <= end, lower(b[i]) == 0x74, i + 1 < end, lower(b[i + 1]) == 0x6F,
           i + 2 == end || isSpace(b[i + 2]) { i += 2 }
    }

    mutating func string(_ what: String) throws -> String {
        skipSpaces()
        guard eat(0x22) else { throw ArgError(message: "expected quoted \(what)") }
        let d = JSONString.decode(b, from: i, end: end, final: true)
        i = d.next
        if !d.closed { notes.append("unterminated string") }
        return String(decoding: d.bytes, as: UTF8.self)
    }

    mutating func optionalString(_ what: String) throws -> String? {
        skipSpaces()
        return peek() == 0x22 ? try string(what) : nil
    }

    /// A duration: `500`, `500ms`, `1.5s`. Returns milliseconds.
    mutating func milliseconds() throws -> Int {
        skipSpaces()
        guard let v = number() else { throw ArgError(message: "expected milliseconds") }
        var ms = v
        skipSpaces()
        if i + 1 < end, lower(b[i]) == 0x6D, lower(b[i + 1]) == 0x73, i + 2 == end || isSpace(b[i + 2]) || b[i + 2] == 0x23 {
            i += 2
        } else if i < end, lower(b[i]) == 0x73, i + 1 == end || isSpace(b[i + 1]) || b[i + 1] == 0x23 {
            i += 1
            ms = v * 1000
        }
        guard ms >= 0, ms < 1_000_000_000 else { throw ArgError(message: "duration out of range") }
        return Int(ms.rounded())
    }
}

enum LineOutcome {
    case ignorable
    case command(Command, notes: [String])
    case issue(ParseIssue.Kind, String)
}

enum LineParser {
    static func parse(_ text: String) -> LineOutcome { parse(Array(text.utf8)) }

    static func parse(_ b: [UInt8]) -> LineOutcome {
        let end = b.count
        var i = 0
        while i < end, isSpace(b[i]) { i += 1 }
        if i == end { return .ignorable }
        if b[i] == 0x23 { return .ignorable } // # comment
        if i + 2 < end, b[i] == b[i + 1], b[i] == b[i + 2], b[i] == 0x60 || b[i] == 0x7E { return .ignorable } // ``` or ~~~
        guard case .start(let s) = LinePrefix.skip(b, end: end, final: true) else { return .ignorable }
        var j = s
        while j < end, !isSpace(b[j]) { j += 1 }
        let keyword = String(decoding: b[s..<j].map(lower), as: UTF8.self)
        var sc = ArgScanner(b: b, i: j, end: end)
        do {
            guard let cmd = try parseArgs(keyword, &sc) else {
                return .issue(.notACommand, "not a command")
            }
            return .command(cmd, notes: sc.notes)
        } catch let e as ArgError {
            return .issue(.invalidArguments, "\(keyword): \(e.message)")
        } catch {
            return .issue(.invalidArguments, "\(keyword): \(error)")
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func parseArgs(_ kw: String, _ s: inout ArgScanner) throws -> Command? {
        switch kw {
        case "frame":
            guard var w = s.word() else { throw ArgError(message: "expected frame id") }
            if w.hasPrefix("f") || w.hasPrefix("#") { w.removeFirst() }
            guard let id = UInt64(w) else { throw ArgError(message: "bad frame id") }
            try s.requireEnd()
            return .frame(FrameID(id))

        case "move":
            let p = try s.point()
            var speed: MoveSpeed?
            if !s.isDone() {
                guard let w = s.word(), let sp = MoveSpeed(rawValue: w) else { throw ArgError(message: "bad speed") }
                speed = sp
            }
            try s.requireEnd()
            return .move(to: p, speed: speed)

        case "click": return try click(&s, .left, 1)
        case "double-click", "doubleclick", "dclick": return try click(&s, .left, 2)
        case "triple-click", "tripleclick": return try click(&s, .left, 3)
        case "right-click", "rightclick", "rclick": return try click(&s, .right, 1)

        case "drag":
            let a = try s.point()
            s.arrow()
            let b = try s.point()
            try s.requireEnd()
            return .drag(from: a, to: b)

        case "scroll":
            var dy = 0, dx = 0
            s.skipSpaces()
            if s.startsNumber() {
                dy = try s.int("dy")
                s.skipSpaces()
                if s.eat(0x2C) { dx = try s.int("dx") }
            } else {
                guard let w = s.word() else { throw ArgError(message: "expected dy") }
                s.skipSpaces()
                let n = s.startsNumber() ? try s.int("amount") : 3
                switch w {
                case "down": dy = n
                case "up": dy = -n
                case "right": dx = n
                case "left": dx = -n
                default: throw ArgError(message: "expected dy or up/down/left/right")
                }
            }
            var at: ActionPoint?
            if !s.isDone() {
                guard s.word() == "at" else { throw ArgError(message: "expected 'at x,y'") }
                at = try s.point()
            }
            try s.requireEnd()
            return .scroll(dy: dy, dx: dx, at: at)

        case "type":
            let text = try s.string("text")
            if !s.isDone() { s.notes.append("trailing text ignored") }
            return .type(text)

        case "key", "press":
            var chords: [KeyChord] = []
            while let w = s.word() {
                guard let c = KeyNames.chord(w) else { throw ArgError(message: "unknown key '\(w)'") }
                chords.append(c)
            }
            guard !chords.isEmpty else { throw ArgError(message: "expected key") }
            return .key(chords)

        case "hold":
            guard let w = s.word() else { throw ArgError(message: "expected key or mouse") }
            let t: HoldTarget
            if w == "mouse" {
                t = .mouse(try optionalButton(&s))
            } else {
                guard let k = KeyNames.key(w) else { throw ArgError(message: "unknown key '\(w)'") }
                t = .key(k)
            }
            try s.requireEnd()
            return .hold(t)

        case "release":
            guard let w = s.word() else { throw ArgError(message: "expected key, mouse or all") }
            let t: ReleaseTarget
            if w == "all" {
                t = .all
            } else if w == "mouse" {
                t = .mouse(try optionalButton(&s))
            } else {
                guard let k = KeyNames.key(w) else { throw ArgError(message: "unknown key '\(w)'") }
                t = .key(k)
            }
            try s.requireEnd()
            return .release(t)

        case "wait":
            let ms = try s.milliseconds()
            try s.requireEnd()
            return .wait(ms: ms)

        case "wait-change", "waitchange", "wait_change":
            var ms: Int?
            if !s.isDone() { ms = try s.milliseconds() }
            try s.requireEnd()
            return .waitChange(timeoutMs: ms)

        case "say":
            let t = try s.string("text")
            try s.requireEnd()
            return .say(t)

        case "ask":
            let t = try s.string("question")
            try s.requireEnd()
            return .ask(t)

        case "confirm":
            let r = try s.string("reason")
            let p = try s.optionalPoint()
            try s.requireEnd()
            return .confirm(reason: r, at: p)

        case "done":
            let t = try s.optionalString("summary") ?? ""
            try s.requireEnd()
            return .done(t)

        case "point":
            let p = try s.point()
            let l = try s.optionalString("label")
            try s.requireEnd()
            return .point(p, label: l)

        case "circle":
            let p = try s.point()
            s.comma()
            let r = try s.int("radius")
            guard r >= 0 else { throw ArgError(message: "negative radius") }
            try s.requireEnd()
            return .circle(center: p, radius: r)

        case "arrow":
            let a = try s.point()
            s.arrow()
            let b = try s.point()
            try s.requireEnd()
            return .arrow(from: a, to: b)

        case "box", "rect":
            let p = try s.point()
            s.comma()
            let w = try s.int("width")
            s.comma()
            let h = try s.int("height")
            guard w >= 0, h >= 0 else { throw ArgError(message: "negative size") }
            try s.requireEnd()
            return .box(ActionRect(x: p.x, y: p.y, width: w, height: h))

        case "label":
            let p = try s.point()
            let t = try s.string("text")
            try s.requireEnd()
            return .label(p, text: t)

        case "clear":
            try s.requireEnd()
            return .clear

        case "open-app":
            let name = try s.string("app name")
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw ArgError(message: "empty app name") }
            try s.requireEnd()
            return .openApp(name)

        default:
            return nil
        }
    }

    private static func click(_ s: inout ArgScanner, _ button: MouseButton, _ count: Int) throws -> Command {
        var at = try s.optionalPoint()
        var button = button, count = count
        while !s.isDone() {
            let w = s.word()!
            if let b = MouseButton(rawValue: w) {
                button = b
            } else if w.hasPrefix("x"), let n = Int(w.dropFirst()), (1...10).contains(n) {
                count = n
            } else if w == "at", at == nil {
                at = try s.point()
            } else {
                throw ArgError(message: "unexpected '\(w)'")
            }
        }
        return .click(at: at, button: button, count: count)
    }

    private static func optionalButton(_ s: inout ArgScanner) throws -> MouseButton {
        if s.isDone() { return .left }
        guard let w = s.word(), let b = MouseButton(rawValue: w) else { throw ArgError(message: "expected left, right or middle") }
        return b
    }
}

/// Key name vocabulary, aliases included.
public enum KeyNames {
    static let aliases: [String: String] = [
        "enter": "return", "ret": "return", "esc": "escape", "backspace": "delete", "bksp": "delete",
        "del": "delete", "fwddelete": "forwarddelete", "forward-delete": "forwarddelete",
        "pgup": "pageup", "page-up": "pageup", "pgdn": "pagedown", "page-down": "pagedown",
        "command": "cmd", "meta": "cmd", "super": "cmd", "⌘": "cmd",
        "control": "ctrl", "ctl": "ctrl", "⌃": "ctrl",
        "option": "opt", "alt": "opt", "⌥": "opt", "⇧": "shift",
        "caps": "capslock", "spacebar": "space",
        "arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down",
    ]
    static let characterNames: [String: Character] = ["plus": "+", "minus": "-", "hash": "#", "comma": ","]

    /// Parses one key name (`a`, `return`, `esc`, `shift`, `plus`).
    public static func key(_ raw: String) -> Key? {
        let w = raw.lowercased()
        if let c = characterNames[w] { return .character(c) }
        if let n = NamedKey(rawValue: aliases[w] ?? w) { return .named(n) }
        if w.count == 1, let c = w.first, !c.isWhitespace { return .character(c) }
        return nil
    }

    /// Parses a chord like `cmd+shift+t`, `cmd++` or `+`.
    public static func chord(_ token: String) -> KeyChord? {
        if token == "+" { return KeyChord([], .character("+")) }
        var parts: [String]
        if token.hasSuffix("++"), token.count > 2 {
            parts = token.dropLast(2).split(separator: "+", omittingEmptySubsequences: false).map(String.init) + ["+"]
        } else {
            parts = token.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        }
        guard !parts.contains(where: \.isEmpty), let last = parts.popLast(), let mainKey = key(last) else { return nil }
        var mods: KeyModifiers = []
        for p in parts {
            guard case .named(let n)? = key(p), let m = n.modifier else { return nil }
            mods.insert(m)
        }
        return KeyChord(mods, mainKey)
    }

    /// Canonical wire name of a key.
    public static func name(_ key: Key) -> String {
        switch key {
        case .named(let n): n.rawValue
        case .character("+"): "plus"
        case .character(" "): "space"
        case .character(let c): String(c)
        }
    }

    /// Canonical wire form of a chord, modifiers in `cmd+ctrl+opt+shift+fn` order.
    public static func name(_ chord: KeyChord) -> String {
        (chord.modifiers.names + [name(chord.key)]).joined(separator: "+")
    }
}
