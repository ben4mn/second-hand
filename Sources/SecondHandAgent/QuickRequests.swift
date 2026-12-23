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

/// The element a quick click names: its label as said, and the roles a role word allows.
public struct QuickLabel: Hashable, Sendable {
    /// Lower case, as said ("send", "save as...").
    public var text: String
    /// The roles the role word after the label allows ("button": buttons); empty: any role.
    public var roles: Set<ElementRole>
    /// The label with the words the request ended with that normalizing drops ("buy now" for
    /// "click buy now"): looked up first, `text` only when it finds no single element. Nil when
    /// nothing was dropped.
    public var spoken: String?

    public init(_ text: String, roles: Set<ElementRole> = [], spoken: String? = nil) {
        self.text = text
        self.roles = roles
        self.spoken = spoken
    }
}

/// One part of a quick request, as the grammar reads it, before any app is looked up.
public enum QuickStep: Hashable, Sendable {
    /// Open an app: the names to look up, in order (the first one without "the").
    case openApp(names: [String])
    /// Press one chord.
    case key(KeyChord)
    case scroll(QuickScroll)
    /// Click the one listed element with this label (looked up when it runs).
    case click(QuickLabel)
    /// Type this text where the keyboard focus is, as the user said it.
    case type(String)
}

/// One part of a quick request, ready to run.
public enum QuickCommand: Hashable, Sendable {
    /// `open-app` with the display name of the one app the request names.
    case openApp(String)
    /// `key` with one chord.
    case key(KeyChord)
    /// `scroll` at the center of the front window (found when it runs).
    case scroll(QuickScroll)
    /// `click "Label"` on the one listed element with the label (found when it runs).
    case click(QuickLabel)
    /// `type "text"`, only where the focus takes typing.
    case type(String)

    var isKey: Bool { if case .key = self { true } else { false } }
    var isOpenApp: Bool { if case .openApp = self { true } else { false } }
    var isClick: Bool { if case .click = self { true } else { false } }
    /// A key or typing: the focus is read before the step runs.
    var isKeyboard: Bool {
        switch self {
        case .key, .type: true
        default: false
        }
    }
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

/// The grammar of quick requests, version 2, and their words.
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

    /// The parts of `text` when the whole of it matches the grammar, before apps are looked up
    /// and before a click's label is looked up. Reads only the words: no I/O.
    public static func parse(_ text: String) -> [QuickStep]? {
        parts(text)?.map(\.step)
    }

    /// `parse`, with the verb each part starts with ("open", "switch to", "press", "click",
    /// "type", "scroll"), nil for a part that names a shortcut or a key alone ("copy that",
    /// "delete", "page down"). For the end of a spoken request: only parts with a verb look
    /// finished (`QuickSpeechShape`).
    public static func parts(_ text: String) -> [(step: QuickStep, verb: String?)]? {
        let raw = words(text)
        let w = normalized(raw)
        guard let first = w.first else { return nil }
        let pieces = clauses(w, raw: raw)
        guard pieces.count <= maxParts else { return nil }
        // "Can you type hello?": the question mark is the request's, not the text's.
        let lead = " " + raw[..<first.index].map { bare($0.lower) }.joined(separator: " ") + " "
        let asks = questionWrappers.contains { lead.contains(" \($0) ") }
        var out: [(step: QuickStep, verb: String?)] = []
        for p in pieces {
            let n = normalized(p.words)
            guard !n.isEmpty, let step = step(n, raw: raw, end: p.end, asks: asks) else { return nil }
            out.append((step, leadingVerb(n)))
        }
        return out.isEmpty ? nil : out
    }

    /// Every verb a part may start with, longest first.
    static var allVerbs: [String] { (openVerbs + keyVerbs + clickVerbs + Array(typeVerbs) + ["scroll"]).sorted { $0.count > $1.count } }

    /// The verb the normalized words start with, nil for none.
    static func leadingVerb(_ n: [Word]) -> String? {
        let p = n.map(\.lower).joined(separator: " ")
        return allVerbs.first { p == $0 || p.hasPrefix($0 + " ") }
    }

