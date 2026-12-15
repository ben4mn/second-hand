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
//     scripts/vm/run-e2e.sh --live-tests --suite input
//
// The test runner needs Accessibility and Input Monitoring in the VM (run-e2e.sh
// grants them to sshd-keygen-wrapper, which TCC holds responsible for it).

let liveInputEnabled = ProcessInfo.processInfo.environment["SH_LIVE_INPUT"] == "1"

@MainActor
final class LiveTarget: NSObject {
    /// Records what AppKit delivered: presses with their click counts, the drag path, ups.
    final class DragView: NSView {
        var downAt: NSPoint?
        var upAt: NSPoint?
        var dragPath: [NSPoint] = []
        var downClickCounts: [Int] = []
        override func mouseDown(with e: NSEvent) {
            downAt = e.locationInWindow
            dragPath = []
            downClickCounts.append(e.clickCount)
        }
        override func mouseDragged(with e: NSEvent) { dragPath.append(e.locationInWindow) }
        override func mouseUp(with e: NSEvent) { upAt = e.locationInWindow }
        override func draw(_ r: NSRect) { NSColor.systemTeal.setFill(); r.fill() }
    }

    /// A tall flipped document: its visible origin.y grows as content below is revealed.
    final class TallDocument: NSView {
        override var isFlipped: Bool { true }
        override func draw(_ r: NSRect) {
            for y in stride(from: 0, to: Int(bounds.height), by: 40) {
                (y / 40 % 2 == 0 ? NSColor.systemYellow : NSColor.systemOrange).setFill()
                NSRect(x: 0, y: CGFloat(y), width: bounds.width, height: 40).fill()
            }
        }
    }

    /// Records every scroll event it is shown before scrolling.
    final class RecordingScrollView: NSScrollView {
        var events: [(dy: CGFloat, precise: Bool, inverted: Bool)] = []
        override func scrollWheel(with e: NSEvent) {
            events.append((e.scrollingDeltaY, e.hasPreciseScrollingDeltas, e.isDirectionInvertedFromDevice))
            super.scrollWheel(with: e)
        }
    }

    let window: NSWindow
    let field = NSTextField(frame: NSRect(x: 20, y: 400, width: 320, height: 24))
    let button = NSButton(frame: NSRect(x: 20, y: 355, width: 160, height: 32))
    let dragView = DragView(frame: NSRect(x: 20, y: 20, width: 300, height: 300))
    let scrollView = RecordingScrollView(frame: NSRect(x: 340, y: 20, width: 200, height: 300))
    let document = TallDocument(frame: NSRect(x: 0, y: 0, width: 200, height: 3000))
    var clicks = 0
    /// Every mouse down/up AppKit hands this app: (type, clickCount, ms since open).
    var mouseLog: [String] = []
    private var monitor: Any?
    private let opened = Date()

    static func open() async -> LiveTarget {
        await runAppKit()
        return LiveTarget()
    }

    private override init() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 160, width: 560, height: 440), styleMask: [.titled],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Second Hand live input test"
        window.isReleasedWhenClosed = false
        button.title = "Clicked 0"
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(tapped)
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.verticalScrollElasticity = .none
        document.scroll(.zero)
        for v in [field, button, dragView, scrollView] as [NSView] { window.contentView?.addSubview(v) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.mouseLog.append("\(e.type == .leftMouseDown ? "down" : "up")#\(e.clickCount)@\(Int(Date().timeIntervalSince(self.opened) * 1000))")
            }
            return e
        }
        pump(0.5)
    }

    @objc func tapped() {
        clicks += 1
        button.title = "Clicked \(clicks)"
    }

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        window.orderOut(nil)
    }

    /// Global CG point (top-left origin) of a point in a view.
    func global(_ view: NSView, _ local: NSPoint) -> CGPoint {
        let s = window.convertPoint(toScreen: view.convert(local, to: nil))
        return CGPoint(x: s.x, y: NSScreen.screens[0].frame.height - s.y)
    }

    func center(_ view: NSView) -> CGPoint { global(view, NSPoint(x: view.bounds.midX, y: view.bounds.midY)) }

    /// How far the document has scrolled down (flipped: content below revealed).
    var scrolledDown: CGFloat { scrollView.contentView.bounds.origin.y }
}

/// Pumps AppKit events for `seconds`.
@MainActor
func pump(_ seconds: Double) {
    let end = Date(timeIntervalSinceNow: seconds)
    while Date() < end {
        if let e = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.005), inMode: .default, dequeue: true) {
            NSApp.sendEvent(e)
        }
    }
}

