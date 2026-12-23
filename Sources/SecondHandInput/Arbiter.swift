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
    /// An answer given in the app whose press came this soon after the previous answer in
    /// the app is refused (the second click of a double-click); the prompt stays up.
    public var repeatedAnswerMs: Int = 500
    /// The answering gesture is the newest press at most this long before the answer. With
    /// none, the answer came without one (an Accessibility press) and nothing is excused.
    public var answerGestureMs: Int = 1000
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

/// What the arbiter decided about an answer (`InputArbiter.answered`).
public enum PromptAnswer: Hashable, Sendable {
    /// Nothing but the answering gesture (if any) around the prompt.
    case clean
    /// The person used the Mac around the prompt, or the tap could not be synced.
    case acted
    /// Refused: given in the app with a press within `repeatedAnswerMs` of the previous
    /// answer in the app. Nothing changed; the prompt stays open.
    case tooSoon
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
/// - Tagged tap-sync markers (`EventTag.marker`) are ours too; the arbiter notes the newest.
/// - While engaged, the first user input emits a `UserInterrupt` (mouse or keyboard)
///   and latches: actions stop until `resume()`. Key and button ups never emit, except an
///   up that counts around a prompt answered in the app (see `answered`).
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
    /// When the last answer given in the app was received (the double-click rule).
    private var lastInAppAnswer: MonotonicInstant?
    /// The newest tap-sync marker the tap has seen (`EventTag.marker`).
    private var markerSeen: Int64?
    private var inputSeq: UInt64 = 0
    private var handler: (@Sendable (UserInterrupt) -> Void)?

    /// The person's input around one prompt (a confirmation or a question), from the
    /// moment it is shown until the next command begins. The arbiter is the only owner of
    /// this state; Hands and the agent ask it.
    private struct Prompt {
        /// One recorded key or button event (movement is never recorded).
        struct Input: Equatable {
            enum Role: Equatable {
                /// A button down, a key down (not a repeat), a modifier going down, a scroll.
                case press
                /// An auto-repeat of a key that is held.
                case repeatKey
                /// A button or key going up.
                case release
            }
            var at: MonotonicInstant
            var kind: TapEvent.Kind
            var code: Int64
            var role: Role
            /// Arrival order: two presses with the same stamp are still two.
            var seq: UInt64 = 0
        }
        var shownAt: MonotonicInstant
        /// When the answer was received (T).
        var answeredAt: MonotonicInstant?
        /// Answered in the app's own UI (the pre-command window applies).
        var inApp = false
        /// Actions during the prompt other than the answering gesture count as using the Mac
        /// (a confirmation answered in the app). A question's earlier input does not count.
        var countsBefore = true
        /// The pre-command window: answered in the app, the next command has not begun.
        var window = false
        /// Every key and button event stamped at or after `shownAt`, in arrival order.
        var inputs: [Input] = []
        /// The answering gesture, fixed when the answer is judged (after the tap sync): the
        /// newest press at or before T, at most `answerGestureMs` before it. Nil: the answer
        /// came without one (an Accessibility press), so nothing is excused.
        var gesture: Input?
        /// Presses that gave an answer refused as too soon (the second click of a
        /// double-click): excused, never counted.
        var refused: [Input] = []
        /// Keys and buttons held at an answer given elsewhere: their ups and repeats belong to it.
        var heldKeys: Set<Int64> = []
        var heldButtons: Set<Int64> = []
        var heldFlags: CGEventFlags = []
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
    /// and every key and button event is recorded with its own stamp. Refused (false, the
    /// record is kept) while the last answer's window is open and the person acted in it:
    /// a new prompt never takes the place of a window in which the person used the Mac.
    @discardableResult
    public func beginPrompt(at: MonotonicInstant) -> Bool {
        lock.withLock {
            if let p = prompt, p.window, p.acted { return false }
            engaged = true
            prompt = Prompt(shownAt: at)
            return true
        }
    }

