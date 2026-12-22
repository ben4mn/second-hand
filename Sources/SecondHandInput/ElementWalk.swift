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
}

/// The rules of the element list, as pure functions.
enum ElementRules {
    static let secureTextField = "AXSecureTextField"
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
        case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", secureTextField: .field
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

    /// The label: the title, else the description, else a short text value, else the help
    /// text. A text field with none of those: its placeholder, else `(empty)` or the first 30
    /// characters of its value. A password field's value is never read: with no name it is
    /// `password field`. A row or a link with no label takes the text inside it. Nil: the
    /// element is not listed.
    static func label(role: ElementRole, facts f: ElementNodeFacts, value: () -> String?, innerText: () -> String?) -> String? {
        let name = clean(f.title) ?? clean(f.description)
        if role == .field {
            if let n = name ?? clean(f.help) ?? clean(f.placeholder) { return capped(n) }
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

/// A breadth-first walk from the roots that keeps the elements the list shows, within a time
/// budget and a cap.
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
        var found: [Found]
        var truncated: Bool
        /// A web area (`AXWebArea`) was read: the window shows web content.
        var sawWebArea: Bool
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

    private struct Entry {
        var node: Tree.Node
        var clip: CGRect
        var parentRole: String?
        var depth: Int
        var root: Int
        var inSheet: Bool
        var inWeb = false
    }

    /// What it found, by root, in walk order, and whether more exist (budget or cap ran out).
    /// A root window with a sheet keeps only the sheet's elements: the window behind it
    /// does not take clicks.
    func walk(_ roots: [Root]) -> (found: [Found], truncated: Bool) {
        let w = run(roots)
        return (w.found, w.truncated)
    }

    /// `walk`, and whether it passed a web area and what it found inside one.
    func run(_ roots: [Root]) -> Walk {
        var queue = roots.enumerated().map { Entry(node: $1.node, clip: $1.clip, parentRole: nil, depth: 0, root: $0, inSheet: false) }
        var head = 0
        var found: [(Found, inSheet: Bool)] = []
        var rows = 0
        var truncated = false
        var sheetRoots = Set<Int>()
        var sawWebArea = false
        func inTime() -> Bool { now() < deadline }

        walking: while head < queue.count {
            guard inTime() else { truncated = true; break }
            let e = queue[head]
            head += 1
            guard let f = tree.facts(e.node), ElementRules.mayHoldVisible(f.frame, clip: e.clip) else { continue }
            let isSheet = f.role == "AXSheet"
            if isSheet { sheetRoots.insert(e.root) }
            if let role = ElementRules.role(f, parentRole: e.parentRole) {
                guard let frame = f.frame, ElementRules.isVisible(frame, clip: e.clip, screens: screens) else { continue }
                if role == .row, rows >= maxRows { truncated = true; continue }
                var ranOut = false
                let label = ElementRules.label(role: role, facts: f, value: {
                    guard inTime() else { ranOut = true; return nil }
                    return ElementRules.isSecure(f) ? nil : tree.value(e.node)
                }, innerText: {
                    innerText(e.node, ranOut: &ranOut)
                })
                if ranOut { truncated = true; break walking }
                guard let label else { continue }
                if role == .row { rows += 1 }
                found.append((Found(node: e.node, role: role, label: label, frame: frame, enabled: f.enabled ?? true, root: e.root,
                                    inWebArea: e.inWeb),
                              e.inSheet || isSheet))
                if found.count >= maxElements {
                    truncated = head < queue.count
                    break
                }
                continue
            }
            let isWeb = f.role == ElementRules.webArea
            if isWeb { sawWebArea = true }
            guard ElementRules.descends(f.role), e.depth < maxDepth else { continue }
            guard inTime() else { truncated = true; break }
            var clip = e.clip
            if let r = f.role, ElementRules.clipRoles.contains(r), let fr = f.frame, fr.width > 0, fr.height > 0 {
                clip = clip.intersection(fr)
                if clip.isNull { continue }
            }
            for c in tree.children(e.node, role: f.role) {
                queue.append(Entry(node: c, clip: clip, parentRole: f.role, depth: e.depth + 1, root: e.root, inSheet: e.inSheet || isSheet,
                                   inWeb: e.inWeb || isWeb))
            }
        }
        let kept = found.filter { !sheetRoots.contains($0.0.root) || $0.inSheet }.map(\.0)
        return Walk(found: kept, truncated: truncated, sawWebArea: sawWebArea)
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
