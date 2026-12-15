import AppKit
import CoreGraphics
import QuartzCore
import Testing
import SecondHandCore
@testable import SecondHandInput

struct FakeAX: AXBackend {
    var bundle: String? = "com.example.app"
    var info: AXElementInfo?
    func frontmostBundleID() -> String? { bundle }
    func element(at point: CGPoint) -> AXElementInfo? { info }
}

@Suite struct ContextProviderTests {
    @Test func fillsAndTrims() async {
        let info = AXElementInfo(role: "AXButton", subrole: nil, title: "  Send \n  now  ", description: "\t", value: "x")
        let p = AXContextProvider(backend: FakeAX(info: info))
        let c = await p.context(at: CGPoint(x: 1, y: 2))
        #expect(c.frontmostBundleID == "com.example.app")
        #expect(c.targetAXRole == "AXButton")
        #expect(c.targetAXTitle == "Send now")
        #expect(c.targetAXDescription == nil)
        #expect(c.targetAXValue == "x")
        #expect(!c.targetIsSecureTextField)
    }

    @Test func secureFieldsHideTheirValue() async {
        for info in [AXElementInfo(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2"),
                     AXElementInfo(role: "AXSecureTextField", value: "hunter2")] {
            let c = await AXContextProvider(backend: FakeAX(info: info)).context(at: .zero)
            #expect(c.targetIsSecureTextField)
            #expect(c.targetAXValue == nil)
        }
    }

    @Test func noPointOrNoElement() async {
        let withInfo = AXContextProvider(backend: FakeAX(info: AXElementInfo(role: "AXButton")))
        #expect(await withInfo.context(at: nil) == ActionContext(frontmostBundleID: "com.example.app"))
        let without = AXContextProvider(backend: FakeAX(bundle: nil, info: nil))
        #expect(await without.context(at: .zero) == ActionContext())
    }

    @Test func capsLongText() {
        let p = AXContextProvider(backend: FakeAX(), maxLength: 10)
        #expect(p.clean(String(repeating: "a", count: 50)) == "aaaaaaaaa…")
        #expect(p.clean("short") == "short")
        #expect(p.clean(nil) == nil)
        #expect(p.clean("   ") == nil)
    }

    @Test func systemBackendIsReadOnlyAndSafe() async {
        // Reads only; without Accessibility trust it simply finds nothing.
        let p = AXContextProvider()
        _ = await p.context(at: CGPoint(x: -100_000, y: -100_000))
        _ = SystemAXBackend().frontmostBundleID()
    }
}

@MainActor
@Suite struct OverlayTests {
    static let main = OverlayDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2)
    static let left = OverlayDisplay(id: 2, frame: CGRect(x: -1920, y: -200, width: 1920, height: 1080), scale: 1)

    func controller(cursor: Bool = true) -> OverlayController {
        OverlayController(showsAgentCursor: cursor, windowsEnabled: false, displays: { [Self.main, Self.left] })
    }

    @Test func marksFromCommands() {
        let g = DisplayGeometry(displayID: 1, frame: Self.main.frame, scale: 2)
        let m = CoordinateMapper(geometry: g, pictureSize: CGSize(width: 756, height: 491))
        #expect(OverlayMark.from(.point(ActionPoint(10, 10), label: "here"), mapper: m) == .point(CGPoint(x: 20, y: 20), label: "here"))
        #expect(OverlayMark.from(.circle(center: ActionPoint(100, 100), radius: 10), mapper: m) == .circle(center: CGPoint(x: 200, y: 200), radius: 20))
        #expect(OverlayMark.from(.arrow(from: ActionPoint(0, 0), to: ActionPoint(5, 5)), mapper: m) == .arrow(from: .zero, to: CGPoint(x: 10, y: 10)))
        #expect(OverlayMark.from(.box(ActionRect(x: 1, y: 2, width: 3, height: 4)), mapper: m) == .box(CGRect(x: 2, y: 4, width: 6, height: 8)))
        #expect(OverlayMark.from(.label(ActionPoint(1, 1), text: "hi"), mapper: m) == .label(CGPoint(x: 2, y: 2), text: "hi"))
        #expect(OverlayMark.from(.clear, mapper: m) == nil)
        #expect(OverlayMark.from(.click(at: nil, button: .left, count: 1), mapper: m) == nil)
    }