    /// True when `text`, once normalized, is a whole quick request of any kind by its words
    /// alone (`parse`), without looking at the screen or the installed apps, and it does not end
    /// where more words would likely follow: an app name or a label that ends in "and", "then", a
    /// preposition or "the", or a chord that ends in a modifier ("press command"). For ending a
    /// spoken request after a shorter pause. Cheap (no I/O) and safe to call from any thread.
    public static func looksComplete(_ text: String) -> Bool {
        guard let steps = parse(text), let last = steps.last,
              let word = normalized(words(text)).last.map({ bare($0.lower) }) else { return false }
        switch last {
        case .openApp, .click: return !(joiners.contains(word) || prepositions.contains(word) || determiners.contains(word))
        case .key: return modifierWords[word] == nil
        case .scroll, .type: return true
        }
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
            case .click(let label):
                out.commands.append(.click(label))
            case .type(let text):
                out.commands.append(.type(text))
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
        normalized(words(text)).map(\.lower).joined(separator: " ")
    }

    /// One word of a request: lower case for the grammar, and as the user said it, for the text
    /// a quick `type` types.
    struct Word: Hashable, Sendable {
        /// Lower case. Normalizing trims punctuation off the outer words (`normalized`).
        var lower: String
        /// As said: never trimmed.
        var original: String
        /// Its place among the request's words (`words`).
        var index: Int
    }

    /// The request's words, split at white space.
    static func words(_ text: String) -> [Word] {
        text.split(whereSeparator: \.isWhitespace).enumerated().map { Word(lower: $1.lowercased(), original: String($1), index: $0) }
    }

    /// `normalize` on words: the same rules, so the words that are left still know where they
    /// were said.
    static func normalized(_ input: [Word]) -> [Word] {
        var w = input
        while true {
            let before = w
            trimEdges(&w)
            for wrapper in leadingWrappers {
                if stripLeading(wrapper, &w) { break }
            }
            trimEdges(&w)
            for wrapper in trailingWrappers {
                if stripTrailing(wrapper, &w) { break }
            }
            trimEdges(&w)
            if w == before { return w }
        }
    }

    private static func trimEdges(_ s: String) -> String {
        var t = Substring(s)
        while let f = t.first, edgePunctuation.contains(f) { t.removeFirst() }
        while let l = t.last, edgePunctuation.contains(l) { t.removeLast() }
        return String(t)
    }

    /// No punctuation at either end (a word that is only punctuation goes).
    private static func trimEdges(_ w: inout [Word]) {
        while let f = w.first {
            let t = f.lower.drop { edgePunctuation.contains($0) }
            if !t.isEmpty {
                w[0].lower = String(t)
                break
            }
            w.removeFirst()
        }
        while let l = w.last {
            var t = Substring(l.lower)
            while let c = t.last, edgePunctuation.contains(c) { t.removeLast() }
            if !t.isEmpty {
                w[w.count - 1].lower = String(t)
                break
            }
            w.removeLast()
        }
    }

    /// The polite words `wrapper` at the start: as whole words, or the last one followed by a
    /// comma in the same word ("please,open").
    private static func stripLeading(_ wrapper: String, _ w: inout [Word]) -> Bool {
        let parts = wrapper.split(separator: " ").map(String.init)
        let k = parts.count
        guard w.count >= k else { return false }
        for i in 0..<(k - 1) where w[i].lower != parts[i] { return false }
        let last = w[k - 1].lower
        if last == parts[k - 1] {
            w.removeFirst(k)
            return true
        }
        guard last.hasPrefix(parts[k - 1] + ",") else { return false }
        w.removeFirst(k - 1)
        w[0].lower = String(last.dropFirst(parts[k - 1].count))
        return true
    }

    /// The polite words `wrapper` at the end: as whole words, or the first one after a comma in
    /// the same word ("slack,please").
    private static func stripTrailing(_ wrapper: String, _ w: inout [Word]) -> Bool {
        let parts = wrapper.split(separator: " ").map(String.init)
        let k = parts.count, n = w.count
        guard n >= k else { return false }
        for i in 1..<k where w[n - k + i].lower != parts[i] { return false }
        let first = w[n - k].lower
        if first == parts[0] {
            w.removeLast(k)
            return true
        }
        guard first.hasSuffix("," + parts[0]) else { return false }
        w.removeLast(k - 1)
        w[n - k].lower = String(first.dropLast(parts[0].count))
        return true
    }

