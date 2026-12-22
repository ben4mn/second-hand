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
        Elements in Calculator (click by id, e.g. click e1):
        e1 button "All Clear" 477,472
        e2 button "4" 477,551
        """)
}

@Test func truncatedListsSayMoreExist() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .link, label: "Home", frame: around(100, 100))], truncated: true)
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text.hasSuffix("\ne1 link \"Home\" 50,50\nMore elements exist; use coordinates for them."))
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
        Elements in Calculator (click by id, e.g. click e2):
        e2 field "(empty)" 150,100
        """, "ids keep their snapshot numbers; the example names a listed one")
    #expect(ElementListText.render(snapshot([s.elements[0]]), mapper: halfMapper) == nil, "nothing left to list")
    #expect(ElementListText.render(snapshot([]), mapper: halfMapper) == nil)
}

@Test func disabledElementsSaySo() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .button, label: "Save", frame: around(200, 200), enabled: false),
                      ScreenElement(id: ElementID(2), role: .popup, label: "Medium", frame: around(400, 200))])
    let lines = try #require(ElementListText.render(s, mapper: halfMapper)).split(separator: "\n")
    #expect(lines[1] == "e1 button \"Save\" 100,100 disabled")
    #expect(lines[2] == "e2 popup \"Medium\" 200,100")
}

@Test func labelsStayOnOneQuotedLine() throws {
    let s = snapshot([ScreenElement(id: ElementID(1), role: .button, label: "Say \"Hi\"\nnow", frame: around(200, 200))], app: "My \"App\"")
    let text = try #require(ElementListText.render(s, mapper: halfMapper))
    #expect(text == "Elements in My 'App' (click by id, e.g. click e1):\ne1 button \"Say 'Hi' now\" 100,100")
}

@Test func theListUsesTheSessionsCoordinates() throws {
    let norm = CoordinateMapper(geometry: halfMapper.geometry, pictureSize: halfMapper.pictureSize, space: .norm1000)
    let s = snapshot([ScreenElement(id: ElementID(1), role: .tab, label: "General", frame: around(720, 450))])
    #expect(try #require(ElementListText.render(s, mapper: norm)).hasSuffix("e1 tab \"General\" 500,500"))
    // Any mapping: the caller's function decides what is on the picture.
    let custom = ElementListText.render(s) { p in p.x > 1000 ? nil : ActionPoint(Int(p.x), Int(p.y)) }
    #expect(custom?.hasSuffix("e1 tab \"General\" 720,450") == true)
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