/// Puts the main thread inside `NSApp.run()` for the rest of the process.
///
/// The test runner's main thread sits in a plain `CFRunLoopRun` (Swift
/// concurrency's async main) and calls `exit(0)` as soon as that returns. AppKit
/// stops the main run loop whenever it wants a wake-up (HIToolbox's event thread
/// on window-server messages, tracking-area events posted at start), which
/// `NSApp.run` shrugs off but a plain `CFRunLoopRun` does not: the runner then
/// exits 0 in the middle of a test, reporting nothing. Running every later
/// main-actor job inside `NSApp.run` avoids it. It is started from a run-loop
/// block, not a main-queue block: the main queue does not drain re-entrantly, so
/// `NSApp.run` inside a main-queue block would starve every later main-actor job.
@MainActor
func runAppKit() async {
    let app = NSApplication.shared
    if app.isRunning { return }
    app.setActivationPolicy(.regular)
    // A standard Edit menu, so Cmd-A reaches selectAll: as in any real app.
    let main = NSMenu(), editItem = NSMenuItem(), edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = edit
    main.addItem(editItem)
    app.mainMenu = main
    let rl = CFRunLoopGetMain()
    CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { NSApp.run() } }
    CFRunLoopWakeUp(rl)
    while !NSApp.isRunning { await Task.yield() }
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

/// Posts an untagged event from the given (non-Second Hand) source, as if the user did it.
func postAsUser(_ e: CGEvent?) {
    guard let e else { return }
    #expect(e.getIntegerValueField(.eventSourceUserData) == 0)
    e.post(tap: .cghidEventTap)
}

/// On-screen windows front to back: (owner pid, layer, number, bounds).
func onScreenWindows() -> [(pid: Int32, layer: Int, number: Int, bounds: CGRect)] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.compactMap { w in
        guard let pid = w[kCGWindowOwnerPID as String] as? Int32, let layer = w[kCGWindowLayer as String] as? Int,
              let num = w[kCGWindowNumber as String] as? Int,
              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return nil }
        return (pid, layer, num, r)
    }
}

@MainActor
@Suite(.serialized, .enabled(if: liveInputEnabled, "set SH_LIVE_INPUT=1 (test VM only)"))
struct LiveInputTests {
    @Test func clickTypeAndChords() async throws {
        let target = await LiveTarget.open()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        let gen = executor.arbiter.generation
        #expect(await live(executor, .click(at: ap(target.center(target.field)), button: .left, count: 1)).outcome == .ok)
        // Latin-1, an emoji outside the BMP (a surrogate pair), a combining sequence, CJK.
        let text = "Hello, wörld 👋 e\u{301} 日本 🇺🇦"
        #expect(await live(executor, .type(text)).outcome == .ok)
        let typed = focusedAXValue()
        print("[live] typed scalars: \(typed.map { $0.unicodeScalars.map { String($0.value, radix: 16) } } ?? [])")
        #expect(typed == text)                         // canonical equivalence
        #expect(typed?.count == text.count)            // same grapheme clusters: no split surrogates
        #expect(await live(executor, .key([KeyChord(.cmd, .character("a"))])).outcome == .ok)
        #expect(await live(executor, .type("replaced")).outcome == .ok)
        #expect(focusedAXValue() == "replaced")
        #expect(await live(executor, .typeDelta("+delta")).outcome == .ok)
        #expect(focusedAXValue() == "replaced+delta")
        #expect(await executor.held.isEmpty)
        // The tap saw our own posts and called every one of them ours.
        let counts = try #require(await executor.tapCounts)
        print("[live] tap counts after click/type/chord: \(counts)")
        #expect(counts.ours >= 10)
        #expect(counts.user == 0)
        #expect(executor.arbiter.generation == gen)
        await executor.shutdown()
    }

    @Test func doubleClickCarriesClickState() async throws {
        let target = await LiveTarget.open()
        defer { target.close() }
        let ctx = AXContextProvider()
        let executor = try await InputExecutor.live(contextProvider: ctx)
        // A view: AppKit's own clickCount on each press must be 1 then 2.
        let v = target.dragView
        #expect(await live(executor, .click(at: ap(target.center(v)), button: .left, count: 2)).outcome == .ok)
        #expect(v.downClickCounts == [1, 2])
        // A button: both presses act, and AX reads the result.
        let p = target.center(target.button)
        target.mouseLog = []
        #expect(await live(executor, .click(at: ap(p), button: .left, count: 2)).outcome == .ok)
        print("[live] button double click, AppKit saw: \(target.mouseLog)")
        #expect(target.clicks == 2)
        #expect(axTitle(at: p) == "Clicked 2")
        let c = await ctx.context(at: p)
        #expect(c.targetAXRole == "AXButton")
        #expect(c.targetAXTitle == "Clicked 2")
        // A triple click on a fresh spot is 1, 2, 3.
        v.downClickCounts = []
        #expect(await live(executor, .click(at: ap(target.global(v, NSPoint(x: 60, y: 60))), button: .left, count: 3)).outcome == .ok)
        #expect(v.downClickCounts == [1, 2, 3])
        await executor.shutdown()
    }

