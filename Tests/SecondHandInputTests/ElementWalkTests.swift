import ApplicationServices
import CoreGraphics
import Foundation
import SecondHandCore
import Synchronization
import Testing
@testable import SecondHandInput

// The element list's rules and its walk, on a fake tree (no Accessibility calls).

/// A tree of numbered nodes. Every call is recorded with the fake clock's time, and each
/// call moves the clock on by `tick` nanoseconds.
private final class FakeTree: ElementTree {
    var facts: [Int: ElementNodeFacts] = [:]
    var values: [Int: String] = [:]
    var kids: [Int: [Int]] = [:]
    /// What `children` gives for a table or outline (its visible rows).
    var visibleRows: [Int: [Int]] = [:]
    var now: UInt64 = 0
    var tick: UInt64 = 0
    private(set) var calls: [(kind: String, node: Int, at: UInt64)] = []

    private func record(_ kind: String, _ node: Int) {
        calls.append((kind, node, now))
        now += tick
    }

    func facts(_ node: Int) -> ElementNodeFacts? {
        record("facts", node)
        return facts[node]
    }

    func value(_ node: Int) -> String? {
        record("value", node)
        return values[node]
    }

    func children(_ node: Int, role: String?) -> [Int] {
        record(role == "AXTable" || role == "AXOutline" ? "rows" : "children", node)
        if role == "AXTable" || role == "AXOutline", let rows = visibleRows[node] { return rows }
        return kids[node] ?? []
    }

    func read(_ node: Int) -> Bool { calls.contains { $0.node == node } }
    func readValue(_ node: Int) -> Bool { calls.contains { $0.node == node && $0.kind == "value" } }

    /// `node` with `facts` and `children`.
    func add(_ node: Int, _ role: String, title: String? = nil, frame: CGRect? = nil, subrole: String? = nil, description: String? = nil,
             help: String? = nil, placeholder: String? = nil, enabled: Bool? = true, children: [Int] = []) {
        facts[node] = ElementNodeFacts(role: role, subrole: subrole, title: title, description: description, help: help, placeholder: placeholder,
                                       enabled: enabled, frame: frame)
        kids[node] = children
    }
}

private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
private let windowFrame = CGRect(x: 100, y: 50, width: 800, height: 600)

private func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat = 60, _ h: CGFloat = 24) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }

private func walk(_ tree: FakeTree, roots: [Int] = [1], budgetNs: UInt64 = 1_000_000_000, maxElements: Int = 150, maxRows: Int = 30)
    -> (found: [ElementWalker<FakeTree>.Found], truncated: Bool) {
    let walker = ElementWalker(tree: tree, screens: [screen], now: { tree.now }, deadline: tree.now + budgetNs, maxElements: maxElements,
                               maxRows: maxRows)
    return walker.walk(roots.map { .init(node: $0, clip: tree.facts[$0]?.frame ?? screen) })
}

/// The whole walk (what was found, cut and counted), with the element that has keyboard focus.
private func fullWalk(_ tree: FakeTree, roots: [Int] = [1], focused: Int? = nil, budgetNs: UInt64 = 1_000_000_000, maxElements: Int = 150,
                      maxRows: Int = 30) -> ElementWalker<FakeTree>.Walk {
    var walker = ElementWalker(tree: tree, screens: [screen], now: { tree.now }, deadline: tree.now + budgetNs, maxElements: maxElements,
                               maxRows: maxRows)
    walker.focused = focused
    return walker.run(roots.map { .init(node: $0, clip: tree.facts[$0]?.frame ?? screen) })
}

// MARK: - Rules

@Suite struct ElementRuleTests {
    @Test func rolesTheListKeeps() {
        func role(_ r: String, _ sub: String? = nil, parent: String? = nil) -> ElementRole? {
            ElementRules.role(ElementNodeFacts(role: r, subrole: sub), parentRole: parent)
        }
        #expect(role("AXButton") == .button && role("AXDisclosureTriangle") == .button)
        #expect(role("AXLink") == .link)
        #expect(["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"].allSatisfy { role($0) == .field })
        // A search field has its own role word, so the model can tell it from other fields.
        #expect(role("AXTextField", "AXSearchField") == .search)
        #expect(role("AXSearchField") == .search)
        #expect(role("AXComboBox", "AXSearchField") == .search)
        #expect(role("AXTextField", "AXSecureTextField") == .field)
        #expect(role("AXCheckBox") == .checkbox && role("AXCheckBox", "AXSwitch") == .checkbox)
        #expect(role("AXRadioButton") == .radio)
        #expect(role("AXRadioButton", parent: "AXTabGroup") == .tab && role("AXRadioButton", "AXTabButton") == .tab)
        #expect(role("AXPopUpButton") == .popup && role("AXMenuButton") == .menu && role("AXMenuItem") == .item)
        #expect(role("AXSlider") == .slider && role("AXRow") == .row)
        #expect([role("AXStaticText"), role("AXGroup"), role("AXImage"), role("AXWebArea"), role("AXScrollArea"), role("AXCell")].allSatisfy { $0 == nil })
        #expect(ElementRules.descends("AXGroup") && ElementRules.descends("AXWebArea") && ElementRules.descends(nil))
        #expect(!ElementRules.descends("AXButton") && !ElementRules.descends("AXRow") && !ElementRules.descends("AXStaticText"))
    }

