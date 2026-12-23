import Foundation
import SecondHandCore
import SecondHandProtocol

// Quick requests (docs/agent-loop.md, "Quick requests"): a request whose whole text, once
// normalized, matches a small strict grammar is run by the loop itself, with no model call,
// through the same path as a model-written command. Anything else goes to the model as
// before. Nothing here logs the request or any part of it.

/// How far a quick scroll goes, in the action language's wheel notches.
public struct QuickScroll: Hashable, Sendable {
    public enum Direction: String, Hashable, Sendable, CaseIterable { case up, down, left, right }

    /// The words that set the amount.
    public enum Amount: Hashable, Sendable {
        /// None, or "more": `scroll`'s own default.
        case normal
        /// "a bit", "a little".
        case little
        /// "a lot".
        case lot
        /// "a page", "one page", and `page up` / `page down`.
        case page
    }

    public var direction: Direction
    public var amount: Amount

    public init(_ direction: Direction, _ amount: Amount = .normal) {
        self.direction = direction
        self.amount = amount
    }

    /// Wheel notches: 3 (the default of `scroll up|down|left|right` without a number) when no
    /// amount is said, 1 for a little, 12 for a page, 20 for a lot.
    public var notches: Int {
        switch amount {
        case .normal: 3
        case .little: 1
        case .page: 12
        case .lot: 20
        }
    }

    /// `scroll`'s `dy`: positive reveals content below.
    public var dy: Int {
        switch direction {
        case .down: notches
        case .up: -notches
        case .left, .right: 0
        }
    }

    /// `scroll`'s `dx`: positive reveals content to the right.
    public var dx: Int {
        switch direction {
        case .right: notches
        case .left: -notches
        case .up, .down: 0
        }
    }
}

/// One part of a quick request, as the grammar reads it, before any app is looked up.
public enum QuickStep: Hashable, Sendable {
    /// Open an app: the names to look up, in order (the first one without "the").
    case openApp(names: [String])
    /// Press one chord.
    case key(KeyChord)
    case scroll(QuickScroll)
}

/// One part of a quick request, ready to run.
public enum QuickCommand: Hashable, Sendable {
    /// `open-app` with the display name of the one app the request names.
    case openApp(String)
    /// `key` with one chord.
    case key(KeyChord)
    /// `scroll` at the center of the front window (found when it runs).
    case scroll(QuickScroll)

    var isKey: Bool { if case .key = self { true } else { false } }
    var isOpenApp: Bool { if case .openApp = self { true } else { false } }
}

/// A quick request ready to run (`QuickRequests.prepare`).
public struct QuickPlan: Hashable, Sendable {
    public var commands: [QuickCommand]
    /// For each app the request opens, by the display name its `open-app` carries: what the
    /// check found (`AppLauncher.candidates(named:)`), for that `open-app` to use
    /// (`AppLauncher.reuse`) instead of a second lookup.
    public var apps: [String: [LaunchableApp]]

    public init(commands: [QuickCommand], apps: [String: [LaunchableApp]] = [:]) {
        self.commands = commands
        self.apps = apps
    }
}

/// The grammar of quick requests, version 1, and their words.
public enum QuickRequests {
    /// A chain has at most this many parts ("open Slack and press command k").
    public static let maxParts = 4
    /// An app name has at most this many words.
    static let maxNameWords = 4

    // MARK: - The whole request

    /// The commands of `text` when the whole of it is a quick request: every part matches the
    /// grammar, and every app it names is exactly one installed or running app with that
    /// display name (`launcher`, the lookup `open-app` uses; without one, no app is opened by
    /// name). Nil: the request goes to the model.
    public static func plan(_ text: String, launcher: (any AppLauncher)?) async -> [QuickCommand]? {
        await prepare(text, launcher: launcher)?.commands
    }

    /// `plan`, with what the check found for each app the request opens (`QuickPlan.apps`), so
    /// its `open-app` does not look the app up again (`AppLauncher.reuse`).
    public static func prepare(_ text: String, launcher: (any AppLauncher)?) async -> QuickPlan? {
        guard let steps = parse(text) else { return nil }
        return await resolvePlan(steps, launcher: launcher)
    }

    /// The parts of `text` when the whole of it matches the grammar, before apps are looked up.
    public static func parse(_ text: String) -> [QuickStep]? {
        let s = normalize(text)
        guard !s.isEmpty else { return nil }
        let pieces = parts(s)
        guard pieces.count <= maxParts else { return nil }
        var steps: [QuickStep] = []
        for p in pieces {
            guard !p.isEmpty, let step = step(p) else { return nil }
            steps.append(step)
        }
        return steps.isEmpty ? nil : steps
    }