    /// One part of a chain: its words, and where its own words end among the request's (the
    /// joiner after it, or the end of the request), for the text of a `type`.
    struct Clause {
        var words: [Word]
        var end: Int
    }

    /// The parts of a chain: split at "and then", "then" and "and". Once a part types, the rest
    /// of the request is its text, except for trailing parts that are whole quick parts on their
    /// own (`peel`): "type salt and pepper" is one part, "type hello and press return" two.
    static func clauses(_ w: [Word], raw: [Word]) -> [Clause] {
        var out: [Clause] = []
        var start = 0
        while true {
            let rest = Array(w[start...])
            if normalized(rest).first.map({ typeVerbs.contains($0.lower) }) == true { return out + peel(rest, raw: raw, end: raw.count) }
            guard let j = rest.firstIndex(where: isJoiner) else { return out + [Clause(words: rest, end: raw.count)] }
            out.append(Clause(words: Array(rest[..<j]), end: rest[j].index))
            var next = j + 1
            if bare(rest[j].lower) == "and", next < rest.count, bare(rest[next].lower) == "then" { next += 1 }
            start += next
            if start == w.count { return out + [Clause(words: [], end: raw.count)] } // ends in a joiner
        }
    }

    /// The words from a `type` to `end`: the last joiner splits off the words after it when they
    /// are a whole quick part on their own (and again for the words before it); otherwise all of
    /// it is the `type` part. A joiner inside quotes never splits.
    private static func peel(_ w: [Word], raw: [Word], end: Int) -> [Clause] {
        let whole = [Clause(words: w, end: end)]
        guard let verb = normalized(w).first, let j = w.lastIndex(where: isJoiner) else { return whole }
        var phrase = j
        if bare(w[j].lower) == "then", j > 0, bare(w[j - 1].lower) == "and" { phrase = j - 1 }
        // At least one word of text before it, and not inside quotes.
        guard w[phrase].index > verb.index + 1, !opensAQuote(w[..<phrase]) else { return whole }
        let after = Array(w[(j + 1)...])
        let tail = normalized(after)
        // Only a part that starts with a verb splits off: "type cut and paste" types all of it,
        // never "cut" and then Command-V.
        guard !tail.isEmpty, leadingVerb(tail) != nil, step(tail, raw: raw, end: end, asks: false) != nil else { return whole }
        return peel(Array(w[..<phrase]), raw: raw, end: w[phrase].index) + [Clause(words: after, end: end)]
    }

    /// The words leave a double quote open.
    private static func opensAQuote(_ w: ArraySlice<Word>) -> Bool {
        let marks = w.reduce(0) { $0 + $1.original.filter { $0 == "\"" || $0 == "\u{201C}" || $0 == "\u{201D}" }.count }
        return marks % 2 == 1
    }

    private static func isJoiner(_ w: Word) -> Bool { joiners.contains(bare(w.lower)) }

    private static func bare(_ word: String) -> String { word.trimmingCharacters(in: CharacterSet(charactersIn: ",")) }

    // MARK: - One part

    /// Longer verbs first, so "show me" is not read as "show".
    static let openVerbs = ["switch to", "go to", "bring up", "pull up", "show me", "open", "launch", "start", "run", "show", "focus"]
    /// A chord after these is a key; anything else after them is a label to click.
    static let keyVerbs = ["press", "hit", "tap"]
    static let clickVerbs = ["click", "select", "choose"]
    /// Only "type" types: "write Clay a message" asks for writing, not for those words.
    static let typeVerbs: Set<String> = ["type"]

    /// One normalized part (`normalize`), read on its own words: for a `type`, the text is
    /// these words as said.
    static func step(_ p: String) -> QuickStep? {
        let raw = words(p)
        let n = normalized(raw)
        guard !n.isEmpty else { return nil }
        return step(n, raw: raw, end: raw.count, asks: false)
    }