    private func label(_ role: ElementRole, _ f: ElementNodeFacts, value: String? = nil, inner: String? = nil) -> (String?, valueRead: Bool) {
        var read = false
        let l = ElementRules.label(role: role, facts: f, value: { read = true; return value }, innerText: { inner })
        return (l, read)
    }

    @Test func labelsTakeTheTitleThenTheDescriptionThenAShortValueThenTheHelp() {
        #expect(label(.button, ElementNodeFacts(title: "Save", description: "Saves")).0 == "Save")
        #expect(label(.button, ElementNodeFacts(title: "  ", description: "All Clear")).0 == "All Clear")
        #expect(label(.popup, ElementNodeFacts(role: "AXPopUpButton"), value: "Medium").0 == "Medium")
        #expect(label(.popup, ElementNodeFacts(help: "Text size"), value: String(repeating: "x", count: 41)).0 == "Text size", "a long value is no label")
        #expect(label(.button, ElementNodeFacts(help: "Shows the sidebar")).0 == "Shows the sidebar")
        #expect(label(.button, ElementNodeFacts()).0 == nil, "nothing to name it: not listed")
        #expect(label(.button, ElementNodeFacts(title: "Save")).valueRead == false, "the value is read only when needed")
    }

    /// An element with no title is named by its description, then its placeholder, then its
    /// help text, so it can be clicked by label; a place to type the same way.
    @Test func labelsFallBackFromTheTitleToTheDescriptionThePlaceholderAndTheHelp() {
        for role in [ElementRole.button, .field, .search] {
            #expect(label(role, ElementNodeFacts(title: "Save", description: "Saves", help: "Saves it", placeholder: "Name")).0 == "Save")
            #expect(label(role, ElementNodeFacts(description: "Saves", help: "Saves it", placeholder: "Name")).0 == "Saves")
            #expect(label(role, ElementNodeFacts(help: "Saves it", placeholder: "Name")).0 == "Name", "\(role): the placeholder before the help")
            #expect(label(role, ElementNodeFacts(help: "Saves it")).0 == "Saves it")
        }
        let search = label(.search, ElementNodeFacts(role: "AXTextField", subrole: "AXSearchField", placeholder: "Search Acme"), value: "x")
        #expect(search.0 == "Search Acme" && !search.valueRead, "a named field's value is not read")
        #expect(label(.search, ElementNodeFacts(role: "AXTextField", subrole: "AXSearchField"), value: "").0 == "(empty)")
        #expect(label(.search, ElementNodeFacts(role: "AXTextField", subrole: "AXSearchField"), value: "weekly report").0 == "weekly report")
    }

    @Test func labelsAreOneShortLine() {
        let long = String(repeating: "abcdefghij", count: 6)
        let capped = label(.button, ElementNodeFacts(title: long)).0
        #expect(capped?.count == 40 && capped?.hasSuffix("…") == true && capped?.hasPrefix("abcdefghij") == true)
        #expect(label(.button, ElementNodeFacts(title: "  Send \n\t now \u{FFFC} ")).0 == "Send now")
        #expect(label(.button, ElementNodeFacts(title: String(repeating: "a", count: 40))).0 == String(repeating: "a", count: 40))
    }

    @Test func textFieldsAreNamedByTheirPlaceholderOrValue() {
        #expect(label(.field, ElementNodeFacts(role: "AXTextField", title: "To")).0 == "To")
        #expect(label(.field, ElementNodeFacts(role: "AXTextField", placeholder: "Search")).0 == "Search")
        #expect(label(.field, ElementNodeFacts(role: "AXTextField"), value: "").0 == "(empty)")
        #expect(label(.field, ElementNodeFacts(role: "AXTextField"), value: nil).0 == "(empty)")
        let text = "Dear team, the report is attached and ready for review"
        #expect(label(.field, ElementNodeFacts(role: "AXTextArea"), value: text).0 == String(text.prefix(30)))
        #expect(label(.field, ElementNodeFacts(role: "AXTextArea"), value: "line one\nline two").0 == "line one line two")
    }