    /// The answer was received at `at` (T). Call it once every event before T has been
    /// classified (`InputExecutor` syncs with the tap first); `synced` false says that could
    /// not be made sure, and an answer in the app then counts as the person having acted.
    ///
    /// In the app (`inApp`): the answering gesture is the newest press (button or key down)
    /// at or before T, no more than `answerGestureMs` before it; it is fixed from now on.
    /// If that press (or T, without one) came within `repeatedAnswerMs` of the previous
    /// answer in the app, the answer is refused (`.tooSoon`): nothing changes but that the
    /// press is excused, and the prompt stays open. Otherwise the latch is cleared, the
    /// pre-command window opens, and the gesture (with its up, its repeats and drags while
    /// its button is held) is excused and starts no quiet period. The person acted if any
    /// other key or button event counts: a press, a repeat or an up after T, or (with
    /// `countsBefore`) a press or repeat during the prompt.
    ///
    /// Elsewhere (a terminal, voice, code): everything up to T, and the ups and repeats of
    /// keys and buttons held at T, belong to the answer and are not counted; the latch is
    /// cleared and Hands keeps watching, so other input after T is a takeover.
    @discardableResult
    public func answered(at t: MonotonicInstant, inApp: Bool, countsBefore: Bool, synced: Bool = true) -> PromptAnswer {
        lock.withLock {
            var p = prompt ?? Prompt(shownAt: t)
            var gesture: Prompt.Input?
            if inApp {
                let oldest = t.nanoseconds &- UInt64(max(0, configuration.answerGestureMs)) * 1_000_000
                gesture = p.inputs.filter {
                    $0.role == .press && ($0.kind == .mouseDown || $0.kind == .keyDown) && $0.at <= t && $0.at.nanoseconds >= oldest
                        && !p.refused.contains($0)
                }.max { ($0.at, $0.seq) < ($1.at, $1.seq) } // the newest; of two with one stamp, the later
                if synced, let last = lastInAppAnswer,
                   (gesture?.at ?? t).nanoseconds < last.nanoseconds &+ UInt64(max(0, configuration.repeatedAnswerMs)) * 1_000_000 {
                    if let gesture { p.refused.append(gesture) }
                    prompt = p
                    return .tooSoon
                }
            }
            latched = false
            p.answeredAt = t
            p.inApp = inApp
            p.countsBefore = countsBefore
            guard inApp else {
                engaged = true
                p.window = false
                p.acted = false
                p.gesture = nil
                p.heldKeys = Set(userKeys.keys)
                p.heldButtons = Set(userButtons.keys)
                p.heldFlags = userFlags
                prompt = p
                return .clean
            }
            lastInAppAnswer = t
            engaged = false
            p.window = true
            p.gesture = gesture
            let others = p.inputs.filter { Self.counts($0, in: p) }
            p.acted = !synced || others.contains { $0.at > t } || (countsBefore && others.contains { $0.at <= t })
            if !p.acted {
                // The answer starts no quiet period; input stamped after it still does.
                if let x = lastPointer, x <= t { lastPointer = nil }
                if let x = lastClick, x <= t { lastClick = nil }
                if let x = lastKeyboard, x <= t { lastKeyboard = nil }
            }
            prompt = p
            return p.acted ? .acted : .clean
        }
    }

    /// An answer at `t` is refused by the agent (it came too soon after the prompt appeared):
    /// the press that gave it (as `answered` would choose it) is excused from now on, so it
    /// never counts against a later answer. Nothing else changes; the prompt stays open.
    public func refuseAnswer(at t: MonotonicInstant) {
        lock.withLock {
            guard var p = prompt else { return }
            let oldest = t.nanoseconds &- UInt64(max(0, configuration.answerGestureMs)) * 1_000_000
            if let g = p.inputs.filter({
                $0.role == .press && ($0.kind == .mouseDown || $0.kind == .keyDown) && $0.at <= t && $0.at.nanoseconds >= oldest
                    && !p.refused.contains($0)
            }).max(by: { ($0.at, $0.seq) < ($1.at, $1.seq) }) {
                p.refused.append(g)
            }
            prompt = p
        }
    }

    /// Opens a pre-command window at `at` with nothing excused (after the agent dropped its
    /// plan and took a fresh frame): any key or button event after `at` means the person acted.
    public func openWindow(at: MonotonicInstant) {
        lock.withLock {
            latched = false
            engaged = false
            prompt = Prompt(shownAt: at, answeredAt: at, inApp: true, countsBefore: false, window: true)
        }
    }

    /// Ends any prompt and window (the run ended or starts): nothing latched or watched.
    public func closePrompt() {
        lock.withLock {
            prompt = nil
            lastInAppAnswer = nil
            latched = false
            engaged = false
        }
    }

    /// One locked step: in the window, refuse if the person acted, else close the window;
    /// then engage. True if the command may begin. From here any real input is a takeover,
    /// and the gesture is never reassigned: a late press stamped before the answer that is
    /// not the gesture latches like any other.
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

