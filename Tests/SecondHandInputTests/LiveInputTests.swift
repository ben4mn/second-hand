import AppKit
import ApplicationServices
import Foundation
import Testing
import SecondHandCore
@testable import SecondHandInput

// LIVE tests: they post real input, open a window and create an event tap.
// They run ONLY with SH_LIVE_INPUT=1, and only in the test VM, never on a desktop
// someone is using:
//
//     SH_LIVE_INPUT=1 swift test --filter LiveInput
//
// The test runner needs Accessibility and Input Monitoring in the VM.

let liveInputEnabled = ProcessInfo.processInfo.environment["SH_LIVE_INPUT"] == "1"

@MainActor
final class LiveTarget: NSObject {
    final class DragView: NSView {
        var downAt: NSPoint?
        var upAt: NSPoint?
        var dragged = 0
        var scrolledY: CGFloat = 0
        override func mouseDown(with e: NSEvent) { downAt = e.locationInWindow; dragged = 0 }
        override func mouseDragged(with e: NSEvent) { dragged += 1 }
        override func mouseUp(with e: NSEvent) { upAt = e.locationInWindow }
        override func scrollWheel(with e: NSEvent) { scrolledY += e.scrollingDeltaY }
        override func draw(_ r: NSRect) { NSColor.systemTeal.setFill(); r.fill() }
    }

    let window: NSWindow
    let field = NSTextField(frame: NSRect(x: 20, y: 270, width: 320, height: 24))
    let button = NSButton(frame: NSRect(x: 20, y: 220, width: 160, height: 32))
    let dragView = DragView(frame: NSRect(x: 20, y: 20, width: 440, height: 180))
    var clicks = 0

    override init() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        window = NSWindow(contentRect: NSRect(x: 240, y: 240, width: 480, height: 320), styleMask: [.titled],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Second Hand live input test"
        button.title = "Clicked 0"
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(tapped)
        for v in [field, button, dragView] as [NSView] { window.contentView?.addSubview(v) }
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        pump(0.5)
    }

    @objc func tapped() {
        clicks += 1
        button.title = "Clicked \(clicks)"
    }

    func close() { window.orderOut(nil) }

    /// Global CG point (top-left origin) of a point in a view.
    func global(_ view: NSView, _ local: NSPoint) -> CGPoint {
        let s = window.convertPoint(toScreen: view.convert(local, to: nil))
        return CGPoint(x: s.x, y: NSScreen.screens[0].frame.height - s.y)
    }

    func center(_ view: NSView) -> CGPoint { global(view, NSPoint(x: view.bounds.midX, y: view.bounds.midY)) }
}

@MainActor
func pump(_ seconds: Double) {
    let end = Date(timeIntervalSinceNow: seconds)
    while Date() < end {
        if let e = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.005), inMode: .default, dequeue: true) {
            NSApp.sendEvent(e)
        }
    }
}

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T?
    var value: T? { lock.withLock { v } }
    func set(_ x: T) { lock.withLock { v = x } }
}

/// The main display, 1:1 (picture pixels = points).
@MainActor
func liveMapper() -> CoordinateMapper {
    let id = CGMainDisplayID()
    let frame = CGDisplayBounds(id)
    return CoordinateMapper(geometry: DisplayGeometry(displayID: id, frame: frame, scale: NSScreen.main?.backingScaleFactor ?? 2),
                            pictureSize: frame.size)
}

func ap(_ p: CGPoint) -> ActionPoint { ActionPoint(Int(p.x.rounded()), Int(p.y.rounded())) }

/// Runs a command while pumping the main run loop so the window gets its events.
@MainActor
func live(_ executor: InputExecutor, _ c: Command, seq: Int = 1) async -> Receipt {
    let box = Box<Receipt>()
    let mapper = liveMapper()
    Task.detached { box.set(await executor.execute(parsed(c, seq: seq), mapper: mapper)) }
    while box.value == nil {
        pump(0.01)
        await Task.yield()
    }
    pump(0.15)
    return box.value!
}

@MainActor
func focusedAXValue() -> String? {
    let app = AXUIElementCreateApplication(getpid())
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
          let el = focused else { return nil }
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el as! AXUIElement, kAXValueAttribute as CFString, &value) == .success else { return nil }
    return value as? String
}

@MainActor
func axTitle(at p: CGPoint) -> String? {
    var el: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &v) == .success else { return nil }
    return v as? String
}

/// Posts an untagged event, as if the user did it.
func postAsUser(_ e: CGEvent?) {
    guard let e else { return }
    e.setIntegerValueField(.eventSourceUserData, value: 0)
    e.post(tap: .cghidEventTap)
}