    @Test func passwordFieldsNeverHaveTheirValueRead() {
        for f in [ElementNodeFacts(role: "AXSecureTextField"), ElementNodeFacts(role: "AXTextField", subrole: "AXSecureTextField")] {
            let (l, read) = label(.field, f, value: "hunter2")
            #expect(l == "password field")
            #expect(!read)
        }
        let named = label(.field, ElementNodeFacts(role: "AXTextField", subrole: "AXSecureTextField", placeholder: "Password"), value: "hunter2")
        #expect(named.0 == "Password" && !named.valueRead)
    }

    @Test func rowsAndLinksTakeTheTextInsideThem() {
        #expect(label(.row, ElementNodeFacts(role: "AXRow"), inner: "Report.pdf").0 == "Report.pdf")
        #expect(label(.link, ElementNodeFacts(role: "AXLink"), inner: "Read more").0 == "Read more")
        #expect(label(.button, ElementNodeFacts(role: "AXButton"), inner: "Ignored").0 == nil)
    }

    @Test func visibleMeansClickableOnScreen() {
        let clip = CGRect(x: 100, y: 100, width: 400, height: 300)
        #expect(ElementRules.isVisible(box(200, 200), clip: clip, screens: [screen]))
        #expect(!ElementRules.isVisible(box(200, 200, 5, 20), clip: clip, screens: [screen]), "under 6 points")
        #expect(!ElementRules.isVisible(box(200, 200, 20, 5), clip: clip, screens: [screen]))
        #expect(ElementRules.isVisible(box(80, 200, 60, 24), clip: clip, screens: [screen]), "partly clipped, center inside")
        #expect(!ElementRules.isVisible(box(60, 200, 60, 24), clip: clip, screens: [screen]), "center outside the window")
        #expect(!ElementRules.isVisible(box(200, 396, 60, 24), clip: clip, screens: [screen]), "4 points showing")
        #expect(!ElementRules.isVisible(box(200, 200), clip: clip, screens: [CGRect(x: 2000, y: 0, width: 100, height: 100)]), "on no screen")
        #expect(ElementRules.mayHoldVisible(nil, clip: clip) && ElementRules.mayHoldVisible(.zero, clip: clip))
        #expect(!ElementRules.mayHoldVisible(box(600, 600), clip: clip))
    }

    @Test func readingOrderIsTopToBottomThenLeftToRight() {
        // A keypad, shuffled.
        var keys: [CGRect] = []
        for row in 0..<4 { for col in 0..<3 { keys.append(box(CGFloat(col) * 70, 100 + CGFloat(row) * 50, 60, 40)) } }
        let shuffled = [7, 2, 11, 0, 5, 9, 1, 10, 3, 6, 8, 4]
        let order = ElementRules.readingOrder(shuffled.map { keys[$0] })
        #expect(order.map { shuffled[$0] } == Array(0..<12))
        // One line of controls of different heights reads left to right.
        let line = [box(300, 12, 60, 16), box(10, 8, 60, 24), box(150, 10, 80, 20)]
        #expect(ElementRules.readingOrder(line) == [1, 2, 0])
        // A tall list on the left reads before the buttons beside it.
        let side = [box(400, 60, 60, 24), box(10, 50, 200, 500), box(400, 300, 60, 24), box(10, 10, 60, 24)]
        #expect(ElementRules.readingOrder(side) == [3, 1, 0, 2])
        #expect(ElementRules.readingOrder([]) == [])
    }
}

// MARK: - The walk

@Suite struct ElementWalkerTests {
    @Test func keepsVisibleControlsAndPrunesTheRest() {
        let t = FakeTree()
        t.add(1, "AXWindow", title: "Doc", frame: windowFrame, children: [2, 3, 4])
        t.add(2, "AXToolbar", frame: box(100, 50, 800, 40), children: [5, 6])
        t.add(3, "AXStaticText", title: "Hello", frame: box(120, 100))
        t.add(4, "AXScrollArea", frame: box(100, 100, 800, 200), children: [7, 8, 9])
        t.add(5, "AXButton", title: "Back", frame: box(110, 55), children: [11])
        t.add(6, "AXButton", frame: box(180, 55)) // no label
        t.add(7, "AXButton", title: "In view", frame: box(150, 150))
        t.add(8, "AXButton", title: "Scrolled out", frame: box(150, 400)) // inside the window, outside the scroll area
        t.add(9, "AXGroup", frame: box(100, 700, 800, 100), children: [10]) // off the clip: never opened
        t.add(10, "AXButton", title: "Never read", frame: box(150, 710))
        t.add(11, "AXImage", frame: box(112, 57, 10, 10))
        let (found, truncated) = walk(t)
        #expect(found.map(\.label) == ["Back", "In view"])
        #expect(found.map(\.role) == [.button, .button])
        #expect(found.map(\.frame) == [box(110, 55), box(150, 150)])
        #expect(!truncated)
        #expect(!t.read(10) && !t.read(11), "no reads inside a pruned container or a button")
    }