    /// One normalized part `c` of the request `raw`, whose own words end at `end` (for a
    /// `type`'s text). `asks`: the request is a question ("can you ...?").
    static func step(_ c: [Word], raw: [Word], end: Int, asks: Bool) -> QuickStep? {
        let p = c.map(\.lower).joined(separator: " ")
        if let s = scroll(p) { return .scroll(s) }
        if let k = shortcut(p) { return .key(k) }
        if let rest = remainder(p, after: keyVerbs) {
            if let k = chord(spoken: rest) { return .key(k) }
            return clickLabel(rest).map { .click(withSpokenEnd($0, rest, c, raw: raw, end: end)) }
        }
        if let rest = remainder(p, after: clickVerbs) { return clickLabel(rest).map { .click(withSpokenEnd($0, rest, c, raw: raw, end: end)) } }
        if let verb = c.first, typeVerbs.contains(verb.lower) {
            return typedText(raw, from: verb.index + 1, to: end, asks: asks).map(QuickStep.type)
        }
        if let rest = remainder(p, after: openVerbs) { return appNames(rest).map { .openApp(names: $0) } }
        return nil
    }

    // MARK: - Named shortcuts

    /// Whole parts that are one shortcut, with an optional "that", "this" or "it" after them.
    static let namedShortcuts: [String: String] = [
        "copy": "cmd+c", "paste": "cmd+v", "cut": "cmd+x", "undo": "cmd+z", "redo": "cmd+shift+z", "select all": "cmd+a",
        "save": "cmd+s", "new tab": "cmd+t", "close tab": "cmd+w", "close window": "cmd+w", "close this window": "cmd+w",
        "close the window": "cmd+w", "new window": "cmd+n", "zoom in": "cmd+plus", "zoom out": "cmd+minus", "minimize": "cmd+m",
        "minimise": "cmd+m", "full screen": "ctrl+cmd+f",
    ]
    /// Keys a part may name alone, as after "press" (no "that" after them).
    static let bareKeys: Set<String> = ["enter", "return", "escape", "tab", "space", "delete", "backspace"]
    static let pronouns = ["that", "this", "it"]

    /// The chord of a named shortcut or a bare key name; nil for anything else.
    static func shortcut(_ p: String) -> KeyChord? {
        if bareKeys.contains(p) { return chord(spoken: p) }
        var s = p
        for w in pronouns where s.hasSuffix(" " + w) {
            s = String(s.dropLast(w.count + 1))
            break
        }
        return namedShortcuts[s].flatMap(KeyNames.chord)
    }

    // MARK: - Clicks

    /// Role words after a label: only listed elements of these roles count.
    static let roleWords: [String: Set<ElementRole>] = [
        "button": [.button], "icon": [.button], "tab": [.tab], "link": [.link], "menu": [.menu, .popup], "checkbox": [.checkbox],
        "item": [.item, .row], "field": [.field, .search],
    ]
    static let twoWordRoles: [String: Set<ElementRole>] = [
        "menu item": [.item], "check box": [.checkbox], "search field": [.search], "text field": [.field, .search],
    ]

    /// `label` with the words normalizing dropped at the end of its part ("now", "please", "for
    /// me" in "click buy now"), as `QuickLabel.spoken`, when there were any and they still make
    /// a label.
    static func withSpokenEnd(_ label: QuickLabel, _ rest: String, _ c: [Word], raw: [Word], end: Int) -> QuickLabel {
        guard let last = c.last, last.index + 1 < end else { return label }
        let dropped = raw[(last.index + 1)..<end].map { trimEdges($0.lower) }.filter { !$0.isEmpty }
        guard !dropped.isEmpty, let full = clickLabel(([rest] + dropped).joined(separator: " ")), full.text != label.text else { return label }
        var out = label
        out.spoken = full.text
        return out
    }

    /// `[on] [the] <label> [role word]`: the label as said and the roles the role word allows. A
    /// role word alone is the label ("click the menu"). Nil when no label is left, the label
    /// ends in "the", "a" or a joiner, or it is longer than any listed label.
    static func clickLabel(_ rest: String) -> QuickLabel? {
        var w = rest.split(separator: " ").map(String.init)
        if w.first == "on" { w.removeFirst() }
        if w.first == "the" { w.removeFirst() }
        var roles: Set<ElementRole> = []
        if w.count >= 3, let r = twoWordRoles[w.suffix(2).joined(separator: " ")] {
            roles = r
            w.removeLast(2)
        } else if w.count >= 2, let last = w.last, let r = roleWords[last] {
            roles = r
            w.removeLast()
        }
        guard let last = w.last, !determiners.contains(last), !joiners.contains(last) else { return nil }
        let label = w.joined(separator: " ")
        guard label.count <= ScreenElement.maxLabelLength else { return nil }
        return QuickLabel(label, roles: roles)
    }

