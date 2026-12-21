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
    private var userFlags: CGEventFlags = []
    private var lastUser: MonotonicInstant?
    private var lastAction: MonotonicInstant?
    private var prompt: Prompt?
    private var handler: (@Sendable (UserInterrupt) -> Void)?

    /// The person's input around one prompt (a confirmation or a question), from the
    /// moment it is shown until the next command begins. The arbiter is the only owner of
    /// this state; Hands and the agent ask it.
    private struct Prompt {
        struct Action: Equatable {
            var at: MonotonicInstant
            var kind: TapEvent.Kind
            var code: Int64
        }
        var shownAt: MonotonicInstant
        /// When the answer was received (T).
        var answeredAt: MonotonicInstant?
        /// Actions during the prompt other than the answering gesture count as using the Mac
        /// (a confirmation answered in the app). A question's earlier input does not count.
        var countsBefore = true
        /// The pre-command window: answered in the app, the next command has not begun.
        var window = false
        /// Every action stamped at or after `shownAt`, in arrival order.
        var actions: [Action] = []
        /// The answering gesture: the action with the latest stamp at or before T.
        var gesture: Action?
        var acted = false
    }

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
    /// When the user last did an action: a mouse button down, a key down (not a repeat),
    /// a modifier key going down, or a scroll. Ups and pointer movement are not actions.
    public var lastActionInputAt: MonotonicInstant? { lock.withLock { lastAction } }
    /// The pre-command window is open: answered in the app, the next command has not begun.
    public var isInWindow: Bool { lock.withLock { prompt?.window ?? false } }
    /// In the window: whether the person acted (beyond the answering gesture). Nil: no window.
    public var windowActed: Bool? { lock.withLock { prompt?.window == true ? prompt?.acted : nil } }

    /// The agent is in control: user input now interrupts.
    public func engage() { lock.withLock { engaged = true } }
    /// The agent is not in control: user input no longer interrupts (double-Esc still does).
    public func disengage() { lock.withLock { engaged = false } }
    /// The interrupt was handled; actions may run after the quiet period.
    public func resume() { lock.withLock { latched = false } }

    // MARK: Prompts and the pre-command window

    /// A prompt is shown at `at`. Real input from now on latches (as while the agent works)
    /// and every action is recorded with its own stamp.
    public func beginPrompt(at: MonotonicInstant) {
        lock.withLock {
            engaged = true
            prompt = Prompt(shownAt: at)
        }
    }

    /// The answer was received at `at` (T). In the app (`inApp`): the latch is cleared, the
    /// pre-command window opens, and the answering gesture (the action with the latest stamp
    /// at or before T, with its up) is excused and starts no quiet period. With
    /// `countsBefore`, any other action stamped during the prompt means the person used the
    /// Mac. Elsewhere (a terminal, voice, code): everything up to T is not counted, the latch
    /// is cleared and Hands keeps watching, so input after T is a takeover. Returns whether
    /// the person acted.
    @discardableResult
    public func answered(at t: MonotonicInstant, inApp: Bool, countsBefore: Bool) -> Bool {
        lock.withLock {
            var p = prompt ?? Prompt(shownAt: t)
            latched = false
            p.answeredAt = t
            p.countsBefore = countsBefore
            let before = p.actions.filter { $0.at <= t }
            p.gesture = before.max { $0.at < $1.at }
            guard inApp else {
                engaged = true
                p.window = false
                p.acted = false
                prompt = p
                return false
            }
            engaged = false
            p.window = true
            p.acted = p.actions.contains { $0.at > t } || (countsBefore && before.count > 1)
            if !p.acted {
                // The answer starts no quiet period; input stamped after it still does.
                if let x = lastPointer, x <= t { lastPointer = nil }
                if let x = lastClick, x <= t { lastClick = nil }
                if let x = lastKeyboard, x <= t { lastKeyboard = nil }
            }
            prompt = p
            return p.acted
        }
    }

    /// Opens a pre-command window at `at` with nothing excused (after the agent dropped its
    /// plan and took a fresh frame): any action after `at` means the person acted.
    public func openWindow(at: MonotonicInstant) {
        lock.withLock {
            latched = false
            engaged = false
            prompt = Prompt(shownAt: at, answeredAt: at, countsBefore: false, window: true)
        }
    }

    /// Ends any prompt and window (the run ended or starts): nothing latched or watched.
    public func closePrompt() {
        lock.withLock {
            prompt = nil
            latched = false
            engaged = false
        }
    }

    /// One locked step: in the window, refuse if the person acted, else close the window;
    /// then engage. True if the command may begin. From here any real input is a takeover.
    public func beginCommand() -> Bool {
        lock.withLock {
            if var p = prompt, p.window {
                if p.acted { return false }
                p.window = false // the answer's record stays, so its late events still count as it
                prompt = p
            }
            engaged = true
            return true
        }
    }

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

    private static let modifierMask: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]

    /// An action: a button down, a key down that is not a repeat, a modifier going down,
    /// or a scroll. Call before `userFlags` is updated.
    private func isAction(_ e: TapEvent) -> Bool {
        switch e.kind {
        case .mouseDown, .scroll: true
        case .keyDown: !e.isAutorepeat
        case .flagsChanged: !CGEventFlags(rawValue: e.flagsRaw).intersection(Self.modifierMask).subtracting(userFlags).isEmpty
        default: false
        }
    }

    /// True for the answering gesture's events: its down, its up, repeats of its key, and
    /// movement while its button is held.
    private func belongsToGesture(_ e: TapEvent, _ g: Prompt.Action?) -> Bool {
        guard let g, e.at >= g.at else { return false }
        switch g.kind {
        case .mouseDown:
            return (e.kind == .mouseDown && e.at == g.at) || (e.kind == .mouseUp && e.button == g.code)
                || (e.kind == .mouseDragged && userButtons[g.code] != nil)
        case .keyDown:
            return e.keyCode == g.code && (e.kind == .keyUp || (e.kind == .keyDown && (e.at == g.at || e.isAutorepeat)))
        case .flagsChanged:
            return e.kind == .flagsChanged && (e.at == g.at || CGEventFlags(rawValue: e.flagsRaw).intersection(Self.modifierMask).isSubset(of: userFlags))
        default:
            return e.kind == g.kind && e.at == g.at
        }
    }

    private func classifyLocked(_ e: TapEvent) -> (TapClassification, UserInterrupt?) {
        if e.userData == EventTag.value { return (.ours, nil) }
        if (e.kind == .mouseMoved || e.kind == .mouseDragged), let p = agentPointer,
           hypot(e.location.x - p.x, e.location.y - p.y) <= configuration.jitterTolerance {
            return (.jitter, nil)
        }
        if e.kind == .other { return (.ignored, nil) }

        // Around a prompt: record actions with their own stamps and decide what they mean.
        let action = isAction(e) ? Prompt.Action(at: e.at, kind: e.kind, code: e.kind == .mouseDown ? e.button : e.keyCode) : nil
        var startsQuiet = true
        var becameActed = false
        var excused = false
        if var p = prompt {
            if let a = action, a.at >= p.shownAt {
                p.actions.append(a)
                if p.actions.count > 64 { p.actions.removeFirst(p.actions.count - 64) }
                if let t = p.answeredAt {
                    if a.at > t {
                        if p.window { becameActed = !p.acted; p.acted = true }
                    } else if let g = p.gesture {
                        // Delivered late, stamped before the answer: the safe direction is that
                        // the person acted, unless it is the gesture itself.
                        if a != g {
                            if a.at > g.at { p.gesture = a }
                            if p.countsBefore, p.window { becameActed = !p.acted; p.acted = true }
                        }
                    } else {
                        p.gesture = a // the answering act, delivered after the answer
                    }
                }
            }
            if let t = p.answeredAt {
                excused = belongsToGesture(e, p.gesture) || (e.at <= t && !p.countsBefore)
                if excused || (e.at <= t && !p.acted) { startsQuiet = false }
            }
            prompt = p
        }

        let kind: UserInterrupt.Kind
        var emits = true
        switch e.kind {
        case .mouseMoved, .mouseDragged:
            kind = .mouse
            if startsQuiet { lastPointer = e.at }
        case .scroll:
            kind = .mouse
            if startsQuiet { lastPointer = e.at }
        case .mouseDown:
            kind = .mouse
            if startsQuiet { lastClick = e.at }
            userButtons[e.button] = e.at
        case .mouseUp:
            kind = .mouse
            if startsQuiet { lastClick = e.at }
            userButtons[e.button] = nil
            emits = false
        case .keyDown:
            kind = .keyboard
            if startsQuiet { lastKeyboard = e.at }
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
            if startsQuiet { lastKeyboard = e.at }
            userKeys[e.keyCode] = nil
            emits = false
        case .flagsChanged:
            kind = .keyboard
            if startsQuiet { lastKeyboard = e.at }
            let held = CGEventFlags(rawValue: e.flagsRaw).intersection(Self.modifierMask)
            userModifiers = held.isEmpty ? nil : e.at
            userFlags = held
        case .other:
            return (.ignored, nil)
        }
        lastUser = e.at
        if action != nil { lastAction = e.at }
        if prompt?.window == true, !engaged {
            // The next command has not begun: not a takeover. Report that the person acted.
            return (.user(kind), becameActed ? UserInterrupt(kind: kind, at: e.at) : nil)
        }
        guard emits, engaged, !latched, !excused else { return (.user(kind), nil) }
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