    @Test func theBudgetEndsTheWalkBeforeAnyLateCall() {
        let t = FakeTree()
        t.tick = 1_000_000 // 1 ms per call
        t.add(1, "AXWindow", frame: windowFrame, children: Array(2...60))
        for n in 2...60 { t.add(n, "AXButton", title: "B\(n)", frame: box(110 + CGFloat(n % 10) * 70, 60 + CGFloat(n / 10) * 30)) }
        let (found, truncated) = walk(t, budgetNs: 10_000_000)
        #expect(truncated)
        #expect(found.count == 8, "the window's two calls, then one call per button, within 10 ms")
        #expect(t.calls.allSatisfy { $0.at < 10_000_000 }, "no call at or after the deadline")
    }

    @Test func theCapEndsTheWalk() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: Array(2...11))
        for n in 2...11 { t.add(n, "AXButton", title: "B\(n)", frame: box(110 + CGFloat(n) * 60, 60)) }
        let capped = walk(t, maxElements: 3)
        #expect(capped.found.map(\.label) == ["B2", "B3", "B4"] && capped.truncated)
        let all = walk(t, maxElements: 10)
        #expect(all.found.count == 10 && !all.truncated, "exactly the cap with nothing left: complete")
    }

    @Test func tablesGiveTheirVisibleRowsUpToThirty() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: CGRect(x: 0, y: 0, width: 800, height: 900), children: [2])
        t.add(2, "AXTable", frame: CGRect(x: 0, y: 0, width: 800, height: 2000), children: Array(500...600))
        t.visibleRows[2] = Array(10...49)
        for n in 10...49 { t.add(n, "AXRow", title: "Row \(n)", frame: box(0, CGFloat(n - 10) * 20, 800, 20)) }
        let (found, truncated) = walk(t)
        #expect(found.count == 30 && found.allSatisfy { $0.role == .row } && truncated)
        #expect(t.calls.contains { $0.kind == "rows" && $0.node == 2 } && !t.read(500), "visible rows, not every child")
    }

    @Test func rowsWithoutANameTakeTheirCellText() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: [2])
        t.add(2, "AXOutline", frame: windowFrame)
        t.visibleRows[2] = [3]
        t.add(3, "AXRow", frame: box(100, 60, 800, 20), children: [4])
        t.add(4, "AXCell", frame: box(100, 60, 300, 20), children: [5, 6])
        t.add(5, "AXImage", frame: box(100, 60, 16, 16))
        t.add(6, "AXTextField", frame: box(120, 60, 200, 20))
        t.values[6] = "Report.pdf"
        #expect(walk(t).found.map(\.label) == ["Report.pdf"])
    }

    @Test func aSheetHidesTheWindowBehindIt() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3])
        t.add(2, "AXButton", title: "Behind", frame: box(110, 600))
        t.add(3, "AXSheet", frame: box(300, 50, 400, 200), children: [4, 5])
        t.add(4, "AXButton", title: "Cancel", frame: box(400, 200))
        t.add(5, "AXButton", title: "Save", frame: box(500, 200))
        #expect(walk(t).found.map(\.label) == ["Cancel", "Save"])
    }

    @Test func passwordFieldsAreListedButNeverRead() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3, 4])
        t.add(2, "AXTextField", frame: box(200, 200, 200, 24), subrole: "AXSecureTextField")
        t.add(3, "AXTextField", title: "Email", frame: box(200, 150, 200, 24))
        t.add(4, "AXTextField", frame: box(200, 250, 200, 24))
        t.values = [2: "hunter2", 3: "a@b.c", 4: ""]
        let found = walk(t).found
        #expect(found.map(\.label) == ["password field", "Email", "(empty)"])
        #expect(found.map(\.role) == [.field, .field, .field])
        #expect(!t.readValue(2) && !t.readValue(3) && t.readValue(4))
    }

    @Test func disabledControlsAreKeptAsDisabled() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3])
        t.add(2, "AXButton", title: "Send", frame: box(200, 200), enabled: false)
        t.add(3, "AXButton", title: "Draft", frame: box(300, 200), enabled: nil)
        #expect(walk(t).found.map(\.enabled) == [false, true], "unknown counts as enabled")
    }

    @Test func eachElementKnowsItsRoot() {
        let t = FakeTree()
        t.add(1, "AXMenu", frame: box(200, 200, 200, 100), children: [3, 4])
        t.add(3, "AXMenuItem", title: "Copy", frame: box(200, 200, 200, 20))
        t.add(4, "AXMenuItem", frame: box(200, 220, 200, 4)) // a separator
        t.add(2, "AXWindow", frame: windowFrame, children: [5])
        t.add(5, "AXButton", title: "OK", frame: box(150, 150))
        let found = walk(t, roots: [1, 2]).found
        #expect(found.map(\.label) == ["Copy", "OK"] && found.map(\.root) == [0, 1] && found.map(\.role) == [.item, .button])
    }

    @Test func unreadableNodesAreSkipped() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3])
        t.kids[2] = [4] // node 2 has no facts: gone
        t.add(3, "AXButton", title: "Still here", frame: box(200, 200))
        t.add(4, "AXButton", title: "Under a gone node", frame: box(300, 200))
        #expect(walk(t).found.map(\.label) == ["Still here"])
    }
}

