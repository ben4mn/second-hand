import CoreGraphics
import Foundation
import SecondHandCore

/// Timing for user-input-wins arbitration.
public struct ArbiterConfiguration: Hashable, Sendable {
    /// After the user moves the pointer or scrolls, no actions for this long.
    public var pointerQuietMs: Int = 600
    /// After the user clicks, no actions for this long.
    public var clickQuietMs: Int = 1200
    /// After the user types, no actions for this long.
    public var keyboardQuietMs: Int = 800
    /// Two user Escapes this close together (inclusive) are the stop gesture.
    public var doubleEscapeWindow: Double = 1.0
    /// Untagged pointer moves within this distance of the last position Hands set are jitter.
    public var jitterTolerance: Double = 1.0
    /// A user key or button seen down but never up is forgotten after this long
    /// (guards against a missed up event while the tap was disabled).
    public var userHoldExpiry: Double = 10

    public init() {}
}

/// One event seen by the listen-only tap, reduced to what arbitration needs.
public struct TapEvent: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case mouseMoved, mouseDragged, mouseDown, mouseUp, scroll, keyDown, keyUp, flagsChanged, other
    }

    public var kind: Kind
    public var location: CGPoint
    public var keyCode: Int64
    public var button: Int64
    public var flagsRaw: UInt64
    public var isAutorepeat: Bool
    public var userData: Int64
    public var at: MonotonicInstant

    public init(kind: Kind, location: CGPoint = .zero, keyCode: Int64 = 0, button: Int64 = 0, flagsRaw: UInt64 = 0,
                isAutorepeat: Bool = false, userData: Int64 = 0, at: MonotonicInstant) {
        self.kind = kind
        self.location = location
        self.keyCode = keyCode
        self.button = button
        self.flagsRaw = flagsRaw
        self.isAutorepeat = isAutorepeat
        self.userData = userData
        self.at = at
    }

    /// Reads a tapped `CGEvent`.
    public init(_ event: CGEvent, type: CGEventType, at: MonotonicInstant) {
        let kind: Kind = switch type {
        case .mouseMoved: .mouseMoved
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: .mouseDragged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: .mouseUp
        case .scrollWheel: .scroll
        case .keyDown: .keyDown
        case .keyUp: .keyUp
        case .flagsChanged: .flagsChanged
        default: .other
        }
        self.init(kind: kind, location: event.location,
                  keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                  button: event.getIntegerValueField(.mouseEventButtonNumber),
                  flagsRaw: event.flags.rawValue,
                  isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                  userData: event.getIntegerValueField(.eventSourceUserData), at: at)
    }
}

/// How the arbiter classified one tapped event.
public enum TapClassification: Hashable, Sendable {
    /// Carries our tag.
    case ours
    /// An untagged pointer move within the jitter tolerance of where we put the pointer.
    case jitter
    /// Real user input.
    case user(UserInterrupt.Kind)
    /// Not input we care about.
    case ignored
}

/// Whether Hands may post input right now.
public enum ActGate: Hashable, Sendable {
    case ok
    /// A user interrupt has not been handled yet (`resume()` / `abortAll`).
    case latched
    /// The user acted recently; wait until `until`.
    case quiet(until: MonotonicInstant)
    /// The user is holding a key or button.
    case userHolding
}

/// Decides what is the user and what is us, and when the user has taken over.
/// Thread-safe: the tap thread calls `observe`, the executor calls the rest.
///
/// Rules:
/// - Tagged events are ours and never interrupt.
/// - Untagged pointer moves farther than `jitterTolerance` from the last point Hands
///   set are the user; closer ones are jitter. Clicks, scrolls, key downs and
///   modifier changes are always the user.
/// - While engaged, the first user input emits a `UserInterrupt` (mouse or keyboard)
///   and latches: actions stop until `resume()`. Key and button ups never emit.
/// - Two user Escape downs within `doubleEscapeWindow` (inclusive; autorepeat
///   ignored) emit `doubleEscape`, engaged or not, latched or not.
/// - After any user input, actions wait out the quiet period for its kind.
public final class InputArbiter: @unchecked Sendable {
    public let configuration: ArbiterConfiguration
    private let lock = NSLock()
    private var engaged = false
    private var latched = false
    private var gen: UInt64 = 0
    private var agentPointer: CGPoint?
    private var lastPointer: MonotonicInstant?
    private var lastClick: MonotonicInstant?
    private var lastKeyboard: MonotonicInstant?
    private var lastEscape: MonotonicInstant?
    private var userKeys: [Int64: MonotonicInstant] = [:]
    private var userButtons: [Int64: MonotonicInstant] = [:]
    private var userModifiers: MonotonicInstant?
    private var lastUser: MonotonicInstant?
    private var lastAction: MonotonicInstant?
    private var preCommand = false
    private var handler: (@Sendable (UserInterrupt) -> Void)?

    public init(configuration: ArbiterConfiguration = ArbiterConfiguration()) {
        self.configuration = configuration
    }

    /// Called (on the tap thread, outside the lock) for every emitted interrupt.
    public func setHandler(_ h: (@Sendable (UserInterrupt) -> Void)?) {
        lock.withLock { handler = h }
    }

