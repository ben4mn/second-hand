import CoreGraphics
import SecondHandCore

// The element list's walk over an Accessibility tree, kept apart from the Accessibility API
// so its rules (what is kept, labels, visibility, reading order, budget, cap) run in tests on
// a fake tree. `AXElementSource` runs it on the live tree.

/// Facts about one node, read in one batched call. Never its value: that is read on its own
/// (`ElementTree.value`), and never for a password field.
public struct ElementNodeFacts: Hashable, Sendable {
    public var role: String?
    public var subrole: String?
    public var title: String?
    public var description: String?
    public var help: String?
    public var placeholder: String?
    public var enabled: Bool?
    /// In global screen points (top-left origin).
    public var frame: CGRect?

    public init(role: String? = nil, subrole: String? = nil, title: String? = nil, description: String? = nil, help: String? = nil,
                placeholder: String? = nil, enabled: Bool? = nil, frame: CGRect? = nil) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.help = help
        self.placeholder = placeholder
        self.enabled = enabled
        self.frame = frame
    }
}

/// The tree a walk reads: the Accessibility API, or a fake in tests. Every method is at most
/// one call to the app.
protocol ElementTree {
    associatedtype Node
    /// One batched read. Nil: the node cannot be read (gone, or the app did not answer).
    func facts(_ node: Node) -> ElementNodeFacts?
    /// The node's value, when it is text. Never called for a password field.
    func value(_ node: Node) -> String?
    /// The children to walk; for a table or an outline its visible rows.
    func children(_ node: Node, role: String?) -> [Node]
    /// Whether two nodes are the same element. No call to the app.
    func same(_ a: Node, _ b: Node) -> Bool
}

extension ElementTree where Node: Equatable {
    func same(_ a: Node, _ b: Node) -> Bool { a == b }
}

/// The rules of the element list, as pure functions.
enum ElementRules {
    static let secureTextField = "AXSecureTextField"
    /// A search field's subrole (and, in a few apps, its role).
    static let searchField = "AXSearchField"
    /// Smallest clickable size, in points, in each direction.
    static let minSize: CGFloat = 6
    /// Characters of a text field's value used as its label.
    static let valueLabelLength = 30

    static func isSecure(_ f: ElementNodeFacts) -> Bool { f.role == secureTextField || f.subrole == secureTextField }

    /// The role word of an element the list keeps; nil for anything else.
    static func role(_ f: ElementNodeFacts, parentRole: String?) -> ElementRole? {
        switch f.role {
        case "AXButton", "AXDisclosureTriangle": .button
        case "AXLink": .link
        case searchField: .search
        case "AXTextField", "AXComboBox": f.subrole == searchField ? .search : .field
        case "AXTextArea", secureTextField: .field
        case "AXCheckBox": .checkbox
        case "AXRadioButton": parentRole == "AXTabGroup" || f.subrole == "AXTabButton" ? .tab : .radio
        case "AXPopUpButton": .popup
        case "AXMenuButton": .menu
        case "AXMenuItem": .item
        case "AXSlider": .slider
        case "AXRow": .row
        default: nil
        }
    }

    /// Roles whose children are never walked: controls (kept or not) and plain content.
    static let leafRoles: Set<String> = [
        "AXButton", "AXDisclosureTriangle", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", secureTextField,
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXSlider", "AXRow",
        "AXStaticText", "AXImage", "AXIncrementor", "AXValueIndicator", "AXProgressIndicator", "AXBusyIndicator",
        "AXLevelIndicator", "AXRelevanceIndicator", "AXSplitter", "AXColorWell", "AXMenuBar", "AXMenuBarItem",
        "AXRuler", "AXRulerMarker", "AXHandle", "AXGrowArea", "AXMatte",
    ]

    static func descends(_ role: String?) -> Bool { !(role.map(leafRoles.contains) ?? false) }

    /// A web page's content (browsers, Electron apps, web views).
    static let webArea = "AXWebArea"

    /// Containers of many like entries, whatever their size.
    static let listRoles: Set<String> = ["AXList", "AXTable", "AXOutline", "AXGrid", "AXBrowser"]
    /// A container with more children than this is a long list too (a conversation, a feed).
    static let longListChildren = 50
    /// Long lists inside long lists counted at most, for the walk's order.
    static let maxListLevel = 3

    /// A long list: what lies inside it is walked after the rest of the window and kept last
    /// when the list is cut. A root (the window, a menu, a dialog) and a web area are never one
    /// by their child count alone.
    static func isLongList(role: String?, children: Int, depth: Int) -> Bool {
        if let role, listRoles.contains(role) { return true }
        guard depth > 0, role != webArea else { return false }
        return children > longListChildren
    }

    /// A place to type: a field or a search field.
    static func takesTyping(_ role: ElementRole) -> Bool { role == .field || role == .search }