    /// The listed elements `label` names: the same label once both are compared as
    /// `labelKey` makes them, and of a role the role word allows. Nothing looser: no partial
    /// or fuzzy match.
    public static func matches(_ label: QuickLabel, in elements: [ScreenElement]) -> [ScreenElement] {
        matches(label.text, roles: label.roles, in: elements)
    }

    static func matches(_ text: String, roles: Set<ElementRole>, in elements: [ScreenElement]) -> [ScreenElement] {
        let key = labelKey(text)
        guard !key.isEmpty else { return [] }
        return elements.filter { (roles.isEmpty || roles.contains($0.role)) && labelKey($0.label) == key }
    }

    /// The one element a quick click may click in `list`, or nil (the request goes to the model):
    /// the label with its last words first (`QuickLabel.spoken`), then without them, each
    /// matching exactly one listed element (`matches`), which must be enabled. Never on a
    /// truncated list (`ElementSnapshot.truncated`): the walk stopped early or the cap cut
    /// elements, and an element with the same label may be among those not listed.
    public static func pick(_ label: QuickLabel, in list: ElementSnapshot) -> ScreenElement? {
        guard !list.truncated else { return nil }
        for text in [label.spoken, label.text].compactMap({ $0 }) {
            let found = matches(text, roles: label.roles, in: list.elements)
            if found.count == 1 { return found[0].enabled ? found[0] : nil }
            if found.count > 1 { return nil }
        }
        return nil
    }

    /// A label as a quick click compares it: as the element list compares labels
    /// (`ElementLabel.key`: case, spaces, `…` as `...`), without a shortcut hint in brackets at
    /// the end ("Bold (⌘B)", "Undo [Ctrl+Z]") or a trailing ellipsis ("Save…"), and a one-word
    /// number word as its digit ("seven" is "7").
    static func labelKey(_ label: String) -> String {
        var k = ElementLabel.key(label)
        k = withoutHint(k)
        while k.hasSuffix("...") { k = String(k.dropLast(3)).trimmingCharacters(in: .whitespaces) }
        if !k.contains(" "), let digit = numberWords[k] { return digit }
        return k
    }

