import SecondHandCore
import SecondHandProtocol
import SecondHandSafety

// Phase 1 outline of the coordinator. The state machine is real and tested; the
// pipeline that drives it (model events -> parser -> safety -> executor) lands in
// Phase 4. See docs/agent-loop.md.

/// Why the agent waits for the user.
public enum UserWait: Hashable, Sendable {
    /// An `ask` command: the answer goes into the next turn.
    case question(String)
    /// A `confirm` command or a policy `.confirm`: approval resumes the queue.
    case confirmation(String)
}

/// Why the agent is paused.
public enum PauseReason: Hashable, Sendable {
    case userInterrupt(UserInterrupt.Kind)
    case error(String)
}

/// Agent loop states.
public enum AgentState: Hashable, Sendable {
    /// No task.
    case idle
    /// A turn was sent; no command from it has arrived yet.
    case thinking
    /// Commands are executing. The model may still be streaming the same turn.
    case acting
    /// Blocked on `ask` or `confirm`.
    case waitingForUser(UserWait)
    /// Stopped by user input or an error; resumes only on request.
    case paused(PauseReason)

    /// True while the agent may post synthetic input or call the model.
    public var isActive: Bool {
        switch self {
        case .thinking, .acting: true
        default: false
        }
    }
}

/// Inputs to the state machine.
public enum AgentEvent: Hashable, Sendable {
    /// The user gave a task or follow-up.
    case userMessage(String)
    /// The first command of the current turn arrived from the parser.
    case firstCommand
    /// The model finished its turn and every command from it has a receipt.
    /// `done` is true if a `done` command ran.
    case turnDrained(done: Bool)
    /// An `ask`, `confirm`, or policy confirmation was reached.
    case needsUser(UserWait)
    /// The user answered an `ask`.
    case userAnswered(String)
    /// The user approved or declined a confirmation.
    case userConfirmed(approved: Bool)
    /// Real user input (from `ActionExecutor.userInterrupts`).
    case userInterrupted(UserInterrupt.Kind)
    /// The user asked to continue after a pause.
    case resume
    /// Kill switch or the user cancelled the task.
    case stop
    /// Unrecoverable provider or executor error.
    case failed(String)
}

extension AgentState {
    /// The transition table. Returns nil when the event does not apply in this state
    /// (the loop ignores it). See the table in docs/agent-loop.md.
    public func next(on event: AgentEvent) -> AgentState? {
        switch (self, event) {
        case (_, .stop):
            return .idle
        case (.idle, .userMessage), (.paused, .userMessage), (.paused, .resume):
            return .thinking
        case (.thinking, .userMessage), (.acting, .userMessage):
            return .thinking // new input interrupts the current turn and starts a new one
        case (.thinking, .firstCommand):
            return .acting
        case (.thinking, .turnDrained(let done)), (.acting, .turnDrained(let done)):
            return done ? .idle : .thinking
        case (.thinking, .needsUser(let w)), (.acting, .needsUser(let w)):
            return .waitingForUser(w)
        case (.waitingForUser(.question), .userAnswered):
            return .thinking
        case (.waitingForUser(.confirmation), .userConfirmed(let approved)):
            return approved ? .acting : .thinking
        case (.waitingForUser, .userMessage):
            return .thinking
        case (.thinking, .userInterrupted(let k)), (.acting, .userInterrupted(let k)), (.waitingForUser, .userInterrupted(let k)):
            // A keypress that answers a confirmation is consumed by the UI first;
            // only the stop gesture interrupts a wait.
            if case .waitingForUser = self, k != .doubleEscape { return nil }
            return .paused(.userInterrupt(k))
        case (.thinking, .failed(let m)), (.acting, .failed(let m)), (.waitingForUser, .failed(let m)):
            return .paused(.error(m))
        default:
            return nil
        }
    }
}

/// Everything the loop talks to, as protocols, so it never imports Capture or Input.
public struct AgentDependencies: Sendable {
    public var frames: any FrameSource
    public var executor: any ActionExecutor
    public var overlay: any OverlayRenderer
    public var model: any ModelSession
    public var safety: any SafetyPolicy
    public var context: (any ActionContextProvider)?
    public var clock: any TimeSource

    public init(frames: any FrameSource, executor: any ActionExecutor, overlay: any OverlayRenderer,
                model: any ModelSession, safety: any SafetyPolicy,
                context: (any ActionContextProvider)? = nil, clock: any TimeSource = SystemTimeSource()) {
        self.frames = frames
        self.executor = executor
        self.overlay = overlay
        self.model = model
        self.safety = safety
        self.context = context
        self.clock = clock
    }
}

/// Tunables the Phase 4 loop will honor.
public struct AgentSettings: Hashable, Sendable {
    /// Default timeout for `wait-change` without an argument.
    public var waitChangeTimeoutMs: Int = 3000
    /// Quiet period that counts as settled.
    public var settleQuietMs: Int = 120
    /// Longest `wait` honored.
    public var maxWaitMs: Int = 10_000
    /// Radius around a command's anchor used by the stale check, in screen points.
    public var staleRadiusPoints: Double = 48
    /// Image format sent to the model.
    public var encoding: ImageEncoding = .jpeg(quality: 0.7)

    public init() {}
}

/// The coordinator. Phase 1: owns the state machine only. Phase 4 adds `run`,
/// which wires model events through `ActionStreamParser`, `SafetyPolicy`, the
/// stale check and the executor, as described in docs/agent-loop.md.
public actor AgentLoop {
    public let dependencies: AgentDependencies
    public let settings: AgentSettings
    public private(set) var state: AgentState = .idle
    /// Every state change, in order. Single consumer.
    public nonisolated let stateChanges: AsyncStream<AgentState>
    private let stateContinuation: AsyncStream<AgentState>.Continuation

    public init(dependencies: AgentDependencies, settings: AgentSettings = AgentSettings()) {
        self.dependencies = dependencies
        self.settings = settings
        (stateChanges, stateContinuation) = AsyncStream.makeStream()
    }

    /// Applies an event. Returns the new state, or nil if the event was ignored.
    @discardableResult
    public func handle(_ event: AgentEvent) -> AgentState? {
        guard let next = state.next(on: event) else { return nil }
        state = next
        stateContinuation.yield(next)
        return next
    }
}