    /// Which elements a cut keeps first, lowest first: the element with keyboard focus, places
    /// to type, controls outside long lists, then rows and everything inside a long list.
    static func rank(_ role: ElementRole, focused: Bool, inLongList: Bool) -> Int {
        if focused { return 0 }
        if takesTyping(role) { return 1 }
        if role == .row || inLongList { return 3 }
        return 2
    }

    /// Containers that cut off what lies outside them: content scrolled out of a scroll area
    /// or a web page's viewport is not visible.
    static let clipRoles: Set<String> = ["AXScrollArea", webArea]

    /// Shown: at least `minSize` points each way inside `clip`, and its center inside `clip`
    /// and on a screen.
    static func isVisible(_ frame: CGRect, clip: CGRect, screens: [CGRect]) -> Bool {
        guard frame.width >= minSize, frame.height >= minSize else { return false }
        let shown = frame.intersection(clip)
        guard !shown.isNull, shown.width >= minSize, shown.height >= minSize else { return false }
        let c = CGPoint(x: frame.midX, y: frame.midY)
        return clip.contains(c) && screens.contains { $0.contains(c) }
    }

    /// False only for a node with a real frame entirely outside `clip`; a node with no frame
    /// or an empty one may still hold visible children.
    static func mayHoldVisible(_ frame: CGRect?, clip: CGRect) -> Bool {
        guard let f = frame, f.width > 0, f.height > 0 else { return true }
        return f.intersects(clip)
    }

    /// One line: whitespace runs (newlines too) become one space, control characters and
    /// object replacement characters go. Nil when nothing is left.
    static func clean(_ s: String?) -> String? {
        guard let s else { return nil }
        let kept = s.unicodeScalars.map { u -> Character in
            if u == "\u{FFFC}" || u.properties.generalCategory == .control { return " " }
            return Character(u)
        }
        let collapsed = String(kept).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    /// At most `limit` characters, the last one an ellipsis when cut.
    static func capped(_ s: String, _ limit: Int = ScreenElement.maxLabelLength) -> String {
        s.count <= limit ? s : String(s.prefix(max(0, limit - 1))) + "…"
    }

    /// The label: the title, else the description, else the placeholder, else a short text
    /// value, else the help text. A text or search field with no title, description or
    /// placeholder: its help text, else `(empty)` or the first 30 characters of its value. A
    /// password field's value is never read: with no name it is `password field`. A row or a
    /// link with no label takes the text inside it. Nil: the element is not listed.
    static func label(role: ElementRole, facts f: ElementNodeFacts, value: () -> String?, innerText: () -> String?) -> String? {
        let name = clean(f.title) ?? clean(f.description) ?? clean(f.placeholder)
        if takesTyping(role) {
            if let n = name ?? clean(f.help) { return capped(n) }
            if isSecure(f) { return "password field" }
            guard let v = clean(value()) else { return "(empty)" }
            return String(v.prefix(valueLabelLength))
        }
        if let name { return capped(name) }
        if let v = clean(value()), v.count <= ScreenElement.maxLabelLength { return v }
        if let h = clean(f.help) { return capped(h) }
        if role == .row || role == .link { return innerText().map { capped($0) } }
        return nil
    }

    /// Reading order: top to bottom, then left to right. The topmost element not yet placed
    /// starts a line; every element whose vertical center lies within that element's height
    /// joins it; a line reads left to right. Returns indices into `frames`.
    static func readingOrder(_ frames: [CGRect]) -> [Int] {
        var rest = frames.indices.sorted { a, b in
            let fa = frames[a], fb = frames[b]
            if fa.minY != fb.minY { return fa.minY < fb.minY }
            if fa.minX != fb.minX { return fa.minX < fb.minX }
            return a < b
        }
        var out: [Int] = []
        out.reserveCapacity(frames.count)
        while let anchor = rest.first {
            let a = frames[anchor]
            let line = rest.filter { frames[$0].midY >= a.minY && frames[$0].midY <= a.maxY }
            out += line.sorted { x, y in
                let fx = frames[x], fy = frames[y]
                if fx.minX != fy.minX { return fx.minX < fy.minX }
                if fx.minY != fy.minY { return fx.minY < fy.minY }
                return x < y
            }
            let placed = Set(line)
            rest.removeAll { placed.contains($0) }
        }
        return out
    }
}

/// A walk from the roots that keeps the elements the list shows, within a time budget and a
/// cap. Breadth first, except that what lies inside a long list (`ElementRules.isLongList`)
/// waits until the rest of the window is read, so the window's own controls (a top bar, a
/// toolbar, a composer) are reached before hundreds of rows. When more elements are found
/// than the cap, the cut keeps them by rank (`ElementRules.rank`), in document order inside
/// a rank.
struct ElementWalker<Tree: ElementTree> {
    struct Root {
        var node: Tree.Node
        /// What is visible of the root: its frame (on screen).
        var clip: CGRect
    }