// MARK: - What survives a cut

/// A chat app in a web view: a top bar (a search field with no title, two buttons), a side list
/// of 300 rows, a conversation of 400 text nodes, and a composer (a text area, a Send button and
/// an icon button with no name). The top bar and the composer sit deeper than the rows and the
/// text. Row 33 has keyboard focus. Each call to the app takes 0.15 ms, so 80 ms holds about
/// 530 calls: fewer than the rows and the text take.
private func chatApp() -> FakeTree {
    let t = FakeTree()
    t.tick = 150_000
    let window = CGRect(x: 0, y: 0, width: 1200, height: 800)
    t.add(1, "AXWindow", title: "Acme", frame: window, children: [2])
    t.add(2, "AXGroup", frame: window, children: [3])
    t.add(3, "AXWebArea", frame: window, children: [4])
    t.add(4, "AXGroup", frame: window, children: [10, 20, 30])
    // The top bar: the search field is three levels down.
    t.add(10, "AXGroup", frame: box(0, 0, 1200, 50), children: [11])
    t.add(11, "AXGroup", frame: box(0, 0, 1200, 50), children: [12])
    t.add(12, "AXGroup", frame: box(0, 0, 1200, 50), children: [13, 14, 15])
    t.add(13, "AXTextField", frame: box(400, 10, 400, 30), subrole: "AXSearchField", placeholder: "Search Acme")
    t.add(14, "AXButton", frame: box(10, 10, 30, 30), description: "Back")
    t.add(15, "AXButton", title: "Help", frame: box(1150, 10, 30, 30))
    // The side list: 300 rows of 20 points; rows 0 to 36 are on screen.
    t.add(20, "AXList", frame: box(0, 50, 250, 6000), children: Array(1000..<1300))
    for n in 0..<300 { t.add(1000 + n, "AXRow", title: "Channel \(n)", frame: box(0, 50 + CGFloat(n) * 20, 250, 20)) }
    // The conversation (400 text nodes) and the composer.
    t.add(30, "AXGroup", frame: box(250, 50, 950, 750), children: [31, 40])
    t.add(31, "AXGroup", frame: box(250, 50, 950, 650), children: Array(2000..<2400))
    for n in 0..<400 { t.add(2000 + n, "AXStaticText", title: "Message \(n)", frame: box(260, 60 + CGFloat(n) * 20, 600, 18)) }
    t.add(40, "AXGroup", frame: box(250, 700, 950, 100), children: [41])
    t.add(41, "AXGroup", frame: box(250, 700, 950, 100), children: [42, 43, 44])
    t.add(42, "AXTextArea", frame: box(260, 710, 700, 40), description: "Message #general")
    t.add(43, "AXButton", frame: box(980, 715, 60, 30), description: "Send")
    t.add(44, "AXButton", frame: box(1050, 715, 30, 30)) // an icon with no name: not listed
    return t
}

@Suite struct ElementCutTests {
    @Test func aChatAppInAWebViewKeepsItsPlacesToTypeAndItsControls() throws {
        let t = chatApp()
        let w = fullWalk(t, focused: 1033, budgetNs: 80_000_000)
        let labels = w.found.map(\.label)
        for name in ["Search Acme", "Message #general", "Back", "Help", "Send", "Channel 33"] {
            #expect(labels.contains(name), "\(name) is listed")
        }
        let search = try #require(w.found.first { $0.label == "Search Acme" })
        #expect(search.role == .search)
        #expect(w.truncated, "the time ran out in the conversation, and rows were left out")
        #expect(t.calls.allSatisfy { $0.at < 80_000_000 }, "no call at or after the deadline")
        // Only rows are cut: 30 rows (the row cap) plus the focused one, and the rest of the 37
        // rows on screen are counted as dropped. The text is never listed.
        let rows: Int = w.found.filter { $0.role == .row }.count
        let others: Int = w.found.count - rows
        let seen: Int = w.found.count + 6
        #expect(rows == 31)
        #expect(others == 5)
        #expect(w.dropped == 6)
        #expect(w.seen == seen)
    }