    /// Each app name resolved to the one app it names; nil when a name names none or several.
    public static func resolve(_ steps: [QuickStep], launcher: (any AppLauncher)?) async -> [QuickCommand]? {
        await resolvePlan(steps, launcher: launcher)?.commands
    }

    static func resolvePlan(_ steps: [QuickStep], launcher: (any AppLauncher)?) async -> QuickPlan? {
        var out = QuickPlan(commands: [], apps: [:])
        for step in steps {
            switch step {
            case .key(let c):
                out.commands.append(.key(c))
            case .scroll(let s):
                out.commands.append(.scroll(s))
            case .openApp(let names):
                guard let launcher, let one = await oneApp(names, launcher) else { return nil }
                out.commands.append(.openApp(one.name))
                out.apps[one.name] = one.found
            }
        }
        return out
    }

    /// The display name of the one app the first name with any match finds, and what that
    /// lookup found. Nil when that name finds more than one app (copies of one bundle id count
    /// once), when the one it finds has another display name, or when no name finds any.
    static func oneApp(_ names: [String], _ launcher: any AppLauncher) async -> (name: String, found: [LaunchableApp])? {
        for name in names {
            let found = await launcher.candidates(named: name)
            guard let best = found.first else { continue }
            let apps = Set(found.map { $0.bundleID?.lowercased() ?? $0.path ?? $0.name.lowercased() })
            guard apps.count == 1, best.name.caseInsensitiveCompare(name) == .orderedSame else { return nil }
            return (best.name, found)
        }
        return nil
    }

    // MARK: - Normalizing

    static let leadingWrappers = ["please", "can you", "could you", "would you", "hey", "okay", "ok", "now", "and", "then", "also"]
    static let trailingWrappers = ["please", "for me", "now", "real quick"]
    private static let edgePunctuation: Set<Character> = [" ", ".", ",", "!", "?", ";", ":"]

    /// Lower case, single spaces, no punctuation at the ends, and none of the polite words at
    /// the start ("please", "can you", "could you", "would you", "hey", "ok", "okay", "now",
    /// "and", "then", "also") or the end ("please", "for me", "now", "real quick").
    public static func normalize(_ text: String) -> String {
        var s = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while true {
            let before = s
            s = trimEdges(s)
            for w in leadingWrappers where s == w || s.hasPrefix(w + " ") || s.hasPrefix(w + ",") {
                s = String(s.dropFirst(w.count))
                break
            }
            s = trimEdges(s)
            for w in trailingWrappers where s == w || s.hasSuffix(" " + w) || s.hasSuffix("," + w) {
                s = String(s.dropLast(w.count))
                break
            }
            s = trimEdges(s)
            if s == before { return s }
        }
    }

    private static func trimEdges(_ s: String) -> String {
        var t = Substring(s)
        while let f = t.first, edgePunctuation.contains(f) { t.removeFirst() }
        while let l = t.last, edgePunctuation.contains(l) { t.removeLast() }
        return String(t)
    }

    /// The parts of a chain, each normalized: split at "and then", "then" and "and".
    static func parts(_ s: String) -> [String] {
        let words = s.split(separator: " ").map(String.init)
        var pieces: [[String]] = [[]]
        var i = 0
        while i < words.count {
            let w = bare(words[i])
            if w == "and" || w == "then" {
                if w == "and", i + 1 < words.count, bare(words[i + 1]) == "then" { i += 1 }
                pieces.append([])
            } else {
                pieces[pieces.count - 1].append(words[i])
            }
            i += 1
        }
        return pieces.map { normalize($0.joined(separator: " ")) }
    }

    private static func bare(_ word: String) -> String { word.trimmingCharacters(in: CharacterSet(charactersIn: ",")) }

    // MARK: - One part

    /// Longer verbs first, so "show me" is not read as "show".
    static let openVerbs = ["switch to", "go to", "bring up", "pull up", "show me", "open", "launch", "start", "run", "show", "focus"]
    static let keyVerbs = ["press", "hit", "tap"]

    static func step(_ p: String) -> QuickStep? {
        if let s = scroll(p) { return .scroll(s) }
        if let rest = remainder(p, after: keyVerbs) { return chord(spoken: rest).map(QuickStep.key) }
        if let rest = remainder(p, after: openVerbs) { return appNames(rest).map { .openApp(names: $0) } }
        return nil
    }