    @Test func boundsCoverTheShape() {
        let marks: [OverlayMark] = [.point(CGPoint(x: 5, y: 5), label: nil), .point(.zero, label: "x"),
                                    .circle(center: CGPoint(x: 50, y: 50), radius: 10), .arrow(from: .zero, to: CGPoint(x: 100, y: 0)),
                                    .box(CGRect(x: 0, y: 0, width: 10, height: 10)), .label(.zero, text: "x")]
        for m in marks { #expect(!m.bounds.isEmpty) }
        #expect(OverlayMark.circle(center: CGPoint(x: 50, y: 50), radius: 10).bounds.contains(CGRect(x: 40, y: 40, width: 20, height: 20)))
    }

    @Test func routesMarksToDisplays() {
        let c = controller()
        #expect(c.canvases.count == 2)
        c.draw(.point(CGPoint(x: -100, y: 100), label: nil)) // left display only
        #expect(c.canvases[2]!.markCount == 1)
        #expect(c.canvases[1]!.markCount == 0)
        c.draw(.box(CGRect(x: -50, y: 10, width: 100, height: 100))) // straddles both
        #expect(c.canvases[2]!.markCount == 2)
        #expect(c.canvases[1]!.markCount == 1)
        c.draw(.label(CGPoint(x: 10, y: 10), text: "Save"))
        c.draw(.point(CGPoint(x: 30, y: 30), label: "here"))
        c.draw(.circle(center: CGPoint(x: 300, y: 300), radius: 40))
        c.draw(.arrow(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 400, y: 300)))
        #expect(c.canvases[1]!.markCount == 1 + 1 + 2 + 1 + 1)
        c.clear()
        #expect(c.canvases.values.allSatisfy { $0.isEmpty })
        #expect(c.panel(for: 1) == nil) // headless: no windows
    }

    @Test func localCoordinatesUseDisplayOrigin() {
        let canvas = OverlayCanvas(display: Self.left, style: OverlayStyle())
        #expect(Self.left.local(CGPoint(x: -1920, y: -200)) == .zero)
        #expect(Self.left.local(CGRect(x: -1900, y: -100, width: 5, height: 5)) == CGRect(x: 20, y: 100, width: 5, height: 5))
        let layers = canvas.layers(for: .box(CGRect(x: -1900, y: -100, width: 50, height: 40)))
        let shape = layers.first as? CAShapeLayer
        #expect(shape?.path?.boundingBox == CGRect(x: 20, y: 100, width: 50, height: 40))
        #expect(canvas.root.isGeometryFlipped)
        #expect(canvas.root.bounds.size == Self.left.frame.size)
        let label = canvas.layers(for: .label(CGPoint(x: -1910, y: -190), text: "Hello"))
        #expect(label.count == 1)
        #expect(label[0].frame.origin == CGPoint(x: 10, y: 10))
        #expect((label[0].sublayers?.first as? CATextLayer)?.string as? String == "Hello")
        #expect(canvas.layers(for: .point(CGPoint(x: -1000, y: 0), label: "p")).count == 2)
    }

    @Test func intentMovesCursorAndPulses() {
        let c = controller()
        c.intent(at: CGPoint(x: 100, y: 100), pulse: true)
        let main = c.canvases[1]!
        #expect(main.cursorPosition == CGPoint(x: 100, y: 100))
        #expect(main.effectCount == 1)
        #expect(!main.isEmpty)
        // Moving to the other display moves the cursor there.
        c.intent(at: CGPoint(x: -10, y: 10), pulse: false)
        #expect(main.cursorPosition == nil)
        #expect(c.canvases[2]!.cursorPosition == CGPoint(x: 1910, y: 210))
        // Off every display: nearest display.
        #expect(c.canvas(containing: CGPoint(x: 99_999, y: 10))?.display.id == 1)
        c.clear()
        #expect(c.canvases.values.allSatisfy { $0.isEmpty })
        let noCursor = controller(cursor: false)
        noCursor.intent(at: CGPoint(x: 5, y: 5), pulse: false)
        #expect(noCursor.canvases[1]!.cursorPosition == nil)
        noCursor.canvases[1]!.hideCursor()
    }