    /// With a small cap the cut keeps the places to type and the focused element first, then
    /// the controls, then rows in document order.
    @Test func theCutKeepsPlacesToTypeThenControlsThenRows() {
        let w = fullWalk(chatApp(), focused: 1033, budgetNs: 80_000_000, maxElements: 20)
        let firstRows = (0..<14).map { "Channel \($0)" }
        let expected = Set(["Search Acme", "Message #general", "Channel 33", "Back", "Help", "Send"] + firstRows)
        let kept = Set(w.found.map(\.label))
        #expect(kept == expected)
        #expect(w.found.count == 20 && w.truncated)
        // Rows 14 to 29 lost to the cap, and 6 more rows on screen to the row cap.
        #expect(w.dropped == 22)
    }

    /// A small window is listed as before: nothing dropped, the walk's order, not truncated.
    @Test func aSmallWindowIsListedAsBefore() {
        let t = FakeTree()
        t.add(1, "AXWindow", title: "Prefs", frame: windowFrame, children: [2, 3, 4])
        t.add(2, "AXToolbar", frame: box(100, 50, 800, 40), children: [5, 6])
        t.add(3, "AXGroup", frame: box(100, 100, 800, 200), children: [7, 8, 9])
        t.add(4, "AXTable", frame: box(100, 300, 800, 300), children: [10, 11, 12])
        t.add(5, "AXButton", title: "General", frame: box(110, 55))
        t.add(6, "AXTextField", frame: box(700, 55, 150, 24), subrole: "AXSearchField", placeholder: "Search")
        t.add(7, "AXCheckBox", title: "Show icons", frame: box(120, 120, 120, 20))
        t.add(8, "AXTextField", title: "Name", frame: box(120, 160, 200, 24))
        t.add(9, "AXGroup", frame: box(100, 200, 800, 100), children: [13])
        t.add(10, "AXRow", title: "One", frame: box(100, 300, 800, 20))
        t.add(11, "AXRow", title: "Two", frame: box(100, 320, 800, 20))
        t.add(12, "AXRow", title: "Three", frame: box(100, 340, 800, 20))
        t.add(13, "AXPopUpButton", title: "Theme", frame: box(120, 220, 120, 20))
        let w = fullWalk(t, focused: 8)
        #expect(w.found.map(\.label) == ["General", "Search", "Show icons", "Name", "One", "Two", "Three", "Theme"], "breadth first, as before")
        let roles: [ElementRole] = w.found.map(\.role)
        let expectedRoles: [ElementRole] = [.button, .search, .checkbox, .field, .row, .row, .row, .popup]
        #expect(roles == expectedRoles)
        #expect(!w.truncated)
        #expect(w.dropped == 0)
        #expect(w.seen == 8)
    }