    struct Found {
        var node: Tree.Node
        var role: ElementRole
        var label: String
        var frame: CGRect
        var enabled: Bool
        /// Index into the roots.
        var root: Int
        /// It lies inside a web area (`AXWebArea`): web content.
        var inWebArea = false
    }

    /// What a walk found, and whether it passed a web area on the way.
    struct Walk {
        /// What the list keeps, breadth first: by depth, then in document order.
        var found: [Found]
        /// More exist than are listed: some were dropped, or the walk stopped before it read
        /// the whole window (the budget, the depth limit, or twice the cap found).
        var truncated: Bool
        /// A web area (`AXWebArea`) was read: the window shows web content.
        var sawWebArea: Bool
        /// Elements the list could show (visible, with a label) that the cut left out: the
        /// element cap, and visible rows over the row cap.
        var dropped = 0
        /// `found` and `dropped`: what the walk saw that the list could show.
        var seen: Int { found.count + dropped }
        /// Of `found`, the elements inside a web area.
        var webElements: Int { found.filter(\.inWebArea).count }
    }

    let tree: Tree
    let screens: [CGRect]
    /// Monotonic nanoseconds; the walk makes no call to the tree at or after `deadline`.
    let now: () -> UInt64
    let deadline: UInt64
    let maxElements: Int
    let maxRows: Int
    var maxDepth = 60
    /// The element with keyboard focus, when known. It ranks first, is exempt from the row
    /// cap, and is listed even when the walk does not reach it in time.
    var focused: Tree.Node?

    /// Elements found at most before the walk stops and cuts: twice the cap.
    var poolLimit: Int { max(0, maxElements) * 2 }

    private struct Entry {
        var node: Tree.Node
        var clip: CGRect
        var parentRole: String?
        var depth: Int
        var root: Int
        var inSheet: Bool
        var inWeb = false
        /// The root's index, then the index of each child on the way: document order.
        var path: [Int]
        /// Long lists around it, at most `ElementRules.maxListLevel`.
        var listLevel = 0
    }

    /// An element found, before the cut.
    private struct Candidate {
        var found: Found
        var inSheet: Bool
        var rank: Int
        var depth: Int
        var path: [Int]
    }

    /// What it found, by root, in walk order, and whether more exist (budget or cap ran out).
    /// A root window with a sheet keeps only the sheet's elements: the window behind it
    /// does not take clicks.
    func walk(_ roots: [Root]) -> (found: [Found], truncated: Bool) {
        let w = run(roots)
        return (w.found, w.truncated)
    }