    /// Increments on every emitted interrupt. In-flight commands compare it to abort.
    public var generation: UInt64 { lock.withLock { gen } }
    public var isLatched: Bool { lock.withLock { latched } }
    public var isEngaged: Bool { lock.withLock { engaged } }
    /// When the newest real user input arrived (any kind, ups included); nil before any.
    public var lastUserInputAt: MonotonicInstant? { lock.withLock { lastUser } }
    /// When the user last clicked, pressed a key or modifier, or scrolled (anything but
    /// moving the pointer).
    public var lastActionInputAt: MonotonicInstant? { lock.withLock { lastAction } }
    /// True in the pre-command window (`enterPreCommand`).
    public var isPreCommand: Bool { lock.withLock { preCommand } }

    /// The agent is in control: user input now interrupts.
    public func engage() { lock.withLock { engaged = true; preCommand = false } }
    /// The agent is not in control: user input no longer interrupts (double-Esc still does).
    public func disengage() { lock.withLock { engaged = false; preCommand = false } }

    /// The pre-command window, after the user answered in the app's own UI and before the
    /// next command starts: the latch is cleared and nothing latches. The user's input
    /// delays the next command (the quiet periods). A click, key or modifier press or a
    /// scroll is reported (emitted, `generation` unchanged) so the agent can drop what it
    /// planned before; pointer movement is not. `engage` ends the window.
    public func enterPreCommand() { lock.withLock { latched = false; engaged = false; preCommand = true } }
    /// The interrupt was handled; actions may run after the quiet period.
    public func resume() { lock.withLock { latched = false } }

    /// Records where Hands put the pointer (for the jitter rule). Nil forgets it.
    public func noteAgentPointer(_ p: CGPoint?) { lock.withLock { agentPointer = p } }

    /// Classifies one tapped event and emits an interrupt if it is the user taking over.
    @discardableResult
    public func observe(_ e: TapEvent) -> (TapClassification, UserInterrupt?) {
        lock.lock()
        let (cls, emitted) = classifyLocked(e)
        let h = handler
        lock.unlock()
        if let emitted { h?(emitted) }
        return (cls, emitted)
    }

    private func classifyLocked(_ e: TapEvent) -> (TapClassification, UserInterrupt?) {
        if e.userData == EventTag.value { return (.ours, nil) }
        let kind: UserInterrupt.Kind
        var emits = true
        switch e.kind {
        case .mouseMoved, .mouseDragged:
            if let p = agentPointer, hypot(e.location.x - p.x, e.location.y - p.y) <= configuration.jitterTolerance {
                return (.jitter, nil)
            }
            kind = .mouse
            lastPointer = e.at
        case .scroll:
            kind = .mouse
            lastPointer = e.at
        case .mouseDown:
            kind = .mouse
            lastClick = e.at
            userButtons[e.button] = e.at
        case .mouseUp:
            kind = .mouse
            lastClick = e.at
            userButtons[e.button] = nil
            emits = false
        case .keyDown:
            kind = .keyboard
            lastKeyboard = e.at
            userKeys[e.keyCode] = e.at
            if e.keyCode == Int64(KeyCodes.escape), !e.isAutorepeat {
                if let last = lastEscape, e.at.seconds(since: last) <= configuration.doubleEscapeWindow {
                    lastUser = e.at
                    lastAction = e.at
                    lastEscape = nil
                    gen &+= 1
                    if engaged { latched = true }
                    return (.user(.keyboard), UserInterrupt(kind: .doubleEscape, at: e.at))
                }
                lastEscape = e.at
            }
        case .keyUp:
            kind = .keyboard
            lastKeyboard = e.at
            userKeys[e.keyCode] = nil
            emits = false
        case .flagsChanged:
            kind = .keyboard
            lastKeyboard = e.at
            let held = CGEventFlags(rawValue: e.flagsRaw).intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn])
            userModifiers = held.isEmpty ? nil : e.at
        case .other:
            return (.ignored, nil)
        }
        lastUser = e.at
        let isAction = e.kind != .mouseMoved && e.kind != .mouseDragged
        if isAction { lastAction = e.at }
        if preCommand, !engaged {
            // Not a takeover: the next command has not started. Report actions only.
            return (.user(kind), emits && isAction ? UserInterrupt(kind: kind, at: e.at) : nil)
        }
        guard emits, engaged, !latched else { return (.user(kind), nil) }
        latched = true
        gen &+= 1
        return (.user(kind), UserInterrupt(kind: kind, at: e.at))
    }

    /// Whether Hands may post input at `now`.
    public func gate(at now: MonotonicInstant) -> ActGate {
        lock.withLock {
            if latched { return .latched }
            let expiry = configuration.userHoldExpiry
            let fresh: (MonotonicInstant) -> Bool = { now.seconds(since: $0) < expiry }
            if userKeys.values.contains(where: fresh) || userButtons.values.contains(where: fresh)
                || (userModifiers.map(fresh) ?? false) {
                return .userHolding
            }
            var until: MonotonicInstant?
            func consider(_ t: MonotonicInstant?, _ ms: Int) {
                guard let t else { return }
                let end = MonotonicInstant(nanoseconds: t.nanoseconds &+ UInt64(max(0, ms)) * 1_000_000)
                if end > now, until.map({ end > $0 }) ?? true { until = end }
            }
            consider(lastPointer, configuration.pointerQuietMs)
            consider(lastClick, configuration.clickQuietMs)
            consider(lastKeyboard, configuration.keyboardQuietMs)
            if let until { return .quiet(until: until) }
            return .ok
        }
    }
}