    private static func remainder(_ p: String, after verbs: [String]) -> String? {
        for v in verbs where p.hasPrefix(v + " ") {
            let rest = trimEdges(String(p.dropFirst(v.count + 1)))
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    /// `[the] <name> [app|application]`: the names to look up, the one without "the" first.
    static func appNames(_ rest: String) -> [String]? {
        var name = rest
        let hadThe = name.hasPrefix("the ")
        if hadThe { name = String(name.dropFirst(4)) }
        for suffix in [" application", " app"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        name = trimEdges(name)
        guard !name.isEmpty, name.split(separator: " ").count <= maxNameWords else { return nil }
        return hadThe ? [name, "the " + name] : [name]
    }

    /// `scroll up|down|left|right [a bit|a little|a lot|a page|one page|more]`, `page up`, `page down`.
    static func scroll(_ p: String) -> QuickScroll? {
        if p == "page down" { return QuickScroll(.down, .page) }
        if p == "page up" { return QuickScroll(.up, .page) }
        guard p.hasPrefix("scroll ") else { return nil }
        let words = p.dropFirst("scroll ".count).split(separator: " ").map(String.init)
        guard let first = words.first, let direction = QuickScroll.Direction(rawValue: first) else { return nil }
        let amount: QuickScroll.Amount
        switch words.dropFirst().joined(separator: " ") {
        case "", "more": amount = .normal
        case "a bit", "a little", "a little bit": amount = .little
        case "a lot": amount = .lot
        case "a page", "one page": amount = .page
        default: return nil
        }
        return QuickScroll(direction, amount)
    }

    // MARK: - Keys

    static let modifierWords: [String: String] = [
        "command": "cmd", "cmd": "cmd", "control": "ctrl", "ctrl": "ctrl", "option": "opt", "opt": "opt", "alt": "opt",
        "shift": "shift", "function": "fn", "fn": "fn",
    ]
    static let keyWords: [String: String] = [
        "enter": "return", "return": "return", "escape": "escape", "esc": "escape", "tab": "tab", "space": "space",
        "spacebar": "space", "delete": "delete", "backspace": "delete", "home": "home", "end": "end",
        "up": "up", "down": "down", "left": "left", "right": "right", "pageup": "pageup", "pagedown": "pagedown",
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "comma": "comma", "period": ".", "dot": ".", "slash": "/", "plus": "plus", "minus": "minus", "equals": "=", "equal": "=",
    ]
    static let twoWordKeys: [String: String] = [
        "page up": "pageup", "page down": "pagedown", "up arrow": "up", "arrow up": "up", "down arrow": "down", "arrow down": "down",
        "left arrow": "left", "arrow left": "left", "right arrow": "right", "arrow right": "right", "forward delete": "forwarddelete",
        "caps lock": "capslock", "space bar": "space",
    ]

    /// The chord the words name, read by the action language's own key parser
    /// (`KeyNames.chord`) once the spoken forms are mapped: any modifiers ("command", "control",
    /// "option", "shift", "function"), then exactly one key ("k", "enter", "escape", "up arrow",
    /// "f5", ...). "the" before it and "key" after it are dropped. Nil when anything is left over.
    static func chord(spoken rest: String) -> KeyChord? {
        var r = rest
        if r.hasPrefix("the ") { r = String(r.dropFirst(4)) }
        if r.hasSuffix(" key") { r = String(r.dropLast(4)) }
        var tokens: [String] = []
        for word in r.split(separator: " ").map(String.init) {
            // A written chord (cmd+k, command-l): its parts. A lone + or - is that key.
            if word.count > 1, word.contains(where: { $0 == "+" || $0 == "-" }), !word.hasSuffix("+"), !word.hasSuffix("-") {
                tokens += word.split(whereSeparator: { $0 == "+" || $0 == "-" }).map(String.init)
            } else {
                tokens.append(word)
            }
        }
        guard !tokens.isEmpty else { return nil }
        var key: String
        var mods: ArraySlice<String>
        if tokens.count >= 2, let two = twoWordName(tokens[tokens.count - 2], tokens[tokens.count - 1]) {
            key = two
            mods = tokens.dropLast(2)
        } else {
            guard let one = keyName(tokens[tokens.count - 1]) else { return nil }
            key = one
            mods = tokens.dropLast()
        }
        var names: [String] = []
        for m in mods {
            guard let name = modifierWords[m] else { return nil }
            names.append(name)
        }
        if key == "+" { key = "plus" }
        return KeyNames.chord((names + [key]).joined(separator: "+"))
    }

    private static func twoWordName(_ a: String, _ b: String) -> String? {
        if let k = twoWordKeys["\(a) \(b)"] { return k }
        if a == "f", let n = Int(b), (1...20).contains(n) { return "f\(n)" }
        return nil
    }

    /// One spoken or written key: a name above, a modifier pressed alone, a function key, or a
    /// single letter, digit or punctuation mark.
    private static func keyName(_ w: String) -> String? {
        if let k = keyWords[w] ?? modifierWords[w] { return k }
        if w.count >= 2, w.count <= 3, w.first == "f", let n = Int(w.dropFirst()), (1...20).contains(n) { return w }
        if w.count == 1, let c = w.first, c.isASCII, c.isLetter || c.isNumber || c.isPunctuation || c.isSymbol { return w }
        return nil
    }

    // MARK: - Words

    /// What a quick request's part did, for its summary: "Opened Slack.", "Pressed
    /// Command-K.", "Scrolled down a page." (`open-app` says "X was already in front." itself
    /// when it was).
    public static func summary(_ command: QuickCommand) -> String {
        switch command {
        case .openApp(let name): AgentLoop.opened(name)
        case .key(let chord): "Pressed \(spokenName(chord))."
        case .scroll(let s): "Scrolled \(s.direction.rawValue)\(amountWords(s.amount))."
        }
    }

    private static func amountWords(_ a: QuickScroll.Amount) -> String {
        switch a {
        case .normal: ""
        case .little: " a little"
        case .lot: " a lot"
        case .page: " a page"
        }
    }

    /// A chord as people write it: "Command-Shift-T", "Return", "Up Arrow".
    public static func spokenName(_ chord: KeyChord) -> String {
        let mods: [(KeyModifiers, String)] = [(.cmd, "Command"), (.ctrl, "Control"), (.opt, "Option"), (.shift, "Shift"), (.fn, "Fn")]
        let names = mods.filter { chord.modifiers.contains($0.0) }.map(\.1)
        return (names + [spokenName(chord.key)]).joined(separator: "-")
    }

    static func spokenName(_ key: Key) -> String {
        switch key {
        case .named(let n):
            switch n {
            case .return: return "Return"
            case .tab: return "Tab"
            case .space: return "Space"
            case .delete: return "Delete"
            case .forwardDelete: return "Forward Delete"
            case .escape: return "Escape"
            case .left: return "Left Arrow"
            case .right: return "Right Arrow"
            case .up: return "Up Arrow"
            case .down: return "Down Arrow"
            case .home: return "Home"
            case .end: return "End"
            case .pageUp: return "Page Up"
            case .pageDown: return "Page Down"
            case .capsLock: return "Caps Lock"
            case .cmd: return "Command"
            case .ctrl: return "Control"
            case .opt: return "Option"
            case .shift: return "Shift"
            case .fn: return "Fn"
            default: return n.rawValue.uppercased() // F1 ... F20
            }
        case .character(let c):
            switch c {
            case "+": return "Plus"
            case "-": return "Minus"
            case ",": return "Comma"
            case ".": return "Period"
            case "/": return "Slash"
            case "=": return "Equals"
            case " ": return "Space"
            default: return String(c).uppercased()
            }
        }
    }

    // MARK: - Notes for the model

    /// The receipt of a quick scroll that found no front window to scroll in.
    static let noWindowToScroll = "\(Receipt.notRunPrefix)Second Hand found no front window to scroll in"

    /// The next actor turn's note when the loop ran a request itself and the model takes it
    /// from there: what it tried (the commands, as numbered in the receipts).
    static func handOverNote(_ lines: [String]) -> String {
        let tried = lines.enumerated().map { "#\($0.offset + 1) \($0.element)" }.joined(separator: ", ")
        return "Second Hand ran this request itself first, without asking you: \(tried). The receipts say how far it got. "
            + "Look at the new picture and finish the request."
    }

    /// The first actor turn after requests the loop ran itself: they are finished, and the
    /// actor never saw them. Each item: the request (one line) and its summary.
    static func finishedNote(_ items: [String]) -> String {
        "Before this request, Second Hand ran \(items.count == 1 ? "this request" : "these requests") itself, without asking you, "
            + "and \(items.count == 1 ? "it is" : "they are") finished: \(items.joined(separator: "; "))."
    }
}