    @Test func rebuildResetsCanvases() {
        let c = controller()
        c.draw(.point(.zero, label: nil))
        c.rebuild()
        #expect(c.canvases.values.allSatisfy { $0.isEmpty })
    }

    @Test func arrowGeometry() {
        let (l, r) = OverlayGeometry.arrowHead(from: .zero, to: CGPoint(x: 100, y: 0), length: 16, angle: .pi / 7)
        #expect(abs(l.x - (100 - 16 * cos(.pi / 7))) < 1e-9)
        #expect(abs(r.x - l.x) < 1e-9)
        #expect(abs(abs(l.y) - 16 * sin(.pi / 7)) < 1e-9)
        #expect(abs(l.y + r.y) < 1e-9)
        let path = OverlayGeometry.arrowPath(from: .zero, to: CGPoint(x: 100, y: 0), headLength: 16, headAngle: .pi / 7)
        #expect(path.boundingBox.maxX == 100)
        let dot = OverlayGeometry.arrowPath(from: .zero, to: .zero, headLength: 16, headAngle: .pi / 7)
        #expect(dot.boundingBox.width == 0)
        let cursor = OverlayGeometry.cursorPath(tip: CGPoint(x: 10, y: 10))
        #expect(cursor.boundingBox.origin == CGPoint(x: 10, y: 10))
    }

    @Test func colors() {
        let c = OverlayColor(1, 0, 0, 0.5)
        #expect(c.cgColor.alpha == 0.5)
    }

    @Test func screenOverlayRenderer() async {
        let overlay = ScreenOverlay(controller: controller())
        let ok = await overlay.draw(parsed(.box(ActionRect(x: 0, y: 0, width: 10, height: 10))), mapper: plainMapper)
        #expect(ok.outcome == .ok)
        let bad = await overlay.draw(parsed(.click(at: nil, button: .left, count: 1)), mapper: plainMapper)
        #expect(bad.outcome == .failed(reason: "unsupported: not an overlay command"))
        #expect(await overlay.draw(parsed(.clear), mapper: plainMapper).outcome == .ok)
        await overlay.showIntent(parsed(.click(at: ActionPoint(5, 5), button: .left, count: 1)), mapper: plainMapper)
        await overlay.showIntent(parsed(.type("x")), mapper: plainMapper)
        await overlay.clear()
    }

    @Test func intentPoints() {
        let m = plainMapper
        #expect(ScreenOverlay.intent(for: .click(at: ActionPoint(1, 2), button: .left, count: 1), mapper: m)! == (CGPoint(x: 1, y: 2), true))
        #expect(ScreenOverlay.intent(for: .move(to: ActionPoint(3, 4), speed: nil), mapper: m)! == (CGPoint(x: 3, y: 4), false))
        #expect(ScreenOverlay.intent(for: .drag(from: ActionPoint(5, 6), to: ActionPoint(0, 0)), mapper: m)! == (CGPoint(x: 5, y: 6), true))
        #expect(ScreenOverlay.intent(for: .scroll(dy: 1, dx: 0, at: ActionPoint(7, 8)), mapper: m)! == (CGPoint(x: 7, y: 8), false))
        #expect(ScreenOverlay.intent(for: .click(at: nil, button: .left, count: 1), mapper: m) == nil)
        #expect(ScreenOverlay.intent(for: .scroll(dy: 1, dx: 0, at: nil), mapper: m) == nil)
    }

    @Test func panelIsClickThroughAndUncapturable() {
        _ = NSApplication.shared
        // Created but never ordered on screen.
        let panel = OverlayController.makeOverlayPanel(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        #expect(panel.ignoresMouseEvents)
        #expect(panel.sharingType == .none)
        #expect(panel.level == .screenSaver)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(!panel.isOpaque)
        #expect(!panel.hasShadow)
        #expect(!panel.isVisible)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
    }

    @Test func systemDisplaysReadOnly() {
        for d in OverlayController.systemDisplays() {
            #expect(d.frame.width > 0 && d.scale >= 1)
        }
    }
}