    @Test func dragFollowsAStraightPath() async throws {
        let target = await LiveTarget.open()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        let v = target.dragView
        let a = NSPoint(x: 30, y: 40), b = NSPoint(x: 270, y: 250)
        #expect(await live(executor, .drag(from: ap(target.global(v, a)), to: ap(target.global(v, b)))).outcome == .ok)
        let down = try #require(v.downAt), up = try #require(v.upAt)
        let path = v.dragPath.map { v.convert($0, from: nil) }
        print("[live] drag: \(path.count) dragged events, down \(v.convert(down, from: nil)) up \(v.convert(up, from: nil))")
        #expect(path.count >= MotionProfile().minSteps)
        #expect(abs(up.x - down.x - (b.x - a.x)) <= 1.5)
        #expect(abs(up.y - down.y - (b.y - a.y)) <= 1.5)
        // Every dragged point lies on the segment (within a point of rounding), in order.
        let len = hypot(b.x - a.x, b.y - a.y)
        var lastT: CGFloat = -1
        for p in path {
            let cross = abs((b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)) / len
            let t = ((p.x - a.x) * (b.x - a.x) + (p.y - a.y) * (b.y - a.y)) / (len * len)
            #expect(cross <= 1.5, "dragged point \(p) is \(cross) pt off the line")
            #expect(t >= lastT - 0.01, "drag went backwards at \(p)")
            #expect(t >= -0.01 && t <= 1.01)
            lastT = t
        }
        #expect(abs(path.last.map { hypot($0.x - b.x, $0.y - b.y) } ?? 99) <= 1.5)
        await executor.shutdown()
    }

    @Test func scrollSignAndPixelUnits() async throws {
        let target = await LiveTarget.open()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        let at = ap(target.center(target.scrollView))
        let start = target.scrolledDown
        // Language: positive dy reveals content below. Default mode: 40 pt per notch.
        #expect(await live(executor, .scroll(dy: 3, dx: 0, at: at)).outcome == .ok)
        pump(0.2)
        let down = target.scrolledDown - start
        let events = target.scrollView.events
        print("[live] scroll +3: moved \(down) pt; events \(events)")
        #expect(down == 120)
        #expect(events.count == 3)
        #expect(events.allSatisfy { $0.precise })
        #expect(events.allSatisfy { $0.dy == -40 })
        // And back up by one notch.
        #expect(await live(executor, .scroll(dy: -1, dx: 0, at: at)).outcome == .ok)
        pump(0.2)
        #expect(target.scrolledDown - start == 80)
        await executor.shutdown()
    }

    @Test func userMouseInterruptsAndDoubleEscapeStops() async throws {
        let target = await LiveTarget.open()
        defer { target.close() }
        let executor = try await InputExecutor.live()
        var stream = executor.userInterrupts.makeAsyncIterator()
        // A separate source, as a real device would be: not ours, no tag.
        let userSource = CGEventSource(stateID: .hidSystemState)
        let box = Box<Receipt>()
        let mapper = liveMapper()
        let before = try #require(await executor.tapCounts)
        Task.detached {
            box.set(await executor.execute(parsed(.move(to: ActionPoint(1200, 700), speed: .smooth)), mapper: mapper))
        }
        pump(0.05)
        postAsUser(CGEvent(mouseEventSource: userSource, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 20, y: 20), mouseButton: .left))
        while box.value == nil { pump(0.01); await Task.yield() }
        #expect(box.value?.outcome == .interrupted)
        #expect(await stream.next()?.kind == .mouse)
        let after = try #require(await executor.tapCounts)
        print("[live] tap counts before/after the user move: \(before) / \(after)")
        #expect(after.user > before.user)
        #expect(after.ours > before.ours)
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

    @Test func overlayIsAboveClickThroughAndInvisibleToAX() async throws {
        let target = await LiveTarget.open()
        defer { target.close() }
        let overlay = ScreenOverlay()
        let ctx = AXContextProvider()
        let executor = try await InputExecutor.live(contextProvider: ctx)
        let p = target.center(target.button)
        let mapper = liveMapper()
        _ = await overlay.draw(parsed(.box(ActionRect(x: Int(p.x) - 60, y: Int(p.y) - 30, width: 120, height: 60))), mapper: mapper)
        await overlay.showIntent(parsed(.click(at: ap(p), button: .left, count: 1)), mapper: mapper)
        pump(0.3)

        // Above: an on-screen window of ours at screen-saver level, covering the
        // button, in front of the target window (the list is front to back).
        let windows = onScreenWindows()
        let me = getpid()
        let level = Int(CGWindowLevelForKey(.screenSaverWindow))
        let overlayIndex = windows.firstIndex { $0.pid == me && $0.layer == level && $0.bounds.contains(p) }
        let targetIndex = windows.firstIndex { $0.number == target.window.windowNumber }
        print("[live] overlay window index \(String(describing: overlayIndex)), target index \(String(describing: targetIndex))")
        let oi = try #require(overlayIndex), ti = try #require(targetIndex)
        #expect(oi < ti)
        // No other app's window sits between the overlay and the screen.
        #expect(windows[..<oi].allSatisfy { $0.layer > level || !$0.bounds.contains(p) })

        // Invisible to AX: the element under the point is still the button.
        #expect(axTitle(at: p) == "Clicked 0")
        let c = await ctx.context(at: p)
        #expect(c.targetAXRole == "AXButton")

        // Click-through: the click lands on the button below.
        #expect(await live(executor, .click(at: ap(p), button: .left, count: 1)).outcome == .ok)
        #expect(target.clicks == 1)
        await overlay.clear()
        await executor.shutdown()
    }
}
