import CoreGraphics
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// The element list as the model reads it.

/// A frame of `width` x `height` points at `origin`, `rect` around `center`.
private func around(_ x: CGFloat, _ y: CGFloat, w: CGFloat = 60, h: CGFloat = 40) -> CGRect {
    CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
}

private func snapshot(_ elements: [ScreenElement], truncated: Bool = false, app: String = "Calculator") -> ElementSnapshot {
    ElementSnapshot(serial: 1, pid: 42, appName: app, windowTitle: app, elements: elements, truncated: truncated)
}

/// A 1440x900-point display at the origin, sent as a 720x450 picture.
private let halfMapper = CoordinateMapper(geometry: DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2),
                                          pictureSize: CGSize(width: 720, height: 450))

@Test func theListReadsAsTheBriefShows() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .button, label: "All Clear", frame: around(954, 944)),
                      ScreenElement(id: ElementID(2), role: .button, label: "4", frame: around(954, 1102))])
    let mapper = CoordinateMapper(geometry: DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1720, height: 1440), scale: 2),
                                  pictureSize: CGSize(width: 860, height: 720))
    let text = try #require(ElementListText.render(s, mapper: mapper))
    #expect(text == """
        Elements in Calculator (click by label, e.g. click "All Clear"):
        button "All Clear" 477,472
        button "4" 477,551
        """)
}

@Test func truncatedListsSayMoreExist() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .link, label: "Home", frame: around(100, 100))], truncated: true)
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text.hasSuffix("\nlink \"Home\" 50,50\nMore elements exist; use coordinates for them."))
    #expect(!(try #require(ElementListText.render(snapshot(s.elements), mapper: halfMapper))).contains("More elements"))
}

@Test func elementsOffThePictureAreLeftOut() throws {
    let s = snapshot([
        ScreenElement(id: ElementID(1), role: .button, label: "Other display", frame: around(1600, 100)),
        ScreenElement(id: ElementID(2), role: .field, label: "(empty)", frame: around(300, 200, w: 200, h: 24)),
        ScreenElement(id: ElementID(3), role: .button, label: "Below", frame: around(300, 950)),
        ScreenElement(id: ElementID(4), role: .checkbox, label: "Edge", frame: around(1440, 300)),
    ])
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text == """
        Elements in Calculator (click by label, e.g. click "(empty)"):
        field "(empty)" 150,100
        """, "the example names a listed one")
    #expect(ElementListText.render(snapshot([s.elements[0]]), mapper: halfMapper) == nil, "nothing left to list")
    #expect(ElementListText.render(snapshot([]), mapper: halfMapper) == nil)
}

@Test func disabledElementsSaySo() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .button, label: "Save", frame: around(200, 200), enabled: false),
                      ScreenElement(id: ElementID(2), role: .popup, label: "Medium", frame: around(400, 200))])
    let lines = try #require(ElementListText.render(s, mapper: halfMapper)).split(separator: "\n")
    #expect(lines[1] == "button \"Save\" 100,100 disabled")
    #expect(lines[2] == "popup \"Medium\" 200,100")
}

@Test func aSearchFieldReadsAsASearchField() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .search, label: "Search Acme", frame: around(800, 50, w: 400, h: 30)),
                      ScreenElement(id: ElementID(2), role: .field, label: "Message #general", frame: around(600, 700, w: 700, h: 40))])
    let lines = try #require(ElementListText.render(s, mapper: halfMapper)).split(separator: "\n")
    #expect(lines[1] == "search \"Search Acme\" 400,25")
    #expect(lines[2] == "field \"Message #general\" 300,350")
}

@Test func labelsStayOnOneQuotedLine() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .button, label: "Say \"Hi\"\nnow", frame: around(200, 200))], app: "My \"App\"")
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text == "Elements in My 'App' (click by label, e.g. click \"Say 'Hi' now\"):\nbutton \"Say 'Hi' now\" 100,100")
}

@Test func theListUsesTheSessionsCoordinates() throws {
    let norm = CoordinateMapper(geometry: halfMapper.geometry, pictureSize: halfMapper.pictureSize, space: .norm1000)
    let s = snapshot([ScreenElement(id: ElementID(1), role: .tab, label: "General", frame: around(720, 450))])
    #expect(try #require(ElementListText.render(s, mapper: norm)).hasSuffix("\ntab \"General\" 500,500"))
    // Any mapping: the caller's function decides what is on the picture.
    let custom = ElementListText.render(s) { p in p.x > 1000 ? nil : ActionPoint(Int(p.x), Int(p.y)) }
    #expect(custom?.hasSuffix("\ntab \"General\" 720,450") == true)
    #expect(ElementListText.render(s) { _ in nil } == nil)
}

@Test func pictureCoordinatesStayOnThePicture() {
    let second = CoordinateMapper(geometry: DisplayGeometry(displayID: 2, frame: CGRect(x: -1440, y: 0, width: 1440, height: 900), scale: 2),
                                  pictureSize: CGSize(width: 720, height: 450))
    #expect(ElementListText.pictureCoordinates(CGPoint(x: -720, y: 450), second) == ActionPoint(360, 225))
    #expect(ElementListText.pictureCoordinates(CGPoint(x: 10, y: 450), second) == nil, "on another display")
    #expect(ElementListText.pictureCoordinates(CGPoint(x: -1, y: 899.9), second) == nil, "rounds onto the far edge, which is not a pixel")
    #expect(ElementListText.pictureCoordinates(CGPoint(x: -1440, y: 0), second) == ActionPoint(0, 0))
}

// MARK: - Ids only where a label cannot name the element

private func element(_ n: Int, _ label: String, role: ElementRole = .button, x: CGFloat = 200, y: CGFloat = 200, enabled: Bool = true) -> ScreenElement {
    ScreenElement(id: ElementID(n), role: role, label: label, frame: around(x, y), enabled: enabled)
}

@Test func anIdIsShownOnlyWhereTheLabelCannotNameTheElement() throws {
    let forty = String(repeating: "a", count: 40), fortyOne = String(repeating: "b", count: 41)
    let s = snapshot([
        element(1, "All Clear", x: 100, y: 100),
        element(2, "", x: 200, y: 100),
        element(3, "Edit", role: .link, x: 300, y: 100),
        element(4, forty, role: .field, x: 400, y: 100),
        element(5, fortyOne, role: .row, x: 500, y: 100),
        element(6, " edit ", role: .link, x: 600, y: 100),
        element(7, "   ", x: 700, y: 100),
        element(8, "Delete", x: 800, y: 100, enabled: false),
    ])
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text == """
        Elements in Calculator (click by label, e.g. click "All Clear"):
        button "All Clear" 50,50
        e2 button "" 100,50
        e3 link "Edit" 150,50
        field "\(forty)" 200,50
        e5 row "\(fortyOne)" 250,50
        e6 link " edit " 300,50
        e7 button "   " 350,50
        button "Delete" 400,50 disabled
        """)
    #expect(ElementListText.idsShown(s.elements) == Set([2, 3, 5, 6, 7].map(ElementID.init)))
}

@Test func theExampleIsTheFirstLineWithoutAnId() throws {
    let s = snapshot([element(1, "", x: 100, y: 100), element(2, "OK", x: 200, y: 100), element(3, "Cancel", x: 300, y: 100)])
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text.hasPrefix("Elements in Calculator (click by label, e.g. click \"OK\"):\ne1 button \"\" 50,50\nbutton \"OK\" 100,50\n"))
}

@Test func aListWhereEveryLineHasAnIdKeepsTheIdExample() throws {
    let s = snapshot([element(1, "Edit", role: .link, x: 100, y: 100), element(2, "EDIT", role: .link, x: 200, y: 100), element(3, "", x: 300, y: 100)])
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text == """
        Elements in Calculator (click by id, e.g. click e1):
        e1 link "Edit" 50,50
        e2 link "EDIT" 100,50
        e3 button "" 150,50
        """)
}

/// Only listed elements count: one off the picture neither shares a label nor gets a line.
@Test func anElementOffThePictureSharesNoLabel() throws {
    let s = snapshot([element(1, "Save", x: 200, y: 200), element(2, "Save", x: 200, y: 2000)])
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text == "Elements in Calculator (click by label, e.g. click \"Save\"):\nbutton \"Save\" 100,100")
}

@Test func labelsCompareTrimmedCollapsedWithoutCaseAndWithEitherEllipsis() {
    let same: [(String, String)] = [("All Clear", "all clear"), ("  All   Clear ", "All Clear"), ("All\tClear", "all clear"), ("All\nClear", "All Clear"),
                                    ("More…", "More..."), ("More …", "more ..."), ("Say \"Hi\"", "Say 'Hi'"), ("É", "é"), ("e\u{301}", "é")]
    for (a, b) in same { #expect(ElementLabel.key(a) == ElementLabel.key(b), "\(a) / \(b)") }
    let different: [(String, String)] = [("6", "5"), ("Save", "Save As"), ("Save", "Sav"), ("More…", "More.."), ("All Clear", "AllClear"), ("1", "1.")]
    for (a, b) in different { #expect(ElementLabel.key(a) != ElementLabel.key(b), "\(a) / \(b)") }
    #expect(ElementLabel.key("   ").isEmpty && ElementLabel.key("").isEmpty)
}

@Test func labelsInReceiptsAreQuotedOnOneLine() {
    #expect(ElementListText.quoted("6") == "\"6\"")
    #expect(ElementListText.quoted("Say \"Hi\"\nnow") == "\"Say 'Hi' now\"")
    let long = String(repeating: "x", count: 100)
    #expect(ElementListText.quoted(long) == "\"" + String(repeating: "x", count: 59) + "…\"")
}

// MARK: - Which element a click names

/// Calculator's keys as listed: "6" and "2" unique, "Edit" twice, one key with no label.
private let pad = [element(1, "6", x: 100, y: 100), element(2, "2", x: 200, y: 100), element(3, "Edit", role: .link, x: 300, y: 100),
                   element(4, "edit", role: .link, x: 400, y: 100), element(5, "", x: 500, y: 100), element(6, "More…", x: 600, y: 100)]

@Test func aLabelPicksTheOneElementThatHasIt() {
    #expect(ElementListText.pick(.label("6"), in: pad) == .element(ElementID(1), labelChecked: true, instead: nil))
    #expect(ElementListText.pick(.label("  6 "), in: pad) == .element(ElementID(1), labelChecked: true, instead: nil))
    #expect(ElementListText.pick(.label("more..."), in: pad) == .element(ElementID(6), labelChecked: true, instead: nil))
    #expect(ElementListText.pick(.label("MORE…"), in: pad) == .element(ElementID(6), labelChecked: true, instead: nil))
}

@Test func aLabelNoElementHasIsNoPick() {
    #expect(ElementListText.pick(.label("9"), in: pad) == .noSuchLabel("9"))
    #expect(ElementListText.pick(.label("6."), in: pad) == .noSuchLabel("6."), "no prefix or fuzzy match")
    #expect(ElementListText.pick(.label("Mor"), in: pad) == .noSuchLabel("Mor"))
    #expect(ElementListText.pick(.label("6"), in: []) == .noSuchLabel("6"))
}

@Test func aSharedLabelNamesItsIds() {
    #expect(ElementListText.pick(.label("Edit"), in: pad) == .sharedLabel("Edit", [ElementID(3), ElementID(4)]))
}

@Test func anIdWithItsOwnLabelIsLabelChecked() {
    #expect(ElementListText.pick(.idAndLabel(ElementID(1), "6"), in: pad) == .element(ElementID(1), labelChecked: true, instead: nil))
    #expect(ElementListText.pick(.idAndLabel(ElementID(3), "EDIT"), in: pad) == .element(ElementID(3), labelChecked: true, instead: nil),
            "a shared label checks the id it was written with")
}

@Test func anIdWithAnotherElementsUniqueLabelClicksThatElement() {
    #expect(ElementListText.pick(.idAndLabel(ElementID(2), "6"), in: pad) == .element(ElementID(1), labelChecked: true, instead: ElementID(2)))
    #expect(ElementListText.pick(.idAndLabel(ElementID(99), "6"), in: pad) == .element(ElementID(1), labelChecked: true, instead: ElementID(99)))
}

@Test func anIdWithALabelThatNamesNoOneElementIsNoPick() {
    #expect(ElementListText.pick(.idAndLabel(ElementID(2), "9"), in: pad) == .noSuchLabel("9"))
    #expect(ElementListText.pick(.idAndLabel(ElementID(1), "Edit"), in: pad) == .sharedLabel("Edit", [ElementID(3), ElementID(4)]))
}

@Test func aBareIdMustBeOneTheListShowed() {
    #expect(ElementListText.pick(.id(ElementID(5)), in: pad) == .element(ElementID(5), labelChecked: false, instead: nil), "no label: its id is shown")
    #expect(ElementListText.pick(.id(ElementID(3)), in: pad) == .element(ElementID(3), labelChecked: false, instead: nil), "a shared label: shown")
    #expect(ElementListText.pick(.id(ElementID(1)), in: pad) == .idNotShown(ElementID(1)), "\"6\" is unique: its line has no id")
    #expect(ElementListText.pick(.id(ElementID(9)), in: pad) == .notListed(ElementID(9)))
    #expect(ElementListText.pick(.id(ElementID(1)), in: []) == .notListed(ElementID(1)))
}

/// A disabled element is picked like any other: the click by id finds it disabled.
@Test func aDisabledElementIsPicked() {
    let list = [element(1, "Delete", enabled: false), element(2, "Save")]
    #expect(ElementListText.pick(.label("Delete"), in: list) == .element(ElementID(1), labelChecked: true, instead: nil))
}
