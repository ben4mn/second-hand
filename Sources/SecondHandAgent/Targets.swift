import CoreGraphics
import Foundation
import SecondHandCore

// Where input would go, by identity, for the last-moment check of a command that waited
// for the user (docs/agent-loop.md, "Answers and the user's input").

/// An opaque handle on one Accessibility element. Two tokens are equal only for the same
/// element (the runtime wraps the element itself, compared with `CFEqual`), never because
/// two elements have the same text.
public struct TargetToken: Hashable, @unchecked Sendable {
    private let base: AnyHashable
    public init<H: Hashable>(_ base: H) { self.base = AnyHashable(base) }
}

/// What input at a point, or keyboard input, would reach now.
public struct TargetIdentity: Hashable, Sendable {
    /// The app (process id) the element belongs to.
    public var pid: Int32?
    /// The app in front.
    public var frontmostPID: Int32?
    /// The element under the point, or the one with keyboard focus. Nil: Accessibility gave none.
    public var element: TargetToken?
    /// The element's window.
    public var window: TargetToken?
    /// The element belongs to Second Hand itself (its HUD or a panel). Never a target.
    public var isOwnProcess: Bool
    /// For the model's focus line: the app's name, the element's role description ("text
    /// area") and its title. Never its value.
    public var appName: String?
    public var roleDescription: String?
    public var title: String?

    public init(pid: Int32? = nil, frontmostPID: Int32? = nil, element: TargetToken? = nil, window: TargetToken? = nil,
                isOwnProcess: Bool = false, appName: String? = nil, roleDescription: String? = nil, title: String? = nil) {
        self.pid = pid
        self.frontmostPID = frontmostPID
        self.element = element
        self.window = window
        self.isOwnProcess = isOwnProcess
        self.appName = appName
        self.roleDescription = roleDescription
        self.title = title
    }
}

/// Looks up `TargetIdentity`s (the runtime wires the Accessibility API).
public protocol TargetIdentifying: Sendable {
    /// The element under `point` (screen points), or with nil the element with keyboard
    /// focus. Nil if nothing is known, not even the frontmost app.
    func identity(at point: CGPoint?) async -> TargetIdentity?
}

/// What Hands' arbiter decided about an answer (`InterruptLatch.answered`).
public enum LatchAnswer: Hashable, Sendable {
    /// Nothing but the answering gesture around the prompt.
    case clean
    /// The person used the Mac around the prompt (or Hands could not be sure they did not).
    case acted
    /// Refused: given in the app with a press that came right after the previous answer
    /// (the second click of a double-click). The prompt stays up.
    case tooSoon
}

/// What became of an answer (`AgentLoop.confirm(id:approved:source:)`,
/// `AgentLoop.answer(id:text:source:)`). The UI may ignore it.
public enum AnswerResult: Hashable, Sendable {
    /// The loop took the answer.
    case accepted
    /// Not the prompt the loop waits on (answered already, replaced, or the run ended).
    case notPending
    /// Refused because it was given in the app with a press within 500 ms of the previous
    /// answer (`ArbiterConfiguration.repeatedAnswerMs`): the second click of a double-click.
    /// The prompt stays up and waits for a deliberate answer.
    case tooSoon
}

/// What input would hit when a prompt was raised: check A's reference for the commands it
/// holds (the approved command, later commands of the same turn, held keys pressed again).
struct PromptRecord: Sendable {
    /// The newest frame when the record was taken.
    var frame: FrameID?
    /// Changes near a target count from `frame` up to this frame (set once input runs
    /// after the prompt: as in the turn's own stale check, the agent's own input changes
    /// the screen by design). Nil: up to now.
    var pixelsUntil: FrameID?
    /// False for a record carried into the next turn (its frame is older than that turn's).
    var checksPixels = true
    /// Keyboard commands are held to `focus` until a click, a drag or keyboard input ran
    /// after the prompt (from then on the focus is where the agent put it).
    var guardsFocus = true
    var focus: TargetIdentity?
    /// Without a `TargetIdentifying`: the focus as an `ActionContext` (role and text).
    var focusContext: ActionContext?
    /// The reviewed command's points (a drag's two ends) and what was under them.
    var points: [CGPoint] = []
    var pointTargets: [TargetIdentity?] = []
    var pointContexts: [ActionContext?] = []

    /// The index of the recorded point at `p`, if it was looked up.
    func index(of p: CGPoint) -> Int? { points.firstIndex { hypot($0.x - p.x, $0.y - p.y) < 1 } }
}

/// Where keyboard input goes, as rule 2 of "see before you type" compares it: the app
/// (process) and window of the focused element. Without an element (or a window), the
/// app alone (the frontmost app's pid when there is no element).
struct FocusKey: Equatable, Sendable {
    var pid: Int32?
    var window: TargetToken?

    /// Nil for Second Hand's own UI, which keyboard input never goes to.
    init?(_ t: TargetIdentity?) {
        guard let t else { pid = nil; window = nil; return }
        if t.isOwnProcess { return nil }
        if t.element != nil {
            pid = t.pid ?? t.frontmostPID
            window = t.window
        } else {
            pid = t.frontmostPID
            window = nil
        }
    }

    /// True if input may go to `now`, given that it may go here: the same app and window,
    /// or the same app when either side has no window.
    func admits(_ now: FocusKey) -> Bool {
        if let w = window, let nw = now.window { return pid == now.pid && w == nw }
        return pid == now.pid
    }
}

/// The target of a command check A refused, to notice the same refusal twice in a row.
struct RefusedTarget: Sendable {
    var verb: String
    var point: CGPoint?

    func matches(_ other: RefusedTarget, radius: Double) -> Bool {
        guard verb == other.verb else { return false }
        switch (point, other.point) {
        case (nil, nil): return true
        case let (a?, b?): return hypot(a.x - b.x, a.y - b.y) <= radius
        default: return false
        }
    }
}