    // MARK: Tap sync

    /// The newest tap-sync marker the tap reported.
    public var lastMarkerSeen: Int64? { lock.withLock { markerSeen } }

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

    /// The key or button event `e` as the prompt records it (nil for movement and for a
    /// modifier going up). Call before `userFlags` is updated.
    private func input(_ e: TapEvent) -> Prompt.Input? {
        let code = e.kind == .mouseDown || e.kind == .mouseUp ? e.button : e.keyCode
        if isAction(e) { return Prompt.Input(at: e.at, kind: e.kind, code: code, role: .press) }
        switch e.kind {
        case .keyDown: return Prompt.Input(at: e.at, kind: e.kind, code: code, role: .repeatKey)
        case .mouseUp, .keyUp: return Prompt.Input(at: e.at, kind: e.kind, code: code, role: .release)
        default: return nil
        }
    }

    /// True if `i` is one of `press`'s own events: the press, its up, a repeat of its key.
    private static func belongs(_ i: Prompt.Input, to press: Prompt.Input) -> Bool {
        switch i.role {
        case .press: i == press
        case .repeatKey: press.kind == .keyDown && i.code == press.code && i.at >= press.at
        case .release:
            i.at >= press.at && i.code == press.code
                && ((i.kind == .mouseUp && press.kind == .mouseDown) || (i.kind == .keyUp && press.kind == .keyDown))
        }
    }

    /// Whether `i` is the answering gesture's (or a refused press's) own event.
    private static func excusedAsAnswer(_ i: Prompt.Input, in p: Prompt) -> Bool {
        if let g = p.gesture, belongs(i, to: g) { return true }
        return p.refused.contains { belongs(i, to: $0) }
    }

    /// Whether `i` counts as the person using the Mac around a prompt answered in the app.
    /// Presses and repeats count from when the prompt was shown; ups only after the answer
    /// (an up whose down came earlier and was not the gesture: a drag dropped after it).
    private static func counts(_ i: Prompt.Input, in p: Prompt) -> Bool {
        guard i.at >= p.shownAt, !excusedAsAnswer(i, in: p) else { return false }
        if i.role == .release { return p.answeredAt.map { i.at > $0 } ?? false }
        return true
    }

    private func classifyLocked(_ e: TapEvent) -> (TapClassification, UserInterrupt?) {
        if e.userData == EventTag.value { return (.ours, nil) }
        if EventTag.isMarker(e.userData) {
            markerSeen = e.userData
            return (.ours, nil)
        }
        if (e.kind == .mouseMoved || e.kind == .mouseDragged), let p = agentPointer,
           hypot(e.location.x - p.x, e.location.y - p.y) <= configuration.jitterTolerance {
            return (.jitter, nil)
        }
        if e.kind == .other { return (.ignored, nil) }

        // Around a prompt: record key and button events with their own stamps and decide what they mean.
        var startsQuiet = true
        var becameActed = false
        var excused = false
        var countedUp = false
        if var p = prompt {
            var i = input(e)
            inputSeq &+= 1
            i?.seq = inputSeq
            if let i, i.at >= p.shownAt {
                p.inputs.append(i)
                if p.inputs.count > 128 { p.inputs.removeFirst(p.inputs.count - 128) }
            }
            if let t = p.answeredAt {
                if p.inApp {
                    if let i {
                        let counted = Self.counts(i, in: p) && (i.at > t || p.countsBefore)
                        excused = !counted
                        if counted, p.window { becameActed = !p.acted; p.acted = true }
                        countedUp = counted && i.role == .release
                    } else if e.kind == .mouseDragged, let g = p.gesture, g.kind == .mouseDown, userButtons[g.code] != nil {
                        excused = true // dragging with the answering click's button still down
                    }
                } else if e.at <= t {
                    excused = true
                } else if let i {
                    if i.role != .press { excused = i.kind == .mouseUp ? p.heldButtons.contains(i.code) : p.heldKeys.contains(i.code) }
                } else if e.kind == .flagsChanged {
                    // A modifier held at the answer going up.
                    let now = CGEventFlags(rawValue: e.flagsRaw).intersection(Self.modifierMask)
                    excused = !p.heldFlags.isEmpty && now.isSubset(of: p.heldFlags)
                }
                if excused || (e.at <= t && !p.acted) { startsQuiet = false }
            }
            prompt = p
        }
        let action = isAction(e)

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
            emits = countedUp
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
            emits = countedUp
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
        if action { lastAction = e.at }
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