    static let numberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15", "sixteen": "16",
        "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20",
    ]

    /// `k` without a shortcut hint in round or square brackets at its end: symbols of the
    /// modifier keys (⌘ ⌥ ⇧ ⌃ and the like), or names of keys with at least one modifier
    /// ("ctrl+z") or a named key alone ("enter"). "Inbox (3)" keeps its count.
    static func withoutHint(_ k: String) -> String {
        guard let close = k.last, close == ")" || close == "]", let open = k.lastIndex(of: close == ")" ? "(" : "[") else { return k }
        let inner = k[k.index(after: open)..<k.index(before: k.endIndex)]
        guard isShortcutHint(inner) else { return k }
        return String(k[..<open]).trimmingCharacters(in: .whitespaces)
    }

    private static let hintSymbols: Set<Character> = ["⌘", "⌥", "⇧", "⌃", "↩", "⏎", "⌫", "⌦", "⎋", "⇥", "↵"]
    private static let hintModifiers: Set<String> = ["cmd", "command", "ctrl", "control", "alt", "option", "opt", "shift", "fn", "meta", "win", "super"]
    private static let hintKeys: Set<String> = ["enter", "return", "esc", "escape", "tab", "space", "delete", "del", "backspace", "home", "end",
                                                "up", "down", "left", "right", "pgup", "pgdn", "ins", "insert"]

    private static func isShortcutHint(_ inner: Substring) -> Bool {
        if inner.contains(where: hintSymbols.contains) { return true }
        let tokens = inner.split(whereSeparator: { $0 == "+" || $0 == "-" || $0 == " " }).map(String.init)
        guard !tokens.isEmpty else { return false }
        var modifier = false
        for t in tokens {
            if hintModifiers.contains(t) {
                modifier = true
            } else if !(hintKeys.contains(t) || t.count == 1 || isFunctionKey(t)) {
                return false
            }
        }
        return modifier || tokens.allSatisfy { hintKeys.contains($0) || isFunctionKey($0) }
    }

    private static func isFunctionKey(_ t: String) -> Bool {
        t.count >= 2 && t.count <= 3 && t.first == "f" && Int(t.dropFirst()).map { (1...20).contains($0) } == true
    }

    // MARK: - Typing

    static let joiners: Set<String> = ["and", "then"]
    static let prepositions: Set<String> = ["in", "into", "to", "on", "at", "for", "with", "from", "of", "by", "onto", "about"]
    static let determiners: Set<String> = ["the", "a", "an", "my", "your", "this", "that"]
    /// A place at the end of a `type`'s text ("in the message box"): one of these, then one of
    /// `placeDeterminers`, then one to four more words.
    static let placePrepositions: Set<String> = ["in", "into", "to", "on", "at"]
    static let placeDeterminers: Set<String> = ["the", "my", "this", "that", "a"]
    /// Text that starts with one of these reads as an instruction ("type the date", "type a
    /// reply", "type it again"), not as the words to type: the model takes it.
    static let instructionOpeners: Set<String> = [
        "the", "a", "an", "my", "your", "his", "her", "our", "their", "its", "this", "that", "these", "those", "some", "any", "it",
        "them", "him", "me", "us", "something", "anything", "everything", "what", "whatever", "and", "then", "in", "into", "out", "up",
        "down", "back", "to", "on",
    ]
    static let questionWrappers = ["can you", "could you", "would you"]

    /// The text of a `type`: the words `raw[from..<to]` as said, with any comma at the end
    /// dropped, the question mark of a request that asks ("can you type hello?") dropped, one
    /// pair of surrounding quotes stripped, and one full stop at the end dropped unless another
    /// sentence ends inside it. Nil when there is none, or (unless it is in quotes) when it ends
    /// in a joiner, a preposition or "the", ends with a place, or starts like an instruction.
    static func typedText(_ raw: [Word], from: Int, to: Int, asks: Bool) -> String? {
        guard from < to, to <= raw.count else { return nil }
        let said = raw[from..<to]
        var text = said.map(\.original).joined(separator: " ")
        while text.hasSuffix(",") { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
        if asks, text.hasSuffix("?") { text = String(text.dropLast()) }
        var stopDropped = false
        if text.count >= 2, text.hasSuffix("."), let before = text.dropLast().last, closingQuotes.contains(before) {
            text = String(text.dropLast()) // the full stop after a closing quote
            stopDropped = true
        }
        let quoted = unquoted(text)
        if let quoted { text = quoted }
        if !stopDropped, text.hasSuffix("."), !text.hasSuffix(".."), !endsASentenceInside(String(text.dropLast())),
           !endsWithAnAbbreviation(String(text.dropLast())) {
            text = String(text.dropLast())
        }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.contains(where: { $0.isNewline }) else { return nil }
        if quoted == nil {
            let lows = said.map { $0.lower.trimmingCharacters(in: wordEdges) }.filter { !$0.isEmpty }
            guard let first = lows.first, let last = lows.last else { return nil }
            if instructionOpeners.contains(first) { return nil }
            if joiners.contains(last) || prepositions.contains(last) || determiners.contains(last) { return nil }
            if endsWithAPlace(lows) || hasAPlace(lows) || hasAnInstructionAfterAJoiner(lows) { return nil }
        }
        return text
    }

    private static let closingQuotes: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}"]
    private static let quotePairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("\u{201C}", "\u{201D}"), ("\u{2018}", "\u{2019}")]
    private static let wordEdges = CharacterSet.punctuationCharacters.union(.symbols)

    /// The text inside one pair of quotes around all of `s`, if it has them and no other quote
    /// of that kind.
    private static func unquoted(_ s: String) -> String? {
        guard s.count >= 3, let f = s.first, let l = s.last else { return nil }
        for (open, close) in quotePairs where f == open && l == close {
            let inner = s.dropFirst().dropLast()
            guard !inner.contains(open), !inner.contains(close) else { return nil }
            let t = inner.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        return nil
    }

    /// The last word is an abbreviation with full stops inside it ("e.g", "p.m", "U.S"): letters
    /// in pieces of one or two between them. Its final full stop is part of it. "example.com"
    /// and "3.5" are not: a full stop after them ends the sentence.
    static func endsWithAnAbbreviation(_ s: String) -> Bool {
        guard let last = s.split(whereSeparator: \.isWhitespace).last, last.contains(".") else { return false }
        let pieces = last.split(separator: ".", omittingEmptySubsequences: false)
        return pieces.count >= 2 && pieces.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isLetter) }
    }

    /// A full stop, question mark or exclamation mark followed by a space.
    private static func endsASentenceInside(_ s: String) -> Bool {
        let chars = Array(s)
        for i in chars.indices.dropLast() where (chars[i] == "." || chars[i] == "?" || chars[i] == "!") && chars[i + 1].isWhitespace {
            return true
        }
        return false
    }

    /// "... in the message box": a place preposition, a place determiner, then one to four words.
    /// Words that start a place anywhere in a `type`'s text ("in the message box", "into my
    /// form"): then the text is not plain dictation, and the model takes it.
    static let anywherePlacePrepositions: Set<String> = ["in", "into", "to", "on", "at", "inside"]
    static let anywherePlaceDeterminers: Set<String> = ["the", "my", "this", "that", "a", "an"]
    /// Words that, right after a joiner in a `type`'s text, read as one more instruction ("and
    /// send it", "then delete"): the model takes the request. A whole quick part after the last
    /// joiner was split off before (`peel`), so what is left here is not one.
    static let instructionWords: Set<String> = [
        "send", "post", "submit", "reply", "respond", "forward", "save", "delete", "remove", "close", "open", "press", "hit", "tap",
        "click", "select", "choose", "search", "find", "go", "enter", "return", "tab", "copy", "paste", "cut", "undo", "redo", "type",
        "write", "scroll", "run", "start", "launch", "switch", "share", "publish", "attach", "add",
    ]

    /// A place phrase anywhere in the text: one of `anywherePlacePrepositions`, then one of
    /// `anywherePlaceDeterminers`.
    static func hasAPlace(_ lows: [String]) -> Bool {
        zip(lows, lows.dropFirst()).contains { anywherePlacePrepositions.contains($0) && anywherePlaceDeterminers.contains($1) }
    }

    /// After a joiner ("and", "then", "and then") the next word is an instruction word.
    static func hasAnInstructionAfterAJoiner(_ lows: [String]) -> Bool {
        var i = 0
        while i < lows.count {
            if joiners.contains(lows[i]) {
                var next = i + 1
                if lows[i] == "and", next < lows.count, lows[next] == "then" { next += 1 }
                if next < lows.count, instructionWords.contains(lows[next]) { return true }
            }
            i += 1
        }
        return false
    }

    private static func endsWithAPlace(_ lows: [String]) -> Bool {
        guard lows.count >= 3 else { return false }
        for i in 0..<(lows.count - 2) where placePrepositions.contains(lows[i]) && placeDeterminers.contains(lows[i + 1]) {
            if (1...4).contains(lows.count - (i + 2)) { return true }
        }
        return false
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
        case .click(let label): clicked(label.text)
        case .type(let text): "Typed \(text.count) character\(text.count == 1 ? "" : "s")."
        }
    }

    /// A quick click's summary, by the label of the element it clicked: "Clicked Send.", without
    /// a shortcut hint or a trailing ellipsis ("Save As…" is "Clicked Save As.").
    public static func clicked(_ label: String) -> String {
        var name = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let close = name.last, close == ")" || close == "]", let open = name.lastIndex(of: close == ")" ? "(" : "["),
           isShortcutHint(name[name.index(after: open)..<name.index(before: name.endIndex)]) {
            name = String(name[..<open]).trimmingCharacters(in: .whitespaces)
        }
        while name.hasSuffix("…") || name.hasSuffix("...") {
            name = String(name.dropLast(name.hasSuffix("…") ? 1 : 3)).trimmingCharacters(in: .whitespaces)
        }
        return "Clicked \(name)."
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

    /// The receipt of a quick click whose label named no listed element, or several, or that
    /// had no element list to look in. Its ids would mean nothing in the model's own list.
    static func noOneElement(_ label: String) -> String {
        "\(Receipt.notRunPrefix)Second Hand found no one element labelled \(ElementListText.quoted(label))"
    }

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
