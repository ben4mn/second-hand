import SecondHandCore

extension Command {
    /// The canonical action-language line for this command, without a newline.
    ///
    /// Round trip: for every case except `typeDelta`, parsing `line` yields this
    /// command again, provided it is in canonical form (character keys lowercase,
    /// click count 1...10, element ids 1 or more, element labels not blank, non-negative
    /// waits, radii and box sizes).
    /// `typeDelta(s)` serializes as `type "s"`, which types the same text.
    public var line: String {
        switch self {
        case .frame(let id):
            return "frame \(id.rawValue)"
        case .move(let p, let speed):
            return "move \(p)" + (speed.map { " \($0.rawValue)" } ?? "")
        case .click(let p, let button, let count):
            var s = "click"
            if let p { s += " \(p)" }
            if button != .left { s += " \(button.rawValue)" }
            if count != 1 { s += " x\(count)" }
            return s
        case .clickElement(let target, let button, let count):
            var s = "click"
            if let id = target.id { s += " \(id)" }
            if let label = target.label { s += " \(JSONString.encode(label))" }
            if button != .left { s += " \(button.rawValue)" }
            if count != 1 { s += " x\(count)" }
            return s
        case .drag(let a, let b):
            return "drag \(a) -> \(b)"
        case .scroll(let dy, let dx, let at):
            var s = "scroll \(dy)"
            if dx != 0 { s += ",\(dx)" }
            if let at { s += " at \(at)" }
            return s
        case .type(let t), .typeDelta(let t):
            return "type \(JSONString.encode(t))"
        case .key(let chords):
            return "key " + chords.map(KeyNames.name).joined(separator: " ")
        case .hold(let t):
            switch t {
            case .key(let k): return "hold \(KeyNames.name(k))"
            case .mouse(let b): return b == .left ? "hold mouse" : "hold mouse \(b.rawValue)"
            }
        case .release(let t):
            switch t {
            case .key(let k): return "release \(KeyNames.name(k))"
            case .mouse(let b): return b == .left ? "release mouse" : "release mouse \(b.rawValue)"
            case .all: return "release all"
            }
        case .wait(let ms):
            return "wait \(ms)"
        case .waitChange(let ms):
            return "wait-change" + (ms.map { " \($0)" } ?? "")
        case .say(let t):
            return "say \(JSONString.encode(t))"
        case .ask(let t):
            return "ask \(JSONString.encode(t))"
        case .confirm(let r, let p):
            return "confirm \(JSONString.encode(r))" + (p.map { " \($0)" } ?? "")
        case .done(let t):
            return "done \(JSONString.encode(t))"
        case .point(let p, let label):
            return "point \(p)" + (label.map { " \(JSONString.encode($0))" } ?? "")
        case .circle(let c, let r):
            return "circle \(c),\(r)"
        case .arrow(let a, let b):
            return "arrow \(a) -> \(b)"
        case .box(let r):
            return "box \(r)"
        case .label(let p, let t):
            return "label \(p) \(JSONString.encode(t))"
        case .clear:
            return "clear"
        case .openApp(let name):
            return "open-app \(JSONString.encode(name))"
        }
    }
}

extension ActionLanguage {
    /// Serializes commands one per line, each ending in a newline.
    public static func serialize(_ commands: [Command]) -> String {
        commands.map { $0.line + "\n" }.joined()
    }
}
