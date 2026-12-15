import AppKit
import ProvingGroundKit
import QuartzCore

func uptimeNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// NSEvent timestamps are seconds since boot excluding sleep, the same base as CLOCK_UPTIME_RAW.
func eventNs(_ seconds: TimeInterval) -> UInt64 { UInt64(max(0, seconds) * 1_000_000_000) }

/// Height of the primary display, for flipping Cocoa (bottom-left) to Quartz (top-left) coordinates.
func primaryScreenHeight() -> CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

func quartz(_ r: NSRect) -> PGRect {
    PGRect(x: Double(r.minX), y: Double(primaryScreenHeight() - r.maxY), width: Double(r.width), height: Double(r.height))
}

/// Records the semantic trace and every input event the app dequeues.
final class Recorder {
    private(set) var trace: [TraceEvent] = []
    private(set) var inputs: [InputEvent] = []
    weak var mainWindow: NSWindow?
    weak var canvas: NSView?
    var round = 0
    /// Timestamps of events the in-process autodriver posted, so they are marked synthetic.
    var autodriveTimestamps = Set<TimeInterval>()
    var onTrace: (() -> Void)?
    let maxInputs = 200_000

    @discardableResult
    func add(_ e: TraceEvent) -> Int {
        trace.append(e)
        onTrace?()
        return trace.count - 1
    }

    func setCommit(_ index: Int, ns: UInt64, source: String) {
        guard trace.indices.contains(index) else { return }
        trace[index].commitNs = ns
        trace[index].commitSource = source
        onTrace?()
    }

    static func name(_ t: NSEvent.EventType) -> String? {
        switch t {
        case .leftMouseDown: return "leftMouseDown"
        case .leftMouseUp: return "leftMouseUp"
        case .rightMouseDown: return "rightMouseDown"
        case .rightMouseUp: return "rightMouseUp"
        case .otherMouseDown: return "otherMouseDown"
        case .otherMouseUp: return "otherMouseUp"
        case .mouseMoved: return "mouseMoved"
        case .leftMouseDragged: return "leftMouseDragged"
        case .rightMouseDragged: return "rightMouseDragged"
        case .otherMouseDragged: return "otherMouseDragged"
        case .scrollWheel: return "scrollWheel"
        case .keyDown: return "keyDown"
        case .keyUp: return "keyUp"
        case .flagsChanged: return "flagsChanged"
        default: return nil
        }
    }

    func record(_ ev: NSEvent) {
        guard let type = Recorder.name(ev.type), inputs.count < maxInputs else { return }
        let isMouse = ev.type != .keyDown && ev.type != .keyUp && ev.type != .flagsChanged
        var screen: PGPoint?
        var local: PGPoint?
        var pid: Int64 = 0, userData: Int64 = 0, stateID: Int64 = 1
        let cg = ev.cgEvent
        if let cg {
            pid = cg.getIntegerValueField(.eventSourceUnixProcessID)
            userData = cg.getIntegerValueField(.eventSourceUserData)
            stateID = cg.getIntegerValueField(.eventSourceStateID)
        }
        if autodriveTimestamps.contains(ev.timestamp) {
            pid = Int64(getpid()); userData = InputEvent.driverUserData; stateID = -1
        }
        if isMouse {
            let cocoa: NSPoint = ev.window.map { $0.convertPoint(toScreen: ev.locationInWindow) } ?? ev.locationInWindow
            screen = PGPoint(x: Double(cocoa.x), y: Double(primaryScreenHeight() - cocoa.y))
            if let w = mainWindow, let c = canvas {
                let p = c.convert(w.convertPoint(fromScreen: cocoa), from: nil)
                local = PGPoint(x: Double(p.x), y: Double(p.y))
            }
        }
        var role = "none"
        if let w = ev.window {
            role = w === mainWindow ? "main" : (w.isSheet ? "sheet" : "other")
        }
        var e = InputEvent(type: type, tNs: eventNs(ev.timestamp), receivedNs: uptimeNs(), window: local, screen: screen,
                           windowRole: role, synthetic: InputEvent.isSynthetic(sourcePID: pid, userData: userData, stateID: stateID),
                           sourcePID: cg == nil && pid == 0 ? nil : pid, sourceUserData: cg == nil && userData == 0 ? nil : userData,
                           sourceStateID: cg == nil && stateID == 1 ? nil : stateID)
        switch ev.type {
        case .keyDown, .keyUp:
            e.keyCode = Int(ev.keyCode)
            e.characters = ev.characters
            e.modifiers = UInt64(ev.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
        case .flagsChanged:
            e.keyCode = Int(ev.keyCode)
            e.modifiers = UInt64(ev.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
        case .scrollWheel:
            e.scrollDX = Double(ev.scrollingDeltaX)
            e.scrollDY = Double(ev.scrollingDeltaY)
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            e.clickCount = ev.clickCount
            e.modifiers = UInt64(ev.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
        default:
            break
        }
        inputs.append(e)

        // Canvas clicks feed graders that judge raw positions (reaction hit/miss, premature clicks).
        if ev.type == .leftMouseDown, role == "main", let w = mainWindow, w.attachedSheet == nil,
           let p = local, let c = canvas, c.bounds.contains(NSPoint(x: p.x, y: p.y)) {
            add(TraceEvent(kind: .click, tNs: e.tNs, round: round, point: p))
        }
    }
}

/// Finds when a change actually reached the screen: the presentation time (CADisplayLink targetTimestamp)
/// of the first frame rendered after the change was committed. Falls back to the flip time if no frame
/// callback arrives (display asleep, no WindowServer session).
final class AppearanceTracker: NSObject {
    private var link: CADisplayLink?
    private var pending: [(id: Int, flipNs: UInt64, done: (UInt64, String) -> Void)] = []
    private var nextID = 0

    func attach(to view: NSView) {
        let l = view.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        l.isPaused = true
        link = l
    }

    func afterCommit(_ done: @escaping (UInt64, String) -> Void) {
        CATransaction.flush()
        let flip = uptimeNs()
        let id = nextID
        nextID += 1
        pending.append((id, flip, done))
        link?.isPaused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.resolve(id, ns: flip, source: "fallback-timer")
        }
    }

    private func resolve(_ id: Int, ns: UInt64, source: String) {
        guard let i = pending.firstIndex(where: { $0.id == id }) else { return }
        let p = pending.remove(at: i)
        p.done(ns, source)
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = uptimeNs()
        let ahead = max(0, l.targetTimestamp - CACurrentMediaTime())
        let present = now &+ UInt64(ahead * 1_000_000_000)
        for p in pending where p.flipNs < now { resolve(p.id, ns: present, source: "displaylink") }
        if pending.isEmpty { l.isPaused = true }
    }
}