@MainActor
@Suite(.serialized, .enabled(if: liveInputEnabled, "set SH_LIVE_INPUT=1 (test VM only)"))
struct LiveInputTests {
    @Test func clickTypeAndChords() async throws {
        let target = LiveTarget()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        #expect(await live(executor, .click(at: ap(target.center(target.field)), button: .left, count: 1)).outcome == .ok)
        let text = "Hello, wörld 👋 e\u{301} 日本"
        #expect(await live(executor, .type(text)).outcome == .ok)
        #expect(focusedAXValue() == text)
        #expect(await live(executor, .key([KeyChord(.cmd, .character("a"))])).outcome == .ok)
        #expect(await live(executor, .type("replaced")).outcome == .ok)
        #expect(focusedAXValue() == "replaced")
        #expect(await live(executor, .typeDelta("+delta")).outcome == .ok)
        #expect(focusedAXValue() == "replaced+delta")
        #expect(await executor.held.isEmpty)
        await executor.shutdown()
    }

    @Test func doubleClickButtonAndContext() async throws {
        let target = LiveTarget()
        defer { target.close() }
        let ctx = AXContextProvider()
        let executor = try await InputExecutor.live(contextProvider: ctx)
        let p = target.center(target.button)
        #expect(await live(executor, .click(at: ap(p), button: .left, count: 2)).outcome == .ok)
        #expect(target.clicks == 2)
        #expect(axTitle(at: p) == "Clicked 2")
        let c = await ctx.context(at: p)
        #expect(c.targetAXRole == "AXButton")
        #expect(c.targetAXTitle == "Clicked 2")
        await executor.shutdown()
    }

    @Test func dragAndScroll() async throws {
        let target = LiveTarget()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        let v = target.dragView
        let a = target.global(v, NSPoint(x: 40, y: 40)), b = target.global(v, NSPoint(x: 400, y: 140))
        #expect(await live(executor, .drag(from: ap(a), to: ap(b))).outcome == .ok)
        #expect(v.dragged >= MotionProfile().minSteps)
        let down = try #require(v.downAt), up = try #require(v.upAt)
        #expect(abs(up.x - down.x - 360) <= 2)
        #expect(abs(up.y - down.y - 100) <= 2)
        #expect(await live(executor, .scroll(dy: 3, dx: 0, at: ap(target.center(v)))).outcome == .ok)
        #expect(v.scrolledY != 0)
        await executor.shutdown()
    }

    @Test func userMouseInterruptsAndDoubleEscapeStops() async throws {
        let target = LiveTarget()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        var stream = executor.userInterrupts.makeAsyncIterator()
        let userSource = CGEventSource(stateID: .hidSystemState)
        let box = Box<Receipt>()
        let mapper = liveMapper()
        Task.detached {
            box.set(await executor.execute(parsed(.move(to: ActionPoint(1200, 700), speed: .smooth)), mapper: mapper))
        }
        pump(0.05)
        postAsUser(CGEvent(mouseEventSource: userSource, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 20, y: 20), mouseButton: .left))
        while box.value == nil { pump(0.01); await Task.yield() }
        #expect(box.value?.outcome == .interrupted)
        #expect(await stream.next()?.kind == .mouse)
        // Still interrupted until handled.
        #expect(await live(executor, .move(to: ActionPoint(5, 5), speed: .instant)).outcome == .interrupted)
        await executor.abortAll(reason: "test")

        for _ in 0..<2 {
            postAsUser(CGEvent(keyboardEventSource: userSource, virtualKey: KeyCodes.escape, keyDown: true))
            postAsUser(CGEvent(keyboardEventSource: userSource, virtualKey: KeyCodes.escape, keyDown: false))
            pump(0.3)
        }
        #expect(await stream.next()?.kind == .doubleEscape)
        await executor.shutdown()
    }

    @Test func overlayIsClickThrough() async throws {
        let target = LiveTarget()
        defer { target.close() }
        let overlay = ScreenOverlay()
        let executor = try await InputExecutor.live()
        let p = target.center(target.button)
        let mapper = liveMapper()
        _ = await overlay.draw(parsed(.box(ActionRect(x: Int(p.x) - 60, y: Int(p.y) - 30, width: 120, height: 60))), mapper: mapper)
        await overlay.showIntent(parsed(.click(at: ap(p), button: .left, count: 1)), mapper: mapper)
        pump(0.2)
        #expect(await live(executor, .click(at: ap(p), button: .left, count: 1)).outcome == .ok)
        #expect(target.clicks == 1)
        await overlay.clear()
        await executor.shutdown()
    }
}