    /// A toolbar control a few levels down still comes before the hundreds of nodes of a
    /// long list that sits before it in document order.
    @Test func theWalkReachesAShallowControlAfterADeepLongSubtree() {
        let t = FakeTree()
        t.tick = 100_000 // 0.1 ms per call: 800 calls in 80 ms
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3])
        // A list of 600 entries, each a chain of groups 70 levels deep.
        t.add(2, "AXGroup", frame: box(100, 100, 800, 500), children: [4])
        t.add(4, "AXGroup", frame: box(100, 100, 800, 500), children: Array(10_000..<10_600))
        for n in 0..<600 {
            let top = 10_000 + n
            t.add(top, "AXGroup", frame: box(100, 100, 800, 20), children: [100_000 + n * 100])
            for d in 0..<70 {
                let id = 100_000 + n * 100 + d
                t.add(id, "AXGroup", frame: box(100, 100, 800, 20), children: d < 69 ? [id + 1] : [])
            }
        }
        // After it, the toolbar: the Settings button three levels down.
        t.add(3, "AXGroup", frame: box(100, 50, 800, 40), children: [5])
        t.add(5, "AXGroup", frame: box(100, 50, 800, 40), children: [6])
        t.add(6, "AXButton", title: "Settings", frame: box(800, 55))
        let w = fullWalk(t, budgetNs: 80_000_000)
        #expect(w.found.map(\.label) == ["Settings"])
        #expect(w.truncated)
    }

    /// The element with keyboard focus is listed even where the walk does not get to it in time.
    @Test func theFocusedElementIsListedWhenTheWalkDoesNotReachIt() {
        let t = FakeTree()
        t.tick = 1_000_000 // 1 ms per call
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3])
        t.add(2, "AXGroup", frame: windowFrame, children: Array(100..<200))
        for n in 100..<200 { t.add(n, "AXGroup", frame: windowFrame, children: [n + 1000]) }
        t.add(1150, "AXTextField", frame: box(300, 300, 200, 24), placeholder: "Reply")
        t.add(3, "AXButton", title: "Close", frame: box(110, 55))
        let w = fullWalk(t, focused: 1150, budgetNs: 20_000_000)
        #expect(w.found.map(\.label).contains("Reply"))
        #expect(w.found.map(\.label).contains("Close"))
        #expect(w.truncated)
        // Read once, before the walk: it is not listed twice when the walk meets it too.
        let met = fullWalk(t, focused: 1150)
        let replies: Int = met.found.filter { $0.label == "Reply" }.count
        #expect(replies == 1)
        // Outside the window and the walk complete: not listed.
        let other = FakeTree()
        other.add(1, "AXWindow", frame: windowFrame, children: [2])
        other.add(2, "AXButton", title: "OK", frame: box(150, 150))
        other.add(9, "AXTextField", title: "Elsewhere", frame: box(300, 300, 200, 24))
        #expect(fullWalk(other, focused: 9).found.map(\.label) == ["OK"])
    }

    /// The row cap still holds, and a container too deep to open makes the list truncated.
    @Test func tooDeepToOpenIsTruncated() {
        let t = FakeTree()
        t.add(1, "AXWindow", frame: windowFrame, children: [2, 3])
        t.add(3, "AXButton", title: "OK", frame: box(150, 150))
        for d in 0..<70 { t.add(2 + d * 10, "AXGroup", frame: windowFrame, children: d < 69 ? [2 + (d + 1) * 10] : []) }
        var walker = ElementWalker(tree: t, screens: [screen], now: { t.now }, deadline: 1_000_000_000, maxElements: 150, maxRows: 30)
        walker.maxDepth = 10
        let w = walker.run([.init(node: 1, clip: windowFrame)])
        let labels: [String] = w.found.map(\.label)
        #expect(labels == ["OK"])
        #expect(w.truncated)
    }
}

// MARK: - Web content

/// Records the apps it was asked to build their web tree for.
private final class CountingRequester: AccessibilityRequester {
    private let calls = Mutex<[Int32]>([])
    var pids: [Int32] { calls.withLock { $0 } }
    func requestAccessibility(pid: Int32) { calls.withLock { $0.append(pid) } }
}

private func run(_ tree: FakeTree) -> ElementWalker<FakeTree>.Walk {
    ElementWalker(tree: tree, screens: [screen], now: { tree.now }, deadline: tree.now + 1_000_000_000, maxElements: 150, maxRows: 30)
        .run([.init(node: 1, clip: tree.facts[1]?.frame ?? screen)])
}

/// A browser window: a toolbar button, and a web area holding `links` links.
private func browser(links: Int) -> FakeTree {
    let t = FakeTree()
    t.add(1, "AXWindow", title: "Page", frame: windowFrame, children: [2, 3])
    t.add(2, "AXButton", title: "Back", frame: box(110, 55))
    t.add(3, "AXWebArea", frame: box(100, 100, 800, 500), children: [4])
    t.add(4, "AXGroup", frame: box(100, 100, 800, 500), children: Array(10..<(10 + links)))
    for n in 0..<links { t.add(10 + n, "AXLink", title: "Link \(n)", frame: box(150 + CGFloat(n) * 70, 150)) }
    return t
}

@Suite struct WebTreeRequestTests {
    @Test func theWalkSaysWhetherItReadAWebAreaAndWhatItListedInside() {
        let w = run(browser(links: 2))
        #expect(w.sawWebArea && w.webElements == 2)
        #expect(w.found.map(\.label) == ["Back", "Link 0", "Link 1"] && w.found.map(\.inWebArea) == [false, true, true])
        let native = FakeTree()
        native.add(1, "AXWindow", frame: windowFrame, children: [2])
        native.add(2, "AXButton", title: "OK", frame: box(150, 150))
        #expect(!run(native).sawWebArea && run(native).webElements == 0)
        #expect(run(browser(links: 0)).sawWebArea, "an empty web area still counts as one")
    }

