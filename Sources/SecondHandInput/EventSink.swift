import CoreGraphics
import Foundation
import SecondHandCore

/// Where synthetic events go. The real sink posts them to the system; tests record them.
/// Every event Second Hand produces passes through exactly one `post` call.
public protocol EventSink: Sendable {
    /// Posts one event. Returns false if it could not be posted.
    func post(_ event: CGEvent) -> Bool
}

/// Posts events into the HID event stream (`kCGHIDEventTap`), so they pass through
/// session event taps (including our own listen-only tap, which recognises the tag).
public struct SystemEventSink: EventSink {
    public let location: CGEventTapLocation

    public init(location: CGEventTapLocation = .cghidEventTap) {
        self.location = location
    }

    public func post(_ event: CGEvent) -> Bool {
        event.post(tap: location)
        return true
    }
}

/// A value copy of the fields of a `CGEvent` that Hands sets, for logging and tests.
public struct EventSnapshot: Hashable, Sendable, CustomStringConvertible {
    public let type: CGEventType
    public let location: CGPoint
    public let flagsRaw: UInt64
    public let mouseButton: Int64
    public let clickState: Int64
    public let keyCode: Int64
    /// The Unicode string of a keyboard event (empty for others).
    public let unicode: String
    public let scrollLines: (y: Int64, x: Int64)
    public let scrollPoints: (y: Int64, x: Int64)
    public let scrollIsContinuous: Bool
    public let userData: Int64
    /// When the sink saw it (sink clock), in nanoseconds.
    public let time: UInt64

    public var flags: CGEventFlags { CGEventFlags(rawValue: flagsRaw) }
    public var isTagged: Bool { userData == EventTag.value }
    /// A tap-sync marker (`EventTag.marker`), not input.
    public var isMarker: Bool { EventTag.isMarker(userData) }

    public init(_ event: CGEvent, time: UInt64 = 0) {
        type = event.type
        location = event.location
        flagsRaw = event.flags.rawValue
        mouseButton = event.getIntegerValueField(.mouseEventButtonNumber)
        clickState = event.getIntegerValueField(.mouseEventClickState)
        keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if event.type == .keyDown || event.type == .keyUp {
            var length = 0
            var buffer = [UniChar](repeating: 0, count: 64)
            event.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &length, unicodeString: &buffer)
            unicode = String(utf16CodeUnits: buffer, count: min(length, buffer.count))
        } else {
            unicode = ""
        }
        scrollLines = (event.getIntegerValueField(.scrollWheelEventDeltaAxis1), event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        scrollPoints = (event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
        scrollIsContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        userData = event.getIntegerValueField(.eventSourceUserData)
        self.time = time
    }

    public static func == (a: EventSnapshot, b: EventSnapshot) -> Bool {
        a.type == b.type && a.location == b.location && a.flagsRaw == b.flagsRaw && a.mouseButton == b.mouseButton
            && a.clickState == b.clickState && a.keyCode == b.keyCode && a.unicode == b.unicode
            && a.scrollLines == b.scrollLines && a.scrollPoints == b.scrollPoints
            && a.scrollIsContinuous == b.scrollIsContinuous && a.userData == b.userData && a.time == b.time
    }

    public func hash(into h: inout Hasher) {
        h.combine(type)
        h.combine(location.x)
        h.combine(location.y)
        h.combine(flagsRaw)
        h.combine(keyCode)
        h.combine(unicode)
        h.combine(time)
    }

    public var description: String {
        switch type {
        case .keyDown, .keyUp, .flagsChanged:
            let u = unicode.isEmpty ? "" : " \"\(unicode)\""
            return "\(type.name) key=\(keyCode)\(u) flags=0x\(String(flagsRaw, radix: 16))"
        case .scrollWheel:
            return "scroll lines=\(scrollLines) points=\(scrollPoints) @\(location)"
        default:
            return "\(type.name) @\(location.x),\(location.y) button=\(mouseButton) clicks=\(clickState)"
        }
    }
}

extension CGEventType {
    /// A short readable name for logs.
    public var name: String {
        switch self {
        case .mouseMoved: "mouseMoved"
        case .leftMouseDown: "leftMouseDown"
        case .leftMouseUp: "leftMouseUp"
        case .leftMouseDragged: "leftMouseDragged"
        case .rightMouseDown: "rightMouseDown"
        case .rightMouseUp: "rightMouseUp"
        case .rightMouseDragged: "rightMouseDragged"
        case .otherMouseDown: "otherMouseDown"
        case .otherMouseUp: "otherMouseUp"
        case .otherMouseDragged: "otherMouseDragged"
        case .keyDown: "keyDown"
        case .keyUp: "keyUp"
        case .flagsChanged: "flagsChanged"
        case .scrollWheel: "scrollWheel"
        default: "type\(rawValue)"
        }
    }
}

/// An `EventSink` that records snapshots instead of posting. Thread-safe.
public final class RecordingEventSink: EventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [EventSnapshot] = []
    private var failNext = 0
    private var hook: (@Sendable (EventSnapshot) -> Void)?
    private var tap: (@Sendable (CGEvent) -> Void)?
    private let clock: (any TimeSource)?

    /// - Parameter clock: stamps each snapshot's `time`; nil stamps 0.
    public init(clock: (any TimeSource)? = nil) {
        self.clock = clock
    }

    /// Everything posted so far, in order.
    public var events: [EventSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Forgets recorded events.
    public func reset() {
        lock.lock()
        recorded.removeAll()
        lock.unlock()
    }

    /// The next `count` posts fail (return false and record nothing).
    public func failNextPosts(_ count: Int) {
        lock.lock()
        failNext = count
        lock.unlock()
    }

    /// Called after each recorded post (outside the lock), for tests that react to output.
    public func onPost(_ hook: (@Sendable (EventSnapshot) -> Void)?) {
        lock.lock()
        self.hook = hook
        lock.unlock()
    }

    /// Called with every posted event after `onPost`'s hook, as an event tap would see it
    /// (tests feed it to an `InputArbiter`, so tap-sync markers come back).
    public func onTap(_ hook: (@Sendable (CGEvent) -> Void)?) {
        lock.lock()
        tap = hook
        lock.unlock()
    }

    public func post(_ event: CGEvent) -> Bool {
        let snap = EventSnapshot(event, time: clock?.now().nanoseconds ?? 0)
        lock.lock()
        if failNext > 0 {
            failNext -= 1
            lock.unlock()
            return false
        }
        recorded.append(snap)
        let h = hook
        let t = tap
        lock.unlock()
        h?(snap)
        t?(event)
        return true
    }
}