    /// `walk`, with what was dropped, whether it passed a web area and what it found inside one.
    func run(_ roots: [Root]) -> Walk {
        // One queue per list level; the lowest non-empty one is read first.
        var queues: [[Entry]] = Array(repeating: [], count: ElementRules.maxListLevel + 1)
        var heads = Array(repeating: 0, count: queues.count)
        queues[0] = roots.enumerated().map { Entry(node: $1.node, clip: $1.clip, parentRole: nil, depth: 0, root: $0, inSheet: false, path: [$0]) }
        var found: [Candidate] = []
        var rows = 0
        var rowsOverCap = 0
        /// The walk stopped before it read everything it could reach.
        var cutShort = false
        var sheetRoots = Set<Int>()
        var sawWebArea = false
        var metFocus = false
        let pool = poolLimit
        func inTime() -> Bool { now() < deadline }
        func pending() -> Bool { queues.indices.contains { heads[$0] < queues[$0].count } }
        func next() -> Entry? {
            guard let q = queues.indices.first(where: { heads[$0] < queues[$0].count }) else { return nil }
            let e = queues[q][heads[q]]
            heads[q] += 1
            return e
        }

        let early = focusCandidate(roots)
        walking: while pending() {
            guard inTime() else { cutShort = true; break }
            guard let e = next() else { break }
            guard let f = tree.facts(e.node), ElementRules.mayHoldVisible(f.frame, clip: e.clip) else { continue }
            let isSheet = f.role == "AXSheet"
            if isSheet { sheetRoots.insert(e.root) }
            if let role = ElementRules.role(f, parentRole: e.parentRole) {
                let isFocus = focused.map { tree.same($0, e.node) } ?? false
                if isFocus { metFocus = true }
                guard let frame = f.frame, ElementRules.isVisible(frame, clip: e.clip, screens: screens) else { continue }
                if role == .row, rows >= maxRows, !isFocus { rowsOverCap += 1; continue }
                var ranOut = false
                let label = ElementRules.label(role: role, facts: f, value: {
                    guard inTime() else { ranOut = true; return nil }
                    return ElementRules.isSecure(f) ? nil : tree.value(e.node)
                }, innerText: {
                    innerText(e.node, ranOut: &ranOut)
                })
                if ranOut { cutShort = true; break walking }
                guard let label else { continue }
                if role == .row { rows += 1 }
                let element = Found(node: e.node, role: role, label: label, frame: frame, enabled: f.enabled ?? true, root: e.root, inWebArea: e.inWeb)
                found.append(Candidate(found: element, inSheet: e.inSheet || isSheet,
                                       rank: ElementRules.rank(role, focused: isFocus, inLongList: e.listLevel > 0), depth: e.depth, path: e.path))
                if found.count >= pool {
                    if pending() { cutShort = true }
                    break
                }
                continue
            }
            let isWeb = f.role == ElementRules.webArea
            if isWeb { sawWebArea = true }
            guard ElementRules.descends(f.role) else { continue }
            // A container too deep to open: what is inside it is not read.
            guard e.depth < maxDepth else { cutShort = true; continue }
            guard inTime() else { cutShort = true; break }
            var clip = e.clip
            if let r = f.role, ElementRules.clipRoles.contains(r), let fr = f.frame, fr.width > 0, fr.height > 0 {
                clip = clip.intersection(fr)
                if clip.isNull { continue }
            }
            let kids = tree.children(e.node, role: f.role)
            let long = ElementRules.isLongList(role: f.role, children: kids.count, depth: e.depth)
            let level = min(e.listLevel + (long ? 1 : 0), ElementRules.maxListLevel)
            for (i, c) in kids.enumerated() {
                queues[level].append(Entry(node: c, clip: clip, parentRole: f.role, depth: e.depth + 1, root: e.root, inSheet: e.inSheet || isSheet,
                                           inWeb: e.inWeb || isWeb, path: e.path + [i], listLevel: level))
            }
        }
        // The focused element the walk did not get to (it stopped early): as read before it.
        if let early, !metFocus, cutShort { found.append(early) }
        let shown = found.filter { !sheetRoots.contains($0.found.root) || $0.inSheet }
        let kept = Self.cut(shown, to: maxElements)
        let dropped = shown.count - kept.count + rowsOverCap
        return Walk(found: kept.map(\.found), truncated: cutShort || dropped > 0, sawWebArea: sawWebArea, dropped: dropped)
    }

    /// At most `cap` of `found`, by rank and then document order, listed breadth first (by
    /// depth, then document order) as an uncut walk lists them.
    private static func cut(_ found: [Candidate], to cap: Int) -> [Candidate] {
        let ranked = found.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            return a.path.lexicographicallyPrecedes(b.path)
        }
        return ranked.prefix(max(0, cap)).sorted { a, b in
            if a.depth != b.depth { return a.depth < b.depth }
            return a.path.lexicographicallyPrecedes(b.path)
        }
    }

    /// The focused element, read before the walk (a call or two), for when the walk does not
    /// reach it: placed in the last root (the window) and visible in that root's frame.
    private func focusCandidate(_ roots: [Root]) -> Candidate? {
        guard let node = focused, let last = roots.indices.last, now() < deadline, let f = tree.facts(node),
              let role = ElementRules.role(f, parentRole: nil), let frame = f.frame,
              ElementRules.isVisible(frame, clip: roots[last].clip, screens: screens) else { return nil }
        var ranOut = false
        let label = ElementRules.label(role: role, facts: f, value: {
            guard now() < deadline else { ranOut = true; return nil }
            return ElementRules.isSecure(f) ? nil : tree.value(node)
        }, innerText: {
            innerText(node, ranOut: &ranOut)
        })
        guard !ranOut, let label else { return nil }
        let element = Found(node: node, role: role, label: label, frame: frame, enabled: f.enabled ?? true, root: last)
        return Candidate(found: element, inSheet: false, rank: 0, depth: maxDepth + 1, path: [last, Int.max])
    }

    /// The first text inside a row or a link (a cell's text, a link's words): up to two
    /// levels down, a few nodes. Sets `ranOut` when the budget ends first.
    private func innerText(_ node: Tree.Node, ranOut: inout Bool) -> String? {
        var level = [node]
        for _ in 0..<2 {
            var next: [Tree.Node] = []
            for n in level.prefix(3) {
                guard now() < deadline else { ranOut = true; return nil }
                for c in tree.children(n, role: nil).prefix(4) {
                    guard now() < deadline else { ranOut = true; return nil }
                    guard let f = tree.facts(c) else { continue }
                    if let t = ElementRules.clean(f.title) ?? ElementRules.clean(f.description) { return t }
                    if f.role == "AXStaticText" || f.role == "AXTextField", !ElementRules.isSecure(f) {
                        guard now() < deadline else { ranOut = true; return nil }
                        if let v = ElementRules.clean(tree.value(c)) { return v }
                    }
                    next.append(c)
                }
            }
            level = next
        }
        return nil
    }
}