    /// A web area with fewer than 3 listed elements: the app is asked, once per run.
    @Test func anAppIsAskedOnceAndOnlyWhenItsWebAreaListsFewerThanThree() {
        let requester = CountingRequester()
        let web = WebTreeRequests(requester: requester)
        func ask(_ pid: Int32, _ tree: FakeTree) -> Bool {
            let w = run(tree)
            return web.shouldAsk(pid: pid, sawWebArea: w.sawWebArea, webElements: w.webElements)
        }
        let native = FakeTree()
        native.add(1, "AXWindow", frame: windowFrame, children: [2])
        native.add(2, "AXButton", title: "OK", frame: box(150, 150))
        #expect(!ask(10, native), "no web area")
        #expect(!ask(10, browser(links: 3)), "a web tree with 3 elements is built already")
        #expect(ask(10, browser(links: 2)))
        #expect(!ask(10, browser(links: 0)), "once per app")
        #expect(ask(11, browser(links: 0)), "another app")
        #expect(!web.shouldAsk(pid: 0, sawWebArea: true, webElements: 0), "no app")
        web.ask(pid: 10)
        web.ask(pid: 11)
        #expect(requester.pids == [10, 11])
        #expect(web.askedPIDs == [10, 11])
    }

    @Test func turnedOffNoAppIsAsked() {
        let requester = CountingRequester()
        let off = WebTreeRequests(enabled: false, requester: requester)
        #expect(!off.shouldAsk(pid: 12, sawWebArea: true, webElements: 0))
        #expect(off.askedPIDs.isEmpty && requester.pids.isEmpty)
    }

    @Test func theLiveSourceAsksByDefaultWithManualAccessibilityOnly() {
        #expect(AXElementSource().webTree.enabled)
        #expect(!AXElementSource(askAppsForAccessibility: false).webTree.enabled)
        #expect(ManualAccessibilityRequester.attribute == "AXManualAccessibility")
        #expect(WebTreeRequests.fewWebElements == 3)
    }
}

// MARK: - Hands

@Suite struct ElementClickExecutorTests {
    /// The agent loop resolves a click on a listed element to a point first; one that reaches Hands as written
    /// is refused and posts nothing (it has no point: it must never click where the pointer is).
    @Test func anUnresolvedElementClickIsRefused() async {
        let rig = Rig()
        let r = await rig.run(.clickElement(.id(ElementID(7)), button: .left, count: 1))
        #expect(r.outcome == .failed(reason: "unsupported: the agent loop clicks a listed element at the point it finds"))
        let byLabel = await rig.run(.clickElement(.label("Save"), button: .left, count: 1))
        #expect(byLabel.outcome == .failed(reason: InputExecutor.unresolvedElementClick))
        #expect(InputExecutor.unresolvedElementClick == "unsupported: the agent loop clicks a listed element at the point it finds")
        #expect(rig.events.isEmpty)
    }
}

// MARK: - The live source's own parts (no Accessibility reads)

@Suite struct AXElementSourceTests {
    @Test func theTimeoutIsAtMostOneAndAHalfTenths() {
        #expect(AXElementSource(messagingTimeout: 5).messagingTimeout == 0.15)
        #expect(AXElementSource(messagingTimeout: 0.05).messagingTimeout == 0.05)
        #expect(AXElementSource().messagingTimeout == 0.15 && AXElementSource().maxRows == 30)
    }

    /// Ids it never listed are refused before any call to an app.
    @Test func locateRefusesWhatItDidNotList() async {
        let source = AXElementSource()
        let foreign = ElementSnapshot(serial: 999, pid: 1, appName: "Other",
                                      elements: [ScreenElement(id: ElementID(1), role: .button, label: "OK", frame: box(10, 10))])
        #expect(await source.locate(ElementID(2), in: foreign) == .failure(.notListed))
        #expect(await source.locate(ElementID(1), in: foreign) == .failure(.gone), "not one of its snapshots")
    }

    @Test func batchedValuesAreDecodedByType() {
        #expect(AXTree.string("Save" as CFString) == "Save")
        #expect(AXTree.string(kCFBooleanTrue) == nil && AXTree.string(nil) == nil)
        #expect(AXTree.bool(kCFBooleanFalse) == false && AXTree.bool(kCFBooleanTrue) == true && AXTree.bool("x" as CFString) == nil)
        var p = CGPoint(x: 10, y: 20), s = CGSize(width: 30, height: 40)
        let pos = AXValueCreate(.cgPoint, &p)!, size = AXValueCreate(.cgSize, &s)!
        #expect(AXTree.frame(position: pos, size: size) == CGRect(x: 10, y: 20, width: 30, height: 40))
        #expect(AXTree.frame(position: size, size: pos) == nil, "a size is not a position")
        #expect(AXTree.frame(position: pos, size: nil) == nil)
        var err = AXError.attributeUnsupported
        let error = AXValueCreate(.axError, &err)!
        #expect(AXTree.isError(error) && !AXTree.isError(pos) && !AXTree.isError("x" as CFString))
        #expect(AXTree.element("x" as CFString) == nil && AXTree.elements(nil).isEmpty && AXTree.elements(array: nil).isEmpty)
    }
}
