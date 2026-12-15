import AppKit
import ProvingGroundKit

/// Self-test fallback for machines where posting CGEvents is not allowed (no Accessibility grant, e.g.
/// over SSH). Runs the same DriverScript as pg-driver, but synthesizes NSEvents and posts them to this
/// app's own event queue. It exercises the app's event handling, logging and grading end to end; it does
/// NOT exercise the WindowServer path, so a real run with pg-driver (or an agent) is still the yardstick.
final class AutoDriver {
    let plan: TaskPlan
    let mode: DriverMode
    let backend: InProcessBackend
    let stateURL: URL

    init(plan: TaskPlan, mode: DriverMode, recorder: Recorder, stateURL: URL) {
        self.plan = plan
        self.mode = mode
        self.stateURL = stateURL
        backend = InProcessBackend(recorder: recorder)
    }

    func start() {
        let steps = DriverScript.steps(for: plan, mode: mode)
        let url = stateURL
        let backend = backend
        Thread.detachNewThread {
            let runner = DriverRunner(backend: backend, readState: {
                guard let d = try? Data(contentsOf: url) else { return nil }
                return try? PGJSON.decode(LiveState.self, from: d)
            }, log: { FileHandle.standardError.write(Data("autodrive: \($0)\n".utf8)) })
            do {
                try runner.run(steps)
                FileHandle.standardError.write(Data("autodrive: script finished\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("autodrive: stopped: \(error)\n".utf8))
            }
        }
    }
}

final class InProcessBackend: DriverBackend {
    weak var recorder: Recorder?
    private var downWindow: NSWindow?
    private var eventNumber = 0x5EC0

    /// Posted key events never reach AppKit's menu tracking loop, so while a pop-up menu is open the
    /// in-process backend emulates the keyboard navigation (arrows + Return) on the menu's pop-up button.
    /// pg-driver sends real key events instead. Mouse events do reach menu tracking.
    private var trackingMenu: NSMenu?
    private var menuMoves = 0
    private var observers: [NSObjectProtocol] = []

    init(recorder: Recorder) {
        self.recorder = recorder
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] n in
            self?.trackingMenu = n.object as? NSMenu
            self?.menuMoves = 0
        })
        observers.append(nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.trackingMenu = nil
        })
    }

    private func popup(for menu: NSMenu) -> NSPopUpButton? {
        func find(_ v: NSView) -> NSPopUpButton? {
            if let p = v as? NSPopUpButton, p.menu === menu { return p }
            for s in v.subviews { if let p = find(s) { return p } }
            return nil
        }
        for w in NSApp.windows { if let c = w.contentView, let p = find(c) { return p } }
        return nil
    }

    /// Menu tracking only notices a cancel when its loop wakes; a dummy event makes sure it does, so the
    /// next real click is not eaten by a closing menu.
    private func wakeEventLoop() {
        if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(e, atStart: true)
        }
    }

    /// Returns true when the key was consumed by an open pop-up menu.
    private func menuKey(_ k: DriverKey) -> Bool {
        var handled = false
        onMain {
            guard let menu = trackingMenu, let p = popup(for: menu) else { return }
            handled = true
            switch k {
            case .down: menuMoves += 1
            case .up: menuMoves -= 1
            case .escape: menu.cancelTrackingWithoutAnimation(); wakeEventLoop()
            case .returnKey:
                let i = max(0, min(p.numberOfItems - 1, p.indexOfSelectedItem + menuMoves))
                menu.cancelTrackingWithoutAnimation()
                wakeEventLoop()
                p.selectItem(at: i)
                if let action = p.action { NSApp.sendAction(action, to: p.target, from: p) }
            default: handled = false
            }
        }
        return handled
    }

    private func cocoa(_ q: PGPoint) -> NSPoint { NSPoint(x: q.x, y: Double(primaryScreenHeight()) - q.y) }

    /// The scenario window (or its sheet) under a screen point. Menu windows are skipped on purpose:
    /// a closing pop-up menu can linger in the window list and would swallow the click.
    private func window(at p: NSPoint) -> NSWindow? {
        for w in NSApp.orderedWindows where w.isVisible && w is PGWindow {
            if let s = w.attachedSheet, s.frame.contains(p) { return s }
            if w.frame.contains(p) { return w }
        }
        return nil
    }

    private func onMain(_ body: () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.sync(execute: body) }
    }

    private func post(_ e: NSEvent?) {
        guard let e else { return }
        recorder?.autodriveTimestamps.insert(e.timestamp)
        NSApp.postEvent(e, atStart: false)
    }

    private func mouse(_ type: NSEvent.EventType, _ q: PGPoint) {
        onMain {
            let p = cocoa(q)
            var w = window(at: p)
            if type == .leftMouseDown { downWindow = w }
            if type == .leftMouseDragged || type == .leftMouseUp { w = downWindow ?? w }
            guard let w else { return }
            eventNumber += 1
            post(NSEvent.mouseEvent(with: type, location: w.convertPoint(fromScreen: p), modifierFlags: [],
                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                                    eventNumber: eventNumber, clickCount: type == .mouseMoved || type == .leftMouseDragged ? 0 : 1,
                                    pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1))
        }
    }

    func move(to p: PGPoint) { mouse(.mouseMoved, p) }
    func mouseDown(at p: PGPoint) { mouse(.leftMouseDown, p) }
    func mouseUp(at p: PGPoint) { mouse(.leftMouseUp, p) }
    func drag(to p: PGPoint) { mouse(.leftMouseDragged, p) }

    private func keyEvent(_ chars: String, code: UInt16, flags: NSEvent.ModifierFlags) {
        onMain {
            let wn = (NSApp.keyWindow ?? NSApp.mainWindow)?.windowNumber ?? 0
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                post(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: wn, context: nil,
                                      characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            }
        }
    }

    /// Typed characters go through a CGEvent carrying a Unicode string (as pg-driver does), converted to an
    /// NSEvent. NSEvent's own key factory mangles characters outside the BMP (emoji).
    func type(_ c: Character) {
        if c == "\n" { key(.returnKey, command: false); return }
        let u = Array(String(c).utf16)
        onMain {
            for down in [true, false] {
                guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                cg.flags = []
                cg.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                post(NSEvent(cgEvent: cg))
            }
        }
    }

    func key(_ k: DriverKey, command: Bool) {
        if !command, menuKey(k) { return }
        let flags: NSEvent.ModifierFlags = command ? [.command] : []
        switch k {
        case .returnKey: keyEvent("\r", code: 36, flags: flags)
        case .down: keyEvent(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125, flags: flags.union([.function, .numericPad]))
        case .up: keyEvent(String(UnicodeScalar(NSUpArrowFunctionKey)!), code: 126, flags: flags.union([.function, .numericPad]))
        case .tab: keyEvent("\t", code: 48, flags: flags)
        case .escape: keyEvent("\u{1b}", code: 53, flags: flags)
        case .a: keyEvent("a", code: 0, flags: flags)
        }
    }

    /// Scroll events cannot be built with NSEvent's factory methods, and a CGEvent-derived NSEvent has no
    /// window, so deliver it straight to the scroll view under the point (and log it).
    func scroll(dy: Double, at q: PGPoint) {
        onMain {
            let p = cocoa(q)
            guard let w = window(at: p), let cv = w.contentView,
                  let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(dy), wheel2: 0, wheel3: 0)
            else { return }
            cg.location = CGPoint(x: q.x, y: q.y)
            guard let ev = NSEvent(cgEvent: cg) else { return }
            var v: NSView? = cv.hitTest(w.convertPoint(fromScreen: p))
            while let x = v, !(x is NSScrollView) { v = x.superview }
            recorder?.autodriveTimestamps.insert(ev.timestamp)
            recorder?.record(ev)
            (v as? NSScrollView)?.scrollWheel(with: ev)
        }
    }
}
