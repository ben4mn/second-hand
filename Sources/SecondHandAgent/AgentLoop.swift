import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization

// The coordinator: model events -> parser -> stale check -> safety -> executor, with
// settle-based pacing between turns. See docs/agent-loop.md and docs/brain.md.

/// Why the agent waits for the user.
public enum UserWait: Hashable, Sendable {
    /// An `ask` command: the answer goes into the next turn.
    case question(String)
    /// A `confirm` command or a policy `.confirm`: approval resumes the queue.
    case confirmation(String)
    /// The user talked over the agent (voice). The task continues with what they say.
    case speech
    /// A session that stays open after `done` (`AgentSettings.staysOpenAfterDone`) waits for
    /// the user's next request. Not active: nothing is sent and the user's mouse and keyboard
    /// do nothing to the session; only a request, an end of the session (a double Escape, a
    /// stop, the end words) or the idle limit (`nextRequestIdleMs`) leaves it.
    case nextRequest
}

/// Names one question or confirmation the loop waits on. An answer counts only for the
/// prompt it names (`answer(id:text:)`, `confirm(id:approved:)`), so an answer meant for
/// one prompt can never approve the next. Unique across sessions.
public struct PromptID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init() { rawValue = UUID() }
    public var description: String { rawValue.uuidString }
}

/// Why the agent is paused.
public enum PauseReason: Hashable, Sendable {
    case userInterrupt(UserInterrupt.Kind)
    case error(String)
    /// The last-moment check refused the same command twice in a row: the input would go
    /// somewhere other than where it was reviewed (another app in front, focus elsewhere,
    /// something else under the target). The text says what to do, for the user.
    case targetChanged(String)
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
    /// The safety model's verdict closed a confirmation before the user answered it: a BLOCK
    /// (`allowed` false), or an ALLOW with `safetyModelMayAutoApprove`.
    case safetyReviewed(allowed: Bool)
    /// Real user input (from `ActionExecutor.userInterrupts`).
    case userInterrupted(UserInterrupt.Kind)
    /// The user started talking while the agent works (voice barge-in).
    case userSpeaking
    /// The user asked to continue after a pause.
    case resume
    /// Kill switch or the user cancelled the task.
    case stop
    /// Unrecoverable provider or executor error.
    case failed(String)
    /// The last-moment check refused the same command twice in a row.
    case targetChanged(String)
    /// A `done` was taken in a session that stays open after `done`: it waits for the next
    /// request.
    case requestDone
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
        case (.thinking, .requestDone), (.acting, .requestDone):
            return .waitingForUser(.nextRequest)
        case (.waitingForUser(.nextRequest), .userInterrupted):
            return nil // the loop ends the session itself on a double Escape; other input does nothing
        case (.thinking, .needsUser(let w)), (.acting, .needsUser(let w)):
            return .waitingForUser(w)
        case (.waitingForUser(.question), .userAnswered):
            return .thinking
        case (.waitingForUser(.confirmation), .userConfirmed(let approved)),
             (.waitingForUser(.confirmation), .safetyReviewed(let approved)):
            return approved ? .acting : .thinking
        case (.waitingForUser, .userMessage):
            return .thinking
        case (.thinking, .userSpeaking), (.acting, .userSpeaking):
            return .waitingForUser(.speech) // input stops; the loop listens until the utterance ends
        case (.waitingForUser(.speech), .resume):
            return .thinking // only noise was heard
        case (.thinking, .userInterrupted(let k)), (.acting, .userInterrupted(let k)), (.waitingForUser, .userInterrupted(let k)):
            // A keypress that answers a confirmation is consumed by the UI first;
            // only the stop gesture interrupts a wait.
            if case .waitingForUser = self, k != .doubleEscape { return nil }
            return .paused(.userInterrupt(k))
        case (.thinking, .failed(let m)), (.acting, .failed(let m)), (.waitingForUser, .failed(let m)):
            return .paused(.error(m))
        case (.thinking, .targetChanged(let m)), (.acting, .targetChanged(let m)), (.waitingForUser, .targetChanged(let m)):
            return .paused(.targetChanged(m))
        default:
            return nil
        }
    }
}

/// Everything the loop talks to, as protocols, so it never imports Capture or Input.
///
/// Sessions must already be started (`ModelSession.start`) with their role's system
/// prompt (`AgentPrompts.system(for:coordinateSpace:)`); the loop only sends turns.
public struct AgentDependencies: Sendable {
    public var frames: any FrameSource
    public var executor: any ActionExecutor
    public var overlay: any OverlayRenderer
    /// The actor session.
    public var model: any ModelSession
    public var safety: any SafetyPolicy
    public var context: (any ActionContextProvider)?
    /// Every timed wait goes through this clock (an `AgentClock` in tests).
    public var clock: any TimeSource
    /// Sessions for planner, watcher and safety. A missing role falls back to the actor
    /// session (`model`), between actor turns.
    public var roles: [ModelRole: any ModelSession]
    /// Where every command and receipt is recorded.
    public var audit: (any AuditSink)?
    /// Hands' interrupt latch, for an executor that has one (the runtime wires
    /// `InputExecutor`). Nil: the executor has no latch to keep watching or clear.
    public var latch: (any InterruptLatch)?
    /// Element identities for the last-moment check (the runtime wires Accessibility).
    /// Nil: the check compares `context` lookups (role and text) instead.
    public var targets: (any TargetIdentifying)?
    /// Starts apps for `open-app` (the runtime wires the workspace). Nil: `open-app` fails.
    public var launcher: (any AppLauncher)?
    /// The element list of the front window, for every actor turn, and where its elements are
    /// at click time (`click eN`). The runtime wires Accessibility. Nil: no list, and a click by
    /// id is not run.
    public var elements: (any ElementSource)?

    public init(frames: any FrameSource, executor: any ActionExecutor, overlay: any OverlayRenderer,
                model: any ModelSession, safety: any SafetyPolicy,
                context: (any ActionContextProvider)? = nil, clock: any TimeSource = SystemTimeSource(),
                roles: [ModelRole: any ModelSession] = [:], audit: (any AuditSink)? = nil, latch: (any InterruptLatch)? = nil,
                targets: (any TargetIdentifying)? = nil, launcher: (any AppLauncher)? = nil, elements: (any ElementSource)? = nil) {
        self.frames = frames
        self.executor = executor
        self.overlay = overlay
        self.model = model
        self.safety = safety
        self.context = context
        self.clock = clock
        self.roles = roles
        self.audit = audit
        self.latch = latch
        self.targets = targets
        self.launcher = launcher
        self.elements = elements
    }

    /// The session for `role`: its own, or the actor's.
    public func session(for role: ModelRole) -> any ModelSession {
        role == .actor ? model : (roles[role] ?? model)
    }
}

/// Hands' view of the person around a wait for the user (the runtime adapts
/// `InputExecutor`). Hands' arbiter owns this state; the loop only asks. Nothing here
/// releases held input.
public protocol InterruptLatch: Sendable {
    /// A prompt appears at `at`: real input from now on latches, and every key and button
    /// event is recorded with its own stamp. False: refused, because the last answer's window
    /// is open and the person acted in it (the loop re-plans instead).
    func promptShown(at: MonotonicInstant) async -> Bool
    /// The answer was received at `at`. In the app: Hands first makes sure every event
    /// before `at` was seen, then opens the pre-command window and excuses the answering
    /// gesture; with `countsBefore`, any other action during the prompt means the person
    /// acted. A press right after the previous answer is refused (`.tooSoon`). Elsewhere:
    /// input up to `at` is not counted and input after it is a takeover.
    func answered(at: MonotonicInstant, inApp: Bool, countsBefore: Bool) async -> LatchAnswer
    /// A pre-command window with nothing excused (after a re-plan's fresh frame).
    func openWindow(at: MonotonicInstant) async
    /// Ends any prompt and window: nothing latched or watched.
    func closePrompt() async
    /// In the window: whether the person acted. Nil when no window is open.
    func windowActed() async -> Bool?
    /// Waits for the person's quiet periods to pass. False if they never did or Hands stopped.
    func waitForQuiet() async -> Bool
    /// Presses a held key again without beginning the next command (the window stays open).
    func restore(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt
    /// True while Hands holds any key or button.
    func isHolding() async -> Bool
    /// True while a takeover is latched (real input stopped Hands and was not handled yet).
    func isLatched() async -> Bool
    /// One locked step for a command the loop runs itself (`open-app`): in the window,
    /// refuse if the person acted, else close it; then watch, so any input is a takeover.
    func beginCommand() async -> Bool
    /// An answer at `at` is refused (it came too soon after the prompt appeared): after Hands
    /// caught up with the tap, the press that gave it is excused, so it never counts against
    /// a later answer. The prompt stays open.
    func refuseAnswer(at: MonotonicInstant) async
    /// The next keyboard command Hands runs is checked with `guard` after Hands' own lookup and
    /// before each chunk it posts; false stops it (`failed: Focus moved, so I looked again.`).
    func armFocusGuard(_ guard: @escaping @Sendable () async -> Bool) async
}

/// How the user gave an answer. Only the first kind excuses mouse and keyboard input.
public enum AnswerSource: String, Hashable, Sendable {
    /// With the mouse or keyboard in the app's own UI (the HUD) or at its terminal. Hands
    /// saw that input: it gave the answer and is not a takeover.
    case userInterface
    /// Spoken. Mouse or keyboard input while the user talked did not give the answer.
    case voice
    /// By code or a policy (CLI `--on-confirm approve|deny`, tests). No input gave the answer.
    case programmatic
    /// Typed at a terminal (CLI `--on-confirm ask`). What was typed or clicked up to the
    /// answer is the answering act; input after it is a takeover. Focus is then on the
    /// terminal, so an approved key command only runs if the last-moment check finds focus
    /// as reviewed.
    case terminal
}

/// How the loop paces itself.
public enum LoopMode: String, Hashable, Sendable, Codable {
    /// Execute each command as soon as it is parsed; wait for the screen to settle.
    case streaming
    /// Baseline for A/B benchmarks: wait for the whole reply, run it, sleep a fixed
    /// pause, take a fresh frame. Same models, prompts and image sizes.
    case classic
}

/// When the planner role is consulted.
public enum PlanningMode: String, Hashable, Sendable, Codable {
    /// Only if a planner session is configured.
    case auto
    /// Always (an unset planner falls back to the actor).
    case always
    case never
}

/// Tunables.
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

    public var mode: LoopMode = .streaming
    /// Classic mode: the fixed pause after actions (and for `wait-change`).
    public var classicPauseMs: Int = 1000
    /// After a turn's actions, how long to wait for the screen to start changing
    /// before taking the next frame anyway.
    public var turnChangeTimeoutMs: Int = 300
    /// After a turn's actions, the longest total wait for the screen to settle.
    public var turnSettleTimeoutMs: Int = 800
    /// Type `type` lines as they stream in.
    public var instantTyping: Bool = true
    /// Turns per task before the loop pauses.
    public var maxTurns: Int = 50
    /// Turns in a row without any screen change before the watcher classifies progress.
    public var stallTurns: Int = 3
    /// Failed turns in a row before the planner is asked for a new plan.
    public var failedTurnsBeforePlanning: Int = 2
    public var planning: PlanningMode = .auto
    /// Ask the planner before the first turn and wait for its plan. Off by default: the
    /// actor starts at once, and a plan made ahead (voice) is used only if it is already
    /// complete. Recovery planning after failed turns runs either way.
    public var planFirst: Bool = false
    /// Ask the watcher to confirm `done` from a fresh frame (every `done`, and always one
    /// written in the same turn as input). Off by default: no watcher call; a `done` is taken
    /// when the model has seen a picture after the last input that ran (`doneUnseen`).
    public var verifyDone: Bool = false
    /// Without `verifyDone`: take a `done` at once when no input by coordinates ran in its turn
    /// (keys, typing, `open-app` and clicks on listed elements only), as before. Off by
    /// default: a `done` in the same turn as any input waits for the next picture. On is
    /// faster by one model call, but a wrong result can be reported as done. The actor's
    /// prompt says which rule holds (`AgentPrompts.system(for:coordinateSpace:doneUnseen:)`).
    public var doneUnseen: Bool = false
    /// With `verifyDone`: skip the check when the turn that wrote `done` ran no input and
    /// the screen has not changed since the frame the actor saw (it judged the current
    /// screen itself). Off, so with `verifyDone` every `done` is checked.
    public var verifyDoneOnlyWhenUnseen: Bool = false
    /// Times the watcher may reject `done`: the next `done` then ends the run without another
    /// check, as done but not confirmed, with the watcher's last reason.
    public var maxDoneRejections: Int = 2
    /// STUCK verdicts on a stall in one run before it ends as failed (`CheckWording.noProgress`).
    public var maxStuckVerdicts: Int = 2
    /// Let the safety model approve a flagged command without asking the user.
    public var safetyModelMayAutoApprove: Bool = false
    /// The user's own words for the request that runs (its text and what they added by voice,
    /// never the screen's or the model's words, never an earlier request) go to the safety
    /// policy, which may let them approve a send, a delete or a publish it would have asked
    /// about (`SafetyVerdict.allowedByRequest`): no prompt and no safety-model call. Never a
    /// payment, a transfer, credential-like text or a block; a model-written `confirm` still
    /// asks. Off, every such command asks as before. The actor's prompt says so too
    /// (`AgentPrompts.system(for:coordinateSpace:doneUnseen:staysOpen:requestCanApprove:)`).
    public var requestCanApprove: Bool = true
    /// Retries of a turn that failed with a retryable error before anything ran.
    public var maxTurnRetries: Int = 2
    /// An empty reply (no text at all; reasoning does not count) is a passing server fault:
    /// the same turn is sent again at once, this many more times, without a new turn number.
    public var emptyReplyRetries: Int = 2
    /// This many turns in a row without a command end the run as failed
    /// (`ReplyWording.noCommandFailure`), long before the turn limit.
    public var noCommandTurnsLimit: Int = 3
    /// Longest wait for a watcher, safety or planner reply.
    public var roleTimeoutMs: Int = 5000
    /// Actor turns: the longest wait from `send` to the stream's first event. Then the
    /// request is cancelled and the turn fails with a retryable error (resent at once if no
    /// input ran). 0 turns the limit off.
    public var firstByteTimeoutMs: Int = 8000
    /// `firstByteTimeoutMs` for an actor on this machine (`ProviderCapabilities.isLocal`):
    /// a cold model load can take a long time.
    public var localFirstByteTimeoutMs: Int = 120_000
    /// Actor turns: the longest gap between two stream events once the first arrived.
    /// Handled like `firstByteTimeoutMs`. 0 turns the limit off. Neither limit counts the
    /// provider's own backoff before a resend (`ModelEvent.retrying`).
    public var streamIdleTimeoutMs: Int = 30_000
    /// After an `.interrupted` receipt, the longest wait for the matching `UserInterrupt`
    /// (it says which kind). Input is already released by then.
    public var interruptEventGraceMs: Int = 2000
    /// After a stop, how long the model gets to end its turn before the loop stops
    /// waiting for it. Input is already released by then.
    public var stopGraceMs: Int = 300
    /// After the user starts talking over the agent, the longest wait for the utterance
    /// to end. Then the task carries on as if only noise was heard.
    public var maxSpeechWaitMs: Int = 30_000
    /// After an answer given in the app, the next command, prompt or re-pressed key waits
    /// at least this long from the answer (then for the person's quiet periods). Pointer
    /// movement meanwhile only delays; a click, key or scroll re-plans.
    public var answerHoldMs: Int = 400
    /// The last-moment check of a keyboard command waits up to this long for keyboard focus
    /// to leave Second Hand's own UI (the HUD keeps it a moment after an answer).
    public var ownFocusWaitMs: Int = 500
    /// After a click, how long the next keyboard command waits (from the click) for keyboard
    /// focus to arrive at the clicked element; if it does not, that keyboard input waits for a
    /// new frame.
    public var clickFocusWaitMs: Int = 500
    /// After a click, when the next keyboard command types, how long (from the click) it waits
    /// for the focus to land on something that takes typing and stay there for two reads in a
    /// row (a web page's text area gets the focus a moment after the click; until then the page,
    /// an ancestor of it, has it). As long as a turn's settle wait by default.
    public var clickTypingFocusWaitMs: Int = 800
    /// After Tab, how long the loop waits for the focus to settle; after Return, Enter, Space
    /// or Escape, how long before the next keyboard command reads the focus again (rule 1).
    public var keyFocusWaitMs: Int = 150
    /// After a shortcut with Command (rule 2), the longest wait for the focus to settle before
    /// the next keyboard command; after `open-app` (rule 3), the longest wait for the app's
    /// focus. Both end as soon as the focus is there.
    public var shortcutFocusWaitMs: Int = 500
    /// After such a shortcut, when the next command is `type` and the settled focus takes no
    /// typing (a new window whose text area is not focused yet): the loop keeps reading the
    /// focus every 30 ms until an element that takes typing has it in the working app, up to
    /// this long after the shortcut, then decides as rule 2 says.
    public var shortcutTypeWaitMs: Int = 1000
    /// A click is held back when the element under it belongs to another regular app and the
    /// point lies outside the working app's focused window, by no more than this many points
    /// (a near miss that would bring the other app to the front). Farther away it runs. Only
    /// clicks by coordinates: a click by id is located first.
    public var nearMissPoints: Double = 40
    /// Every actor turn carries the element list of the front window (`TurnInput.elements`),
    /// read beside the picture's encode, and `click eN` clicks by id (docs/agent-loop.md, "The
    /// element list in a turn"). Off, or without an element source, a turn has no list and a
    /// click by id is not run.
    public var elementList: Bool = true
    /// The element list's time budget and element cap (`ElementSource.snapshot`).
    public var elementListBudgetMs: Int = ElementSnapshotDefaults.budgetMs
    public var elementListMaxElements: Int = ElementSnapshotDefaults.maxElements
    /// One Accessibility call at the live source's messaging timeout (0.15 s). The request
    /// waits for the list at most `elementListBudgetMs` plus this, from when the read started;
    /// then it goes without one.
    public var elementListCallMs: Int = 150
    /// `open-app`: the longest wait for the app to be in front with a window on screen.
    public var openAppWaitMs: Int = 5000
    /// `open-app`: if the app is not in front this long after the workspace was asked, the
    /// loop brings it forward another way (`AppLauncher.activate`), until that is done once.
    public var openAppActivateMs: Int = 500
    /// An answer given with the pointer or keyboard (in the app or at a terminal) that arrives
    /// sooner than this after the prompt appeared is refused (`AnswerResult.tooSoon`): nobody
    /// reads a prompt that fast. Spoken and programmatic answers are exempt.
    public var promptMinVisibleMs: Int = 500
    /// Identifies this run in the audit log.
    public var sessionID: String = UUID().uuidString
    /// Where the loop writes one timing line per turn (`TimingLog`); nil writes none. The app
    /// sets it (`AppSettings.agentSettings(for:)`); the CLI has `--latency-json` instead.
    public var timingLogDirectory: URL?
    /// One run is one conversation: when a `done` is taken, the loop reports the finished
    /// request (`AgentUpdate.requestFinished`) and waits for the user's next request
    /// (`UserWait.nextRequest`) with the same model sessions, instead of returning. The run
    /// ends as `.done` with the last request's result when the conversation ends
    /// (`endConversation()`, `stop()` while waiting, a double Escape, the end words, or
    /// `nextRequestIdleMs`). Off by default: a `done` ends the run, as before. The actor's
    /// prompt must say so too (`AgentPrompts.system(for:coordinateSpace:doneUnseen:staysOpen:)`).
    public var staysOpenAfterDone: Bool = false
    /// With `staysOpenAfterDone`: how long the loop waits for the next request before the
    /// session ends, from when it starts waiting. Held while the user speaks; started again
    /// when an utterance ends with nothing to act on, and by `restartIdleClock()`.
    public var nextRequestIdleMs: Int = 120_000
    /// A request whose whole text matches the quick-request grammar (`QuickRequests`: open an
    /// app, press a key, scroll, or a short chain of them) is run by the loop itself, with no
    /// model call, through the same path as a model-written command (docs/agent-loop.md,
    /// "Quick requests"). Off: every request goes to the model (the CLI's `--no-quick`).
    public var quickRequests: Bool = true

    public init() {}
}

/// How a run ended.
public enum RunOutcome: Hashable, Sendable {
    /// `done` ran. `verified`: the watcher's verdict (nil when no check ran or it gave none).
    case done(summary: String, verified: Bool?)
    case paused(PauseReason)
    case stopped
    /// Grade F setup without "Run anyway".
    case blockedByReadiness(String)
}

/// A wait the loop is in between turns, so the UI can say what it is for.
public enum AgentActivity: String, Hashable, Sendable {
    /// The planner writes the plan before the first turn (`planFirst`).
    case planning
    /// The watcher checks a `done` against the screen.
    case checkingResult
    /// The watcher classifies a stall, or the planner writes a new plan after failed turns.
    case recovering
}

/// Things the UI shows while the agent works.
public enum AgentUpdate: Hashable, Sendable {
    case turnStarted(Int)
    case thought(String)
    case say(String)
    /// An `ask`: answer with `answer(id:text:)`.
    case question(String, id: PromptID)
    /// A confirmation: answer with `confirm(id:approved:)`.
    case confirmationNeeded(reason: String, id: PromptID)
    case receipt(Receipt)
    case warning(String)
    case plan(String)
    case watcher(String)
    case turnFinished(Int, TokenUsage)
    /// A wait started (non-nil) or ended (nil).
    case activity(AgentActivity?)
    /// The reply had no command (`ReplyWording.line` says it in a log).
    case noCommand(NoCommandReply)
    /// A line of the reply that would have been a command did not parse (`invalidArguments`,
    /// `lineTooLong`), so nothing after it in the turn ran. Sent when it is found.
    case parseIssue(ParseIssue)
    /// With `staysOpenAfterDone`: a request ended in a `done` that was taken, with the summary
    /// and the watcher's verdict as `RunOutcome.done` gives them. Once per request, in order.
    case requestFinished(summary: String, verified: Bool?)
    /// With `staysOpenAfterDone`: the loop waits for the next request (`UserWait.nextRequest`).
    /// Not sent when a request given earlier is waiting to start.
    case waitingForNextRequest
    /// With `staysOpenAfterDone`: the next request started; its number in the session (2, 3,
    /// ...), its text and how it was given.
    case requestStarted(number: Int, text: String, source: AnswerSource)
    /// The loop runs the request itself, with no model call (`AgentSettings.quickRequests`):
    /// the local step with this number started. It comes instead of `turnStarted` for that
    /// step; its commands, receipts and the request's end follow as for a model's turn.
    case quickRequest(turn: Int)
    /// A command the safety rules would have asked about runs without a prompt: the request's
    /// own words asked for it (`SafetyVerdict.allowedByRequest`, `AgentSettings.requestCanApprove`).
    /// Once per command, by its seq; no text (the audit's reason is fixed text too).
    case approvedByRequest(seq: Int)
}

/// The coordinator. Drives turns on the actor session and executes each command as
/// soon as the parser emits it, while the model is still streaming.
public actor AgentLoop {
    public nonisolated let dependencies: AgentDependencies
    public nonisolated let settings: AgentSettings
    public private(set) var state: AgentState = .idle
    /// The question or confirmation the loop waits on now; nil when it waits on none.
    public private(set) var pendingPromptID: PromptID?
    /// Every state change, in order. Single consumer.
    public nonisolated let stateChanges: AsyncStream<AgentState>
    private let stateContinuation: AsyncStream<AgentState>.Continuation
    /// UI updates (keeps the newest 512 if nobody reads). Single consumer.
    public nonisolated let updates: AsyncStream<AgentUpdate>
    private let updateContinuation: AsyncStream<AgentUpdate>.Continuation
    /// Latency samples for every turn.
    public nonisolated let latency = AgentLatency()

    // Task state
    private var task = ""
    private var turnNumber = 0
    private var pendingUserText: String?
    private var pendingReceipts: [Receipt] = []
    private var pendingNotes: [TurnNote] = []
    private var stalledTurns = 0
    private var failedTurns = 0
    /// Turns in a row whose reply had no command (`noCommandTurnsLimit`).
    private var turnsWithoutCommand = 0
    private var doneRejections = 0
    /// The watcher's reason for its last NO to a `done`.
    private var lastDoneRejection = ""
    /// The watcher's STUCK verdicts in this run, and the failure they end it with.
    private var stuckVerdicts = 0
    private var stuckFailure: String?
    /// The watcher said NO to a `done` and no input has run since.
    private var doneRejectedSinceInput = false
    private var planned = false
    /// When the run was requested (the loop's clock), for the `firstAction` stage; nil once recorded.
    private var requestedAt: MonotonicInstant?
    /// Since when the run is paused, and how long it was paused before the first action.
    private var pausedSince: MonotonicInstant?
    private var pausedNanoseconds: UInt64 = 0

    // Turn state
    private var turn: TurnState?
    private var stopRequested = false
    private var userWait: CheckedContinuation<(UserReply, AnswerOutcome), Never>?
    private var interruptMonitor: Task<Void, Never>?
    private var lastInterruptKind: UserInterrupt.Kind?
    /// An interrupt that arrived between turns: the next turn must not run.
    private var unhandledInterrupt: UserInterrupt.Kind?
    /// An interrupt that arrived while waiting for the user: the input that answers (in
    /// the HUD), or a takeover if the answer came another way (`userAnswered`).
    private var ignoredInterrupt: UserInterrupt.Kind?
    /// What the agent holds now (`hold` ran and nothing let go of it), with the command
    /// that pressed it, so it can be pressed again after a wait for the user.
    private var heldInput: [HeldInput] = []
    /// When the last answer was received (T), to tell input during the prompt from input after.
    private var lastAnswerAt: MonotonicInstant?
    /// Hands' arbiter judged the input up to that answer (in the app, at a terminal, or a
    /// question): an interrupt for input stamped before it, delivered late, says nothing new.
    private var handsJudgedTheAnswer = false
    /// What was planned before is being dropped; the next turn starts from a fresh frame.
    private var replanPending: Replan?
    /// What was held when the re-plan started (for its note).
    private var heldWhenReplanned: [String] = []
    /// What `releaseHeldForWait` let go for the wait now under way, until pressed again.
    private var releasedForWait: [HeldInput] = []
    /// An answer is being judged (Hands syncs with the tap first): another one is not taken.
    private var answering = false
    /// After an answer in the app: nothing new begins before this (`answerHoldMs`).
    private var answerHoldUntil: MonotonicInstant?
    /// When the prompt waiting for an answer appeared.
    private var promptShownAt: MonotonicInstant?
    /// When the last re-plan opened its window: input stamped before it was judged already.
    private var windowOpenedAt: MonotonicInstant?
    /// A question's record, for the next turn's first keyboard commands when the screen did
    /// not settle after the answer.
    private var carriedRecord: PromptRecord?
    /// The last command check A refused, until that command runs: the same refusal again
    /// pauses (input between, like a click that brought the app forward, does not reset it).
    private var lastChangedRefusal: RefusedTarget?
    /// Set when check A refused the same command twice: the run pauses with this text.
    private var targetPause: String?
    /// What the model is told about that pause, when it is not check A's (a system prompt).
    private var targetPauseNote: String?
    /// The last command the stale check dropped and the element under it then, until input
    /// runs: the same drop on the same element runs; on another element it pauses.
    private var lastStaleDrop: (target: RefusedTarget, element: TargetIdentity?)?
    /// Interrupt events received so far.
    private var interruptCount = 0
    /// Commands waiting for the interrupt event that goes with an `.interrupted` receipt.
    private var interruptWaiters: [CheckedContinuation<Void, Never>] = []
    /// Waits that a stop ends at once (`untilStopped`).
    private var stopWaiters: [UInt64: () -> Void] = [:]
    private var nextStopWaiter: UInt64 = 0
    private var channels: [ObjectIdentifier: SessionChannel] = [:]
    /// Encoded size and geometry of every frame sent, for mapping commands bound to it.
    private var sentFrames: [FrameID: SentFrame] = [:]
    /// The element list sent with each of the newest frames (only the elements it listed), for
    /// `click eN` bound to that frame; oldest first in `heldListOrder`.
    private var heldLists: [FrameID: ElementSnapshot] = [:]
    private var heldListOrder: [FrameID] = []
    /// Element lists kept for clicks by id: as many as the live source can still find again.
    static let keptLists = 4
    /// A safety verdict that arrived while the user's answer to the same prompt was being
    /// judged: it closes the prompt if that answer is refused (`.tooSoon`).
    private var heldSafetyVerdict: (id: PromptID, verdict: SafetyVerdict)?
    /// Time spent waiting for the screen to settle since the last request went out.
    private var settleSinceRequest: UInt64?
    /// When the last input of the turn before was posted, until the next turn's picture is
    /// taken (the timing log's `lastInputToFrameMs`).
    private var lastInputBeforePicture: MonotonicInstant?
    /// One timing line per turn (`settings.timingLogDirectory`), and this run's key there.
    private nonisolated let timingLog: TimingLog?
    private var runStartedAtMs: Double = 0

    /// Waits until every timing line so far is written (`settings.timingLogDirectory`).
    public nonisolated func flushTimingLog() { timingLog?.flush() }

    // Voice
    private enum Speech {
        case talking
        case ended(Utterance)
    }
    /// The user is talking over the agent (or has just finished).
    private var speech: Speech?
    private var speechWaiter: CheckedContinuation<Utterance?, Never>?
    private struct Speculation {
        let key: String
        let generation: Int
        let plan: Task<String?, Never>
    }
    /// A plan started on a stable draft while the user is still talking.
    private var speculation: Speculation?
    /// The speculation `run` took for its task; the first planning step uses it.
    private var adoptedSpeculation: Speculation?
    private var speculationGeneration = 0
    /// The generation whose planner call is on the wire.
    private var speculativeCall: Int?
    /// The newest speculation that has finished, and its plan (nil: it produced none).
    private var finishedSpeculation: (generation: Int, plan: String?)?

    // Conversation (`staysOpenAfterDone`)
    /// A request the user gave, waiting to start: typed or by code while a request ran, or
    /// spoken while the loop was getting ready to wait.
    private struct NextRequest: Sendable {
        var text: String
        var source: AnswerSource
        var arrivedAt: MonotonicInstant
        /// Spoken: when its last words were recognised, and the end pause then in force
        /// (`Utterance.lastWordsAt`, `Utterance.endPauseMs`), the silence measured and the rule
        /// that ended it (`silenceMs`, `endedBy`), for the timing log.
        var lastWordsAt: MonotonicInstant? = nil
        var endPauseMs: Int? = nil
        var silenceMs: Int? = nil
        var endedBy: UtteranceEndRule? = nil
    }
    /// The number of the request running now (or the last one), from 1.
    public private(set) var requestNumber = 1
    /// Requests given before the one running finished, in order.
    private var queuedRequests: [NextRequest] = []
    /// `endConversation()` while a request ran: no request after the ones already given.
    private var closing = false
    /// The conversation is over: no request is taken any more.
    private var conversationOver = false
    /// The finished requests' texts, oldest first, for the role prompts' context lines.
    private var earlierRequests: [String] = []
    /// The last finished request's result (what `run` returns when the conversation ends).
    private var lastFinished: (summary: String, verified: Bool?)?
    /// The wait for the next request: a request, or nil when the conversation ends.
    private var nextRequestWaiter: CheckedContinuation<NextRequest?, Never>?
    /// The idle limit's timer, and the generation that tells a stale one from the current.
    private var idleTimer: Task<Void, Never>?
    private var idleGeneration = 0
    /// While waiting: the longest wait for an utterance that started (`maxSpeechWaitMs`).
    private var speechHoldTimer: Task<Void, Never>?
    /// The frame of the last actor turn sent: the next request never goes with it.
    private var lastActorFrame: FrameID?
    /// The next request's first model turn waits for a picture taken after it arrived
    /// (`waitForPicture`); a quick request needs none.
    private var pictureAfter: MonotonicInstant?

    // Quick requests (`AgentSettings.quickRequests`)
    /// The text of the request that just started, until the loop has checked whether it is a
    /// quick request (before its first turn).
    private var quickCandidate: String?
    /// Quick requests finished since the actor's last turn, one line each: the actor never saw
    /// them, so its next turn is told (`QuickRequests.finishedNote`).
    private var quickFinished: [String] = []
    /// For a spoken request: from its last recognised words to its start, and the end pause
    /// in force; written on the request's first timing line.
    private var requestSpeech: (toRequestMs: Double, endPauseMs: Int?, silenceMs: Int?, endedBy: UtteranceEndRule?)?

    // Starting while the user talks (`hearDraft`)
    /// `run` has been called: the first request is no longer spoken in advance.
    private var hasRun = false
    /// The app opened while the user was still speaking, for the request that follows.
    private var earlyOpen: EarlyOpen?
    /// The `open-app` step for the utterance in progress, while it runs.
    private var earlyOpenStep: Task<Void, Never>?
    /// The clauses already tried for the utterance in progress (each is looked up once).
    private var earlyOpenTried: Set<String> = []
    /// The `earlyGeneration` whose one early `open-app` started.
    private var earlyOpenAttempt: Int?
    /// The early `open-app` that ran for an utterance (its generation, its step, when it ended):
    /// the early model call's picture comes after it and its settle wait.
    private var earlyOpenRan: (generation: Int, turn: TurnState, endedAt: MonotonicInstant)?
    /// Counts utterances that ended without a request: a step started for an earlier one
    /// keeps nothing.
    private var earlyGeneration = 0
    /// The early `open-app` the request that starts took, until its first step uses it.
    private var takenEarlyOpen: EarlyOpen?
    /// The model call started on a stable draft, and calls dropped but not yet taken back.
    private var earlyCall: EarlyCall?
    private var droppedCalls: [EarlyCall] = []
    private var nextEarlyCallID = 0
    /// The early call the request that starts took: its first model turn uses it.
    private var adoptedEarly: SentTurn?
    /// Early calls taken back since the last request started, for its first timing line.
    private var earlyCallsCancelled = 0
    /// For the request's first timing line: how long before the request its model call went
    /// out (nil: not early), the early calls taken back, and whether an app was opened early.
    private var requestEarly: (sentBeforeMs: Double?, cancelled: Int, appOpened: Bool)?

    public init(dependencies: AgentDependencies, settings: AgentSettings = AgentSettings()) {
        self.dependencies = dependencies
        self.settings = settings
        timingLog = settings.timingLogDirectory.map { TimingLog(directory: $0) }
        (stateChanges, stateContinuation) = AsyncStream.makeStream()
        (updates, updateContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(512))
    }

    /// Applies an event. Returns the new state, or nil if the event was ignored.
    @discardableResult
    public func handle(_ event: AgentEvent) -> AgentState? {
        guard let next = state.next(on: event) else { return nil }
        state = next
        stateContinuation.yield(next)
        return next
    }

    // MARK: - Public control

    /// Runs a task until it is done, paused or stopped. `ask` and `confirm` wait inside
    /// (answer with `answer(_:)` / `confirm(_:)`). With a grade F `readiness` the task
    /// does not start unless `runAnyway` is true. `startupNanoseconds`: time the caller
    /// already spent since the run was requested; the `firstAction` stage counts it. With
    /// `staysOpenAfterDone` the run is a conversation: a `done` does not end it, and it returns
    /// `.done` with the last request's result once the conversation ends. `spoken`: the
    /// utterance the task was said in, for the timing log's speech fields (numbers only).
    public func run(task: String, readiness: SetupReadiness? = nil, runAnyway: Bool = false,
                    startupNanoseconds: UInt64 = 0, spoken: Utterance? = nil) async -> RunOutcome {
        let decision = AgentReadiness.decide(readiness, runAnyway: runAnyway)
        if case .blocked(let reason) = decision { return .blockedByReadiness(reason) }
        if case .goWithWarning(let w) = decision { updateContinuation.yield(.warning(w)) }
        guard state == .idle || isPaused else { return .paused(.error("A task is already running")) }
        let now = clock.now().nanoseconds
        let requested = MonotonicInstant(nanoseconds: now > startupNanoseconds ? now - startupNanoseconds : 0)
        hasRun = true
        requestedAt = requested
        // From the last words to when the run was requested (the caller's start, not ours).
        requestSpeech = spoken?.lastWordsAt.map {
            (TurnTiming.milliseconds(requested.nanoseconds >= $0.nanoseconds ? requested.nanoseconds - $0.nanoseconds : 0), spoken?.endPauseMs,
             spoken?.silenceMs, spoken?.endedBy)
        }
        pausedSince = nil
        pausedNanoseconds = 0
        startInterruptMonitor()
        unhandledInterrupt = nil
        ignoredInterrupt = nil
        lastAnswerAt = nil
        handsJudgedTheAnswer = false
        replanPending = nil
        heldWhenReplanned = []
        releasedForWait = []
        answerHoldUntil = nil
        windowOpenedAt = nil
        carriedRecord = nil
        lastChangedRefusal = nil
        lastStaleDrop = nil
        targetPause = nil
        heldSafetyVerdict = nil
        settleSinceRequest = nil
        lastInputBeforePicture = nil
        runStartedAtMs = (Date().timeIntervalSince1970 * 1000).rounded()
        await dependencies.latch?.closePrompt() // nothing from an earlier run carries over
        self.task = task
        turnNumber = 0
        pendingUserText = task
        pendingReceipts = []
        pendingNotes = []
        stalledTurns = 0
        failedTurns = 0
        turnsWithoutCommand = 0
        doneRejections = 0
        lastDoneRejection = ""
        stuckVerdicts = 0
        stuckFailure = nil
        doneRejectedSinceInput = false
        planned = false
        stopRequested = false
        speech = nil
        // A new conversation. Requests and an end given before the run started still count.
        requestNumber = 1
        earlierRequests = []
        lastFinished = nil
        lastActorFrame = nil
        pictureAfter = nil
        quickFinished = []
        quickCandidate = settings.quickRequests ? task : nil
        conversationOver = false
        handle(.userMessage(task))
        await takeSpeculation(for: task)
        await takeEarlyStart(for: task, requestedAt: requested)
        return notePause(await drive())
    }

    /// Remembers when a run paused, so the pause does not count as time to the first action.
    private func notePause(_ outcome: RunOutcome) -> RunOutcome {
        if case .paused = outcome { pausedSince = clock.now() }
        return outcome
    }

    /// Continues a paused task with a fresh frame. `userText`: the user's own words when they
    /// resumed it (spoken, in a session that stays open): the next turn's user text, and part of
    /// the request the role prompts name.
    public func resume(note: String? = nil, userText: String? = nil) async -> RunOutcome {
        guard isPaused else { return state == .idle ? .stopped : .paused(.error("Not paused")) }
        if let text = userText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            pendingUserText = pendingUserText.map { "\($0)\n\(text)" } ?? text
            foldIntoTask(text)
            failedTurns = 0
            stalledTurns = 0
        }
        startInterruptMonitor()
        stopRequested = false
        unhandledInterrupt = nil // input from the pause is over; the user handed control back
        ignoredInterrupt = nil
        speech = nil
        lastChangedRefusal = nil // the user saw to it
        lastStaleDrop = nil
        targetPause = nil
        targetPauseNote = nil
        if let note { pendingNotes.append(.text(note)) }
        if let since = pausedSince {
            let now = clock.now().nanoseconds
            if now > since.nanoseconds { pausedNanoseconds &+= now - since.nanoseconds }
            pausedSince = nil
        }
        handle(.resume)
        return notePause(await drive())
    }

    /// Answers the question `id`. Ignored (`.notPending`) unless that question is the one
    /// pending. `source`: how the user gave it; only `.userInterface` excuses the mouse and
    /// keyboard input that came during the wait. An answer in the app whose press came right
    /// after the previous answer is refused (`.tooSoon`) and the question stays up.
    @discardableResult
    public func answer(id: PromptID, text: String, source: AnswerSource = .programmatic) async -> AnswerResult {
        guard case .waitingForUser(.question) = state, pendingPromptID == id else { return .notPending }
        return await accept(.answer(text, source, clock.now()), id: id, question: true)
    }

    /// Approves or declines the confirmation `id`. Ignored (`.notPending`) unless that
    /// confirmation is the one pending: an answer meant for an earlier prompt never approves
    /// a later one. `source` and `.tooSoon` as for `answer(id:text:source:)`.
    @discardableResult
    public func confirm(id: PromptID, approved: Bool, source: AnswerSource = .programmatic) async -> AnswerResult {
        guard case .waitingForUser(.confirmation) = state, pendingPromptID == id else { return .notPending }
        return await accept(.confirmed(approved, source, clock.now()), id: id, question: false)
    }

    /// Answers whatever question is pending. Voice answers this way, so the answer counts
    /// as spoken (`.voice`): input during the wait is a takeover.
    @available(*, deprecated, message: "Pass the prompt's id: answer(id:text:source:)")
    public func answer(_ text: String) async {
        guard case .waitingForUser(.question) = state, let id = pendingPromptID else { return }
        _ = await accept(.answer(text, .voice, clock.now()), id: id, question: true)
    }

    /// Approves or declines whatever confirmation is pending, even one that replaced the
    /// prompt the user saw. Counts as given in the app's UI (the HUD's Allow and Deny).
    @available(*, deprecated, message: "Pass the prompt's id: confirm(id:approved:source:)")
    public func confirm(_ approved: Bool) async {
        guard case .waitingForUser(.confirmation) = state, let id = pendingPromptID else { return }
        _ = await accept(.confirmed(approved, .userInterface, clock.now()), id: id, question: false)
    }

    /// Judges an answer (Hands' arbiter, after syncing with the tap for one given in the
    /// app) and, unless it was refused, ends the wait with it.
    private func accept(_ reply: UserReply, id: PromptID, question: Bool) async -> AnswerResult {
        guard !answering, userWait != nil, let (source, at) = reply.given else { return .notPending }
        answering = true
        let outcome = await judgeAnswer(source, at: at, question: question)
        answering = false
        if case .tooSoon = outcome {
            // The safety model decided while this answer was judged: as it was not taken, the
            // verdict closes the prompt now.
            if let held = heldSafetyVerdict, held.id == id {
                heldSafetyVerdict = nil
                await safetyArrived(held.verdict, for: id)
            }
            return .tooSoon
        }
        heldSafetyVerdict = nil
        guard pendingPromptID == id, let w = userWait else { return .notPending } // stopped meanwhile
        userWait = nil
        pendingPromptID = nil
        w.resume(returning: (reply, outcome))
        return .accepted
    }

    /// Stops the task: aborts input, interrupts the model, ends any wait (a role call,
    /// a timed wait, a question), whether or not the models answer.
    public func stop() async {
        requestStop()
        if turn == nil { await releaseEverything(reason: "stopped") } // a `hold` can outlive its turn
        await abortTurn(.stopped)
        handle(.stop)
        await cancelSpeculation()
        await cancelEarlyStart()
    }

    // MARK: - Voice

    /// The user started talking (voice on). While the agent thinks or acts, input stops
    /// at once, as when the user takes over the mouse or keyboard: queued commands are
    /// dropped and the model's turn is interrupted. The task then waits for
    /// `userFinishedSpeaking`. Waiting for the next request (`staysOpenAfterDone`) it is not a
    /// barge-in: the idle limit holds until the utterance ends (at most `maxSpeechWaitMs`).
    /// Ignored in any other state (a question is answered with `answer`, a confirmation is
    /// never given by voice).
    public func userStartedSpeaking() async {
        if state == .waitingForUser(.nextRequest) {
            guard speech == nil else { return }
            speech = .talking
            holdIdleClockForSpeech()
            return
        }
        guard speech == nil, state.isActive else { return }
        speech = .talking
        handle(.userSpeaking)
        if turn != nil {
            await abortTurn(.userInterrupt(.voice))
        } else {
            await releaseEverything(reason: "user input") // a `hold` can outlive its turn
        }
    }

    /// The utterance ended. With text, the same task continues and the next turn
    /// carries it as the user's message; "stop" or "cancel" stops the run; nothing (noise)
    /// resumes the task. Without an earlier `userStartedSpeaking` it barges in now. Waiting for
    /// the next request: text is the next request, a stop command or the end words
    /// (`endsConversation`) end the session, and nothing starts the idle limit again.
    public func userFinishedSpeaking(_ utterance: Utterance) async {
        if state == .waitingForUser(.nextRequest) {
            speech = nil
            speechHoldTimer?.cancel()
            speechHoldTimer = nil
            takeNextUtterance(utterance)
            return
        }
        switch speech {
        case .talking?:
            speech = .ended(utterance)
            resolveSpeech(utterance)
        case .ended(let earlier)?:
            // A second utterance before the loop took the first: keep both.
            let text = [earlier.text, utterance.text].filter { !$0.isEmpty }.joined(separator: " ")
            speech = .ended(Utterance(text: text, isStopCommand: earlier.isStopCommand || utterance.isStopCommand))
        case nil:
            guard state.isActive, !utterance.isEmpty || utterance.isStopCommand else { return }
            await userStartedSpeaking()
            guard case .talking? = speech else { return }
            speech = .ended(utterance)
            resolveSpeech(utterance)
        }
    }

    /// What the loop tells the model after an utterance with no words.
    static let noiseNote = "The user started to speak but said nothing to act on. Continue the task."

    private enum SpeechOutcome { case said, noise, stop }

    /// Waits for the utterance the user is speaking and applies it.
    private func takeSpeech() async -> SpeechOutcome {
        let heard = await waitForSpeechEnd()
        speech = nil
        if stopRequested { return .stop }
        pendingNotes.append(.userInterrupted(.voice))
        if heard?.isStopCommand == true {
            stopRequested = true
            return .stop
        }
        guard let heard, !heard.isEmpty else {
            pendingNotes.append(.text(Self.noiseNote))
            handle(.resume)
            return .noise
        }
        let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingUserText = pendingUserText.map { "\($0)\n\(text)" } ?? text // an unsent task is kept
        foldIntoTask(text)
        failedTurns = 0
        stalledTurns = 0
        handle(.userMessage(text))
        return .said
    }

    /// The utterance in progress, once it ends. Nil after a stop or `maxSpeechWaitMs`.
    private func waitForSpeechEnd() async -> Utterance? {
        if case .ended(let u)? = speech { return u }
        if stopRequested { return nil }
        let timer = Task { [weak self, clock = dependencies.clock, ms = settings.maxSpeechWaitMs] in
            try? await clock.agentSleep(ms: ms)
            if !Task.isCancelled { await self?.resolveSpeech(nil) }
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { speechWaiter = $0 }
    }

    private func resolveSpeech(_ utterance: Utterance?) {
        let w = speechWaiter
        speechWaiter = nil
        w?.resume(returning: utterance)
    }

    /// Words the user added to the request that runs (talking over the agent, or resuming it by
    /// voice): the role prompts name them with the request.
    private func foldIntoTask(_ text: String) {
        task = task.isEmpty ? text : "\(task)\(Self.userAdded)\(text)"
    }

    /// What `foldIntoTask` puts between the request and each thing the user added.
    static let userAdded = "\nThe user added: "

    /// The user's own words for the request that runs, for the safety policy
    /// (`AgentSettings.requestCanApprove`): the request, then each thing they added by voice.
    private var requestWords: RequestWords { RequestWords(task.components(separatedBy: Self.userAdded)) }

    // MARK: - Conversation (`staysOpenAfterDone`)

    /// The reason `ActionExecutor.abortAll` gets when a request ends in a session that stays
    /// open: held input is let go and Hands stops watching for the user, as at the end of a run.
    public static let requestDoneReason = "request done"

    /// The user's next request, typed in the app or given by code (`source`). While the loop
    /// waits for the next request it starts now; while a request runs (or before the run
    /// starts) it waits its turn and starts right after the `done` before it, in the order
    /// given. Spoken requests come through `userStartedSpeaking` and `userFinishedSpeaking`
    /// instead. False, and nothing happens, without `staysOpenAfterDone`, for empty text, and
    /// once the conversation is over or ending (`endConversation()`).
    @discardableResult
    public func submitRequest(_ text: String, source: AnswerSource = .programmatic) async -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings.staysOpenAfterDone, !t.isEmpty, !conversationOver, !closing else { return false }
        deliverNextRequest(NextRequest(text: t, source: source, arrivedAt: clock.now()))
        return true
    }

    /// Ends the conversation. While the loop waits for the next request, `run` returns `.done`
    /// with the last request's result now. While a request runs, or before the run starts, no
    /// request is taken after the ones already given: `run` returns after the last of them,
    /// with no wait for another. Nothing without `staysOpenAfterDone`.
    public func endConversation() async {
        guard settings.staysOpenAfterDone, !conversationOver else { return }
        if state == .waitingForUser(.nextRequest), queuedRequests.isEmpty {
            endConversationNow()
        } else {
            closing = true
        }
    }

    /// Ends the conversation (as `endConversation()` does) if the loop waits for the next
    /// request now, and says so; false, and nothing changes, in any other state. One step, so
    /// a request that starts at the same moment is never cut short. The runtime's stop uses it:
    /// a stop while waiting ends the session as done.
    public func endIfWaitingForNextRequest() -> Bool {
        guard state == .waitingForUser(.nextRequest), !conversationOver else { return false }
        endConversationNow()
        return true
    }

    /// Starts the idle limit (`nextRequestIdleMs`) again from zero while the loop waits for the
    /// next request and the user is not speaking (the app calls it while the pointer rests on
    /// the result or the command bar is open). Nothing in any other state.
    public func restartIdleClock() {
        guard state == .waitingForUser(.nextRequest), speech == nil, nextRequestWaiter != nil else { return }
        startIdleClock()
    }

    /// The end words of a session waiting for the next request: a stop command ("stop",
    /// "cancel"), or the whole utterance "that's all", "that is all" or "all done", in any case
    /// and with any punctuation. Anything longer or different is a request ("stop the video").
    public static func endsConversation(_ utterance: Utterance) -> Bool {
        if utterance.isStopCommand { return true }
        let kept = utterance.text.lowercased().filter { !$0.isPunctuation && !$0.isSymbol }
        return endPhrases.contains(kept.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    /// The end words without case, punctuation or extra spaces.
    static let endPhrases: Set<String> = ["thats all", "that is all", "all done"]

    /// A `done` was taken in a session that stays open. The request is reported once; the end
    /// of a run's input handling follows (no prompt or window, user input wins disarmed, held
    /// input let go), with the model sessions, their history, capture and Hands kept; then the
    /// loop waits for the next request. Nil once the next request has started (the turns go
    /// on); else what `run` returns now: the conversation is over.
    private func finishRequest(summary: String, verified: Bool?) async -> RunOutcome? {
        lastFinished = (summary, verified)
        handle(.requestDone)
        updateContinuation.yield(.requestFinished(summary: summary, verified: verified))
        earlierRequests.append(Self.oneLine(task))
        await dependencies.latch?.closePrompt()
        await releaseEverything(reason: Self.requestDoneReason)
        clearRequestState()
        await dropAdoptedEarly() // never left over, normally: the request's first turn took it
        // A stop or an end that came while the request was being handed over ends it unbegun.
        let given = await waitForNextRequest()
        guard let next = given, !conversationOver else {
            endConversationNow()
            closing = false
            if state != .idle { handle(.stop) }
            let last = lastFinished ?? (summary, verified)
            return .done(summary: last.summary, verified: last.verified)
        }
        await beginRequest(next)
        return nil
    }

    /// What one request leaves behind that the next one must not inherit: input around a
    /// prompt, re-plans, refusals, held input, timing marks.
    private func clearRequestState() {
        unhandledInterrupt = nil
        ignoredInterrupt = nil
        lastAnswerAt = nil
        handsJudgedTheAnswer = false
        replanPending = nil
        heldWhenReplanned = []
        releasedForWait = []
        answerHoldUntil = nil
        windowOpenedAt = nil
        carriedRecord = nil
        lastChangedRefusal = nil
        lastStaleDrop = nil
        targetPause = nil
        targetPauseNote = nil
        heldSafetyVerdict = nil
        settleSinceRequest = nil
        lastInputBeforePicture = nil
    }

    /// The next request: one given earlier at once, else whatever comes first of a request, the
    /// end of the conversation and the idle limit. Nil when the conversation ends.
    private func waitForNextRequest() async -> NextRequest? {
        if conversationOver || stopRequested { return nil }
        if !queuedRequests.isEmpty { return queuedRequests.removeFirst() }
        if closing { return nil }
        updateContinuation.yield(.waitingForNextRequest)
        if speech == nil { startIdleClock() } else if speechHoldTimer == nil { holdIdleClockForSpeech() }
        let next = await withTaskCancellationHandler {
            await withCheckedContinuation { nextRequestWaiter = $0 }
        } onCancel: {
            Task { await self.endConversationNow() } // the caller went away: the session ends
        }
        cancelIdleClock()
        return next
    }

    private func deliverNextRequest(_ r: NextRequest) {
        if let w = nextRequestWaiter {
            nextRequestWaiter = nil
            w.resume(returning: r)
        } else {
            queuedRequests.append(r)
        }
    }

    /// The conversation ends now: the wait for the next request ends with nothing, and no
    /// request is taken any more.
    private func endConversationNow() {
        conversationOver = true
        queuedRequests = []
        cancelIdleClock()
        speechHoldTimer?.cancel()
        speechHoldTimer = nil
        forgetEarlyStart() // no request follows the words in progress
        if let w = nextRequestWaiter {
            nextRequestWaiter = nil
            w.resume(returning: nil)
        }
    }

    /// An utterance that ended while the loop waits for the next request.
    private func takeNextUtterance(_ u: Utterance) {
        if Self.endsConversation(u) {
            endConversationNow()
            return
        }
        let text = u.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            forgetEarlyStart() // nothing was said: what started early is not used
            if nextRequestWaiter != nil { startIdleClock() } // nothing to act on: the limit starts again
            return
        }
        deliverNextRequest(NextRequest(text: text, source: .voice, arrivedAt: clock.now(), lastWordsAt: u.lastWordsAt, endPauseMs: u.endPauseMs,
                                       silenceMs: u.silenceMs, endedBy: u.endedBy))
    }

    /// The next request starts: per-request counters start again, and its first turn carries
    /// its text, the next-request note and a picture taken after it arrived (a quick request
    /// needs no picture: `pictureAfter`).
    private func beginRequest(_ r: NextRequest) async {
        let startedAt = clock.now()
        requestSpeech = r.lastWordsAt.map { (TurnTiming.milliseconds(startedAt.nanoseconds >= $0.nanoseconds ? startedAt.nanoseconds - $0.nanoseconds : 0),
                                             r.endPauseMs, r.silenceMs, r.endedBy) }
        requestNumber += 1
        task = r.text
        turnNumber = 0
        pendingUserText = r.text
        pendingReceipts = []
        pendingNotes = [.nextRequest]
        stalledTurns = 0
        failedTurns = 0
        turnsWithoutCommand = 0
        doneRejections = 0
        lastDoneRejection = ""
        stuckVerdicts = 0
        stuckFailure = nil
        doneRejectedSinceInput = false
        planned = false
        speechHoldTimer?.cancel()
        speechHoldTimer = nil
        quickCandidate = settings.quickRequests ? r.text : nil
        pictureAfter = r.arrivedAt
        updateContinuation.yield(.requestStarted(number: requestNumber, text: r.text, source: r.source))
        handle(.userMessage(r.text))
        await takeEarlyStart(for: r.text, requestedAt: startedAt)
    }

    /// Before the next request's first turn: a picture taken after the request arrived, never
    /// the one the model saw last. A settle wait from the newest frame makes live capture take
    /// a still frame when nothing changes (`CaptureConfiguration.stillRefreshMs`); the first
    /// frame that qualifies is taken, at most `turnSettleTimeoutMs` later, else the newest.
    private func waitForPicture(after arrival: MonotonicInstant) async {
        let frames = dependencies.frames
        let seen = lastActorFrame
        func fresh() -> Bool {
            guard let latest = frames.latest() else { return true } // no frame at all: the turn says so
            return latest.id != seen && latest.capturedAt >= arrival
        }
        if fresh() { return }
        let limit = max(0, settings.turnSettleTimeoutMs)
        let base = frames.latest()?.id
        // Not awaited and never cancelled: it ends at its own timeout.
        Task { [quiet = settings.settleQuietMs] in _ = await frames.waitForSettle(after: base, minQuietMs: quiet, timeoutMs: limit) }
        let start = clock.now()
        while !fresh(), !stopRequested, clock.now().seconds(since: start) * 1000 < Double(limit) {
            await pause(ms: 20)
        }
    }

    private func startIdleClock() {
        cancelIdleClock()
        let generation = idleGeneration
        let ms = max(0, settings.nextRequestIdleMs)
        idleTimer = Task { [weak self, clock = dependencies.clock] in
            do { try await clock.agentSleep(ms: ms) } catch { return }
            await self?.idleLimitPassed(generation)
        }
    }

    private func cancelIdleClock() {
        idleGeneration += 1
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func idleLimitPassed(_ generation: Int) {
        guard generation == idleGeneration, state == .waitingForUser(.nextRequest), speech == nil else { return }
        endConversationNow()
    }

    /// The user started an utterance while the loop waits for the next request: the idle limit
    /// holds until it ends, as `takeSpeech` waits for one (`maxSpeechWaitMs`, then it counts as
    /// nothing said).
    private func holdIdleClockForSpeech() {
        cancelIdleClock()
        speechHoldTimer?.cancel()
        let generation = idleGeneration
        let ms = max(0, settings.maxSpeechWaitMs)
        speechHoldTimer = Task { [weak self, clock = dependencies.clock] in
            do { try await clock.agentSleep(ms: ms) } catch { return }
            await self?.speechWaitPassed(generation)
        }
    }

    private func speechWaitPassed(_ generation: Int) {
        guard generation == idleGeneration, state == .waitingForUser(.nextRequest), case .talking? = speech else { return }
        speech = nil
        speechHoldTimer = nil
        forgetEarlyStart() // counted as nothing said
        if nextRequestWaiter != nil { startIdleClock() }
    }

    /// Context lines for the role prompts: the requests this session finished before the one
    /// running, the newest few, one short line each. Empty for the first request.
    private var earlierRequestLines: [String] {
        earlierRequests.suffix(Self.earlierRequestsShown).map { "Earlier request (finished): \($0)" }
    }

    /// `earlierRequestLines`, each with its line break, to go before a prompt's "Task:" line.
    private var earlierRequestPrefix: String { earlierRequestLines.map { "\($0)\n" }.joined() }

    static let earlierRequestsShown = 5

    /// `text` on one line, at most `limit` characters.
    static func oneLine(_ text: String, limit: Int = 160) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit - 3)) + "..." : line
    }

    // MARK: - Speculative planning

    /// Starts a planner call for `draft` while the user is still talking (a stable voice
    /// draft), so a matching `run(task:)` reuses the plan instead of planning again. Only
    /// while idle, with planning on and a planner session of its own; otherwise nothing
    /// happens. At most one runs: a newer draft cancels the older one. It never sends input.
    public func prepare(draft: String) async {
        guard state == .idle, settings.planning != .never, dependencies.roles[.planner] != nil else { return }
        let key = Self.normalizedTask(draft)
        guard !key.isEmpty, speculation?.key != key else { return }
        await cancelSpeculation()
        speculationGeneration += 1
        let generation = speculationGeneration
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        speculation = Speculation(key: key, generation: generation, plan: Task { await self.speculate(text, generation: generation) })
    }

    /// True while a speculative plan is in flight or waiting to be used.
    var hasSpeculation: Bool { speculation != nil }

    /// True once the plan made ahead (`prepare(draft:)`) has come back and waits for its run:
    /// a matching `run(task:)` now uses it without waiting. (The planner's reply reaches the
    /// loop a moment after the planner session ends its turn.)
    public var isPlanReady: Bool {
        guard let s = speculation, let done = finishedSpeculation else { return false }
        return done.generation == s.generation && done.plan != nil
    }

    /// Task text for matching a draft: lowercased, whitespace collapsed, trailing punctuation dropped.
    static func normalizedTask(_ text: String) -> String {
        var s = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let last = s.last, last.isPunctuation || last.isWhitespace { s.removeLast() }
        return s
    }

    private func speculate(_ text: String, generation: Int) async -> String? {
        guard let frame = await encodeLatest(for: caps(.planner)), generation == speculationGeneration else { return nil }
        speculativeCall = generation
        let reply = await callRole(.planner, TurnInput(userText: Self.planQuestion(task: text, reason: nil, receipts: []), frames: [frame.frame]),
                                   stoppable: false)
        if speculativeCall == generation { speculativeCall = nil }
        guard generation == speculationGeneration else { return nil }
        let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let plan = trimmed.isEmpty ? nil : trimmed
        finishedSpeculation = (generation, plan)
        return plan
    }

    /// Drops the speculative plan; interrupts its planner call if one is on the wire.
    private func cancelSpeculation() async {
        guard let s = speculation else { return }
        speculation = nil
        speculationGeneration += 1
        if speculativeCall == s.generation {
            speculativeCall = nil
            await dependencies.session(for: .planner).interrupt()
        }
    }

    /// Keeps the speculative plan if it was made for `task`; cancels it otherwise.
    private func takeSpeculation(for task: String) async {
        adoptedSpeculation = nil
        guard let s = speculation else { return }
        if s.key == Self.normalizedTask(task), planningEnabled {
            speculation = nil
            adoptedSpeculation = s
        } else {
            await cancelSpeculation()
        }
    }

    /// Uses the plan made ahead for this task. With `wait`, a plan still in flight is
    /// waited for; without, only a finished plan is used and an unfinished call is dropped.
    private func adoptSpeculation(wait: Bool) async -> Bool {
        guard let s = adoptedSpeculation else { return false }
        adoptedSpeculation = nil
        if !wait {
            if let done = finishedSpeculation, done.generation == s.generation {
                finishedSpeculation = nil
                guard let plan = done.plan else { return false }
                usePlan(plan)
                return true
            }
            // Still on the wire: drop it, so the planner is free and a late plan never lands.
            speculationGeneration += 1
            if speculativeCall == s.generation {
                speculativeCall = nil
                await dependencies.session(for: .planner).interrupt()
            }
            return false
        }
        guard let reply = await untilStopped({ await s.plan.value }), let plan = reply else { return false }
        usePlan(plan)
        return true
    }

    /// The planning step before the first turn: the plan made ahead (voice), and with
    /// `planFirst` a planner call the first turn waits for.
    private func planBeforeFirstTurn() async {
        guard settings.planFirst else {
            _ = await adoptSpeculation(wait: false)
            return
        }
        await during(.planning) {
            let start = clock.now()
            if await !adoptSpeculation(wait: true) { await plan(reason: nil) }
            await record(.plan, from: start, to: clock.now(), turn: nil)
        }
    }

    /// Reports `activity` to the UI while `body` runs.
    private func during(_ activity: AgentActivity, _ body: () async -> Void) async {
        updateContinuation.yield(.activity(activity))
        await body()
        updateContinuation.yield(.activity(nil))
    }

    private func requestStop() {
        stopRequested = true
        resolveWait(.stop)
        resolveSpeech(nil)
        if nextRequestWaiter != nil { endConversationNow() } // waiting for the next request: the session ends as done
        wakeInterruptWaiters()
        let waiters = stopWaiters.values
        stopWaiters = [:]
        for end in waiters { end() }
    }

    /// Runs `op`, but returns nil as soon as the task is stopped. `op` then finishes on
    /// its own and its result is dropped. Use `cancel` only for work that may be
    /// cancelled: never for reads of a session's events (see `SessionChannel.next`).
    private func untilStopped<T: Sendable>(cancel: Bool = false, _ op: @escaping @Sendable () async -> T) async -> T? {
        if stopRequested { return nil }
        let race = Race<T>()
        let work = Task { race.finish(await op()) }
        nextStopWaiter += 1
        let id = nextStopWaiter
        stopWaiters[id] = {
            race.finish(nil)
            if cancel { work.cancel() }
        }
        let result = await race.value()
        stopWaiters[id] = nil
        return result
    }

    private func pause(ms: Int) async {
        _ = await untilStopped(cancel: true) { [clock = dependencies.clock] in try? await clock.agentSleep(ms: ms) }
    }

    private func settle(after: FrameID?, timeoutMs: Int) async -> SettleResult? {
        await untilStopped(cancel: true) { [frames = dependencies.frames, quiet = settings.settleQuietMs] in
            await frames.waitForSettle(after: after, minQuietMs: quiet, timeoutMs: timeoutMs)
        }
    }

    private var isPaused: Bool {
        if case .paused = state { return true }
        return false
    }

    // MARK: - Driving turns

    /// Runs turns until the task ends or pauses. Nothing the agent held stays pressed
    /// once the user is in control: an error pause always releases everything, the end of
    /// the task releases what is held (a takeover or a stop has released it already).
    private func drive() async -> RunOutcome {
        let outcome = await driveTurns()
        await dependencies.latch?.closePrompt() // the window never outlives the run
        switch outcome {
        case .paused(.error), .paused(.targetChanged): await releaseEverything(reason: "run paused")
        case .done, .paused(.userInterrupt): if !heldInput.isEmpty { await releaseEverything(reason: "run ended") }
        case .stopped, .blockedByReadiness: break
        }
        if case .paused = outcome {} else {
            endConversationNow() // the run is over: a request given now is not taken
            closing = false
            await dropAdoptedEarly()
        }
        return outcome
    }

    private func driveTurns() async -> RunOutcome {
        while true {
            if stopRequested { return finishStopped() }
            if speech != nil, await takeSpeech() == .stop { return finishStopped() } // talked over between turns
            if let text = quickCandidate {
                // Before anything goes to a model: the loop may run the request itself.
                quickCandidate = nil
                switch await runQuickRequest(text) {
                case .notQuick, .handedOver:
                    continue // the model takes it, from the checks above
                case .speech:
                    if await takeSpeech() == .stop { return finishStopped() }
                    continue
                case .ended(let outcome):
                    return outcome
                case .finished(let summary, let verified):
                    if speech != nil {
                        // The user spoke as it ended: their words continue it (the model takes them).
                        switch await takeSpeech() {
                        case .stop: return finishStopped()
                        case .said: continue
                        case .noise: break
                        }
                    }
                    if settings.staysOpenAfterDone {
                        // The actor never saw it: its next turn is told (`finishedNote`).
                        quickFinished.append("\"\(Self.oneLine(task))\": \(summary)")
                        if quickFinished.count > Self.earlierRequestsShown { quickFinished.removeFirst() }
                        if let ended = await finishRequest(summary: summary, verified: verified) { return ended }
                        continue
                    }
                    handle(.turnDrained(done: true))
                    return .done(summary: summary, verified: verified)
                }
            }
            if let arrival = pictureAfter {
                // The next request's first turn: a picture taken after it arrived.
                pictureAfter = nil
                await waitForPicture(after: arrival)
                continue
            }
            if turnNumber >= settings.maxTurns {
                handle(.failed("Stopped after \(settings.maxTurns) turns"))
                return .paused(.error("Stopped after \(settings.maxTurns) turns"))
            }
            if !planned, planningEnabled {
                planned = true
                await planBeforeFirstTurn()
            }
            planned = true
            if replanPending != nil, let paused = await restartAfterReplan() { return paused } // between turns

            let result = await runTurnWithRetries()
            if stopRequested { return finishStopped() }
            if let paused = takeTargetPause() { return paused }
            turnsWithoutCommand = result.reply == .commands ? 0 : turnsWithoutCommand + 1
            if turnsWithoutCommand >= max(1, settings.noCommandTurnsLimit) {
                let message = ReplyWording.noCommandFailure(turnsWithoutCommand)
                handle(.failed(message))
                return .paused(.error(message))
            }

            switch result.end {
            case .replan:
                handle(.turnDrained(done: false))
                if let paused = await restartAfterReplan() { return paused }
                continue
            case .interrupted(.voice):
                if await takeSpeech() == .stop { return finishStopped() }
                continue
            case .interrupted(let kind):
                pendingNotes.append(.userInterrupted(kind))
                if kind == .doubleEscape {
                    stopRequested = true
                    return finishStopped()
                }
                handle(.userInterrupted(kind))
                return .paused(.userInterrupt(kind))
            case .failed(let message):
                handle(.failed(message))
                return .paused(.error(message))
            case .question(let q):
                // A new prompt never opens while the last answer's window is open.
                switch await waitOutWindow() {
                case .acted:
                    await replan(.afterAnswer)
                    handle(.turnDrained(done: false))
                    continue
                case .neverQuiet:
                    return pauseForInput()
                case .stopped:
                    return finishStopped()
                case .none, .clear:
                    break
                }
                let held = await releaseHeldForWait()
                let record = await takeRecord(points: [], reviewed: nil)
                if stopRequested { return finishStopped() }
                promptShownAt = clock.now()
                if let latch = dependencies.latch, await !latch.promptShown(at: promptShownAt!) { // before anyone can see it
                    await replan(.afterAnswer)
                    handle(.turnDrained(done: false))
                    continue
                }
                let id = PromptID()
                pendingPromptID = id
                updateContinuation.yield(.question(q, id: id))
                handle(.needsUser(.question(q)))
                let (reply, _) = await waitForUser()
                switch reply {
                case .answer(let a, _, _):
                    // The rest of the asking turn was dropped at `ask`; the next turn is planned
                    // from a frame taken after the answer, so input before it does not count.
                    pendingNotes.append(.userAnswered(a))
                    handle(.userAnswered(a))
                    if let paused = await settleAfterAnswer(record: record) { return paused }
                    if replanPending == nil {
                        _ = await restoreHeld(held, record: record)
                        if let paused = takeTargetPause() { return paused }
                    }
                case .stop, .confirmed, .reviewed:
                    return finishStopped()
                }
                continue
            case .done(let summary):
                let verdict = await verifyDone(summary: summary, turn: result)
                if stopRequested { return finishStopped() }
                if speech != nil {
                    // The user spoke as the task ended: their words continue it.
                    switch await takeSpeech() {
                    case .stop: return finishStopped()
                    case .said: continue
                    case .noise: break
                    }
                }
                if verdict.accepted {
                    // Not confirmed: the person reads the watcher's last reason with the summary.
                    let shown = verdict.verified == false ? CheckWording.doneNotConfirmed(summary: summary, reason: lastDoneRejection) : summary
                    if settings.staysOpenAfterDone {
                        // The session stays open: the next request, or the end of the conversation.
                        if let ended = await finishRequest(summary: shown, verified: verdict.verified) { return ended }
                        continue
                    }
                    handle(.turnDrained(done: true))
                    return .done(summary: shown, verified: verdict.verified)
                }
                pendingNotes.append(.text(verdict.note))
                handle(.turnDrained(done: false))
            case .continue:
                handle(.turnDrained(done: false))
            }
            if stopRequested { return finishStopped() }
            await afterTurnChecks(result)
            if stopRequested { return finishStopped() }
            if let message = stuckFailure {
                stuckFailure = nil
                handle(.failed(message))
                return .paused(.error(message))
            }
        }
    }

    private func finishStopped() -> RunOutcome {
        resolveWait(.stop)
        handle(.stop)
        return .stopped
    }

    /// The person never went quiet: as before any command, the run pauses.
    private func pauseForInput() -> RunOutcome {
        let kind = lastInterruptKind ?? .mouse
        pendingNotes.append(.userInterrupted(kind))
        handle(.userInterrupted(kind))
        return .paused(.userInterrupt(kind))
    }

    /// Check A refused the same command twice in a row: pause with words for the user.
    private func takeTargetPause() -> RunOutcome? {
        guard let message = targetPause else { return nil }
        targetPause = nil
        if !releasedForWait.isEmpty {
            pendingNotes.append(.text(Self.letGoNote(releasedForWait, when: "While Second Hand waited for the user", problem: nil)))
            releasedForWait = []
        }
        pendingNotes.append(.text(targetPauseNote ?? "The input could not go where it was reviewed, twice in a row, so the run paused and the user was told: \"\(message)\" Look at the screen again before you continue."))
        targetPauseNote = nil
        handle(.targetChanged(message))
        return .paused(.targetChanged(message))
    }

    /// After a question's answer the person's last action may still be changing the screen:
    /// waits out the window (an answer in the app) or the person's quiet periods (any
    /// other), then for the screen to settle, so the next turn's frame shows what they did.
    /// If it did not settle, the next turn's first keyboard commands are held to `record`
    /// (taken when the question was raised). Nil to go on.
    private func settleAfterAnswer(record: PromptRecord) async -> RunOutcome? {
        switch await waitOutWindow() {
        case .acted:
            await replan(.afterAnswer) // the re-plan waits for quiet and a settled screen itself
            return nil
        case .neverQuiet:
            return pauseForInput()
        case .stopped:
            return finishStopped()
        case .clear:
            break
        case .none:
            if let latch = dependencies.latch {
                // Input after an answer given elsewhere is a takeover; the next turn finds it.
                _ = await untilStopped(cancel: true) { await latch.waitForQuiet() }
            }
        }
        if stopRequested { return finishStopped() }
        let settleStart = clock.now()
        let settled = await settle(after: nil, timeoutMs: settings.turnSettleTimeoutMs)
        noteSettle(from: settleStart)
        if stopRequested { return finishStopped() }
        if settled?.timedOut ?? true {
            var r = record
            r.checksPixels = false // that turn's own frame is newer
            carriedRecord = r
        }
        return nil
    }

    private var planningEnabled: Bool {
        switch settings.planning {
        case .never: false
        case .always: true
        case .auto: dependencies.roles[.planner] != nil
        }
    }

    /// Runs a turn; retries the same input after a retryable error if nothing ran yet, and
    /// at once after an empty reply (`emptyReplyRetries`, the same turn number). A reply
    /// without a command is noted for the model's next turn. A request that got no reply at
    /// all (`firstByteTimeoutMs`) is sent again at once the first time; an error the provider
    /// returned waits first, at least as long as it asked for (`retry-after`).
    private func runTurnWithRetries() async -> TurnResult {
        var attempt = 0
        var emptyRetries = 0
        while true {
            let r = await runTurn(again: emptyRetries > 0, retries: attempt + emptyRetries)
            if r.reply == .empty, emptyRetries < settings.emptyReplyRetries, !stopRequested {
                emptyRetries += 1
                updateContinuation.yield(.noCommand(.empty(retry: emptyRetries, of: settings.emptyReplyRetries)))
                turnNumber -= 1 // the same turn again
                continue
            }
            if r.reply != .commands {
                updateContinuation.yield(.noCommand(r.reply == .empty ? .empty(retry: nil, of: settings.emptyReplyRetries) : .noCommand))
                // Said once: the note about lines it did not understand says it already.
                if !pendingNotes.contains(where: { if case .parseIssues = $0 { true } else { false } }) {
                    pendingNotes.append(.text(ReplyWording.noCommandNote))
                }
            }
            guard case .failed = r.end, let e = r.error, e.retryable, r.inputExecuted == 0,
                  attempt < settings.maxTurnRetries, !stopRequested else { return r }
            attempt += 1
            updateContinuation.yield(.warning("Model error (\(e.kind.rawValue)); retrying"))
            let ms = attempt == 1 && r.noReply && e.retryAfter == nil ? 0 : max(500 * attempt, Int((e.retryAfter ?? 0) * 1000))
            if ms > 0 { await pause(ms: ms) }
        }
    }

    // MARK: - Quick requests

    /// How a quick request's local step ended (`runQuickRequest`).
    private enum QuickEnd {
        /// Not a quick request: nothing ran and nothing was logged; the model takes it as before.
        case notQuick
        /// Every part ran and worked: the request is finished, with this summary.
        case finished(summary: String, verified: Bool?)
        /// A part did not work, and not because of a safety block: the model takes the request
        /// from here, with the step's receipts and a note of what was tried.
        case handedOver
        /// The user talked over it: the loop takes the speech as after a model's turn.
        case speech
        /// The run ends or pauses: a safety block (the request failed), a takeover, a stop, a
        /// macOS prompt.
        case ended(RunOutcome)
    }

    /// A quick request (`AgentSettings.quickRequests`, `QuickRequests`). When the whole of `text`
    /// matches the grammar, and every app it names is exactly one app, the loop runs its commands
    /// itself as one local step with no model call, through `process`, as it runs a model's
    /// commands: the same safety review, protected-app blocks, confirmations, focus checks,
    /// user-input-wins, receipts and audit lines. A safety block ends the request as failed;
    /// any other problem hands the request to the model. The step has its own line in the
    /// timing log (`local` 1, `requestsSent` 0). Never logs the request.
    private func runQuickRequest(_ text: String) async -> QuickEnd {
        let start = clock.now()
        let early = takenEarlyOpen
        takenEarlyOpen = nil
        guard let plan = await QuickRequests.prepare(text, launcher: dependencies.launcher) else { return .notQuick }
        // An early model call was taken because the quick path could not run it: while that is
        // still so, the model's held reply is used.
        if adoptedEarly != nil, await !quickResolvesNow(text) { return .notQuick }
        await dropAdoptedEarly() // the loop runs it itself: an early model call is not needed
        var commands = plan.commands
        // The app the request starts with was opened while the user spoke: only the rest runs.
        var doneEarly: [String] = []
        if let early, case .openApp(let name)? = commands.first, name == early.app {
            commands.removeFirst()
            doneEarly = [early.words]
        }
        // What a turn needs before anything runs: a frame to bind the commands to, and where
        // keyboard input goes (only when a part presses a key).
        if stopRequested || speech != nil || unhandledInterrupt != nil { return .notQuick } // the checks before a turn take it
        guard let sent = await encodeLatest(for: actorCaps) else { return .notQuick }
        var expected = ExpectedFocus.unchecked
        var working: Int32?
        if commands.contains(where: \.isKeyboard), let targets = dependencies.targets {
            let focus = await focusOutsideUs(targets)
            expected = focus.map { $0.isUsableFocus ? .reading($0, .seen) : .none } ?? .none
            working = focus?.frontmostPID
            // As in a chain that opened it itself: the first key reads the opened app's focus,
            // not seen (rule 3).
            if !doneEarly.isEmpty, let after = early?.focusAfter { expected = after }
        }
        if stopRequested || speech != nil || unhandledInterrupt != nil { return .notQuick }

        turnNumber += 1
        let number = turnNumber
        updateContinuation.yield(.quickRequest(turn: number))
        let (_, sink) = AsyncStream<TurnItem>.makeStream()
        let t = TurnState(number: number, sentFrame: sent.frame, items: sink)
        t.modelFinished.set() // no model turn: nothing to interrupt
        t.expectedFocus = expected
        t.workingApp = working
        t.typingNeedsTextFocus = true // a quick `type` only into an element that takes typing
        turn = t
        if state == .thinking { handle(.firstCommand) }
        var lines: [String] = []
        var words: [String] = []
        for (i, q) in commands.enumerated() {
            if t.abort != nil || stopRequested { break }
            let seq = i + 1
            // `open-app` uses what the check found a moment ago: no second lookup.
            if case .openApp(let name) = q, let found = plan.apps[name] { t.lookedUp[seq] = found }
            let part = await quickPart(q, seq: seq, turn: t)
            guard case .command(let c, let clicked) = part else {
                if case .notRun(let line, let reason) = part {
                    lines.append(line)
                    let now = clock.now()
                    addReceipt(Receipt(seq: seq, outcome: .failed(reason: reason), startedAt: now, finishedAt: now), t)
                }
                break
            }
            lines.append(c.sourceLine)
            await process(c, parsedAt: clock.now(), turn: t)
            // A part that did not work ends the chain: the rest would go somewhere unplanned.
            guard t.receipts.last(where: { $0.seq == seq })?.outcome == .ok else { break }
            words.append(t.openAppWords[seq] ?? clicked.map(QuickRequests.clicked) ?? QuickRequests.summary(q))
        }
        sink.finish()
        turn = nil

        let finished = t.abort == nil && !stopRequested && words.count == commands.count
        let summary = (doneEarly + words).joined(separator: " ")
        var marks = TurnMarks()
        marks.commands = lines.count
        marks.requestsSent = 0
        var result = TurnResult(end: finished ? .done(summary) : .continue, inputExecuted: t.inputExecuted, inputOK: t.inputOK,
                                startFrame: sent.info.id, abort: t.abort, marks: marks)
        if case .userInterrupt(let k)? = t.abort { result.end = .interrupted(k) }
        // The model may take it from here: what was tried, as after a model's turn.
        pendingReceipts = t.receipts
        if case .unseen(let h)? = t.abort, let line = HeldBack.note(t.receipts, h) { pendingNotes.append(.text(line)) }
        if t.abort == .stale, let seq = t.staleSeq, let line = HeldBack.note(t.receipts, .afterStale(seq)) { pendingNotes.append(.text(line)) }
        if t.declined { pendingNotes.append(.confirmation(approved: false)) }
        if t.approvedConfirmations > 0, !t.declined, t.abort != .replan { pendingNotes.append(.confirmation(approved: true)) }
        pendingNotes.append(.text(QuickRequests.handOverNote(lines)))
        // A safety block (the policy's, the safety model's or Hands' own), not the user's decline.
        let blocked: String? = t.declined ? nil : t.receipts.lazy.compactMap { if case .blocked(let r) = $0.outcome { r } else { nil } }.first
        let interrupted = t.abort?.isUserInterrupt == true
        let handsOver = !finished && !stopRequested && blocked == nil && !interrupted && targetPause == nil
        if handsOver, t.inputExecuted > 0 || t.abort?.isUnseen == true, !t.settledAfterLastInput || t.abort?.isUnseen == true {
            await settleAfterTurn(t, turn: number) // the model's picture shows what the step did
        }
        if let last = t.lastInputFinishedAt { lastInputBeforePicture = last }
        if let log = timingLog { log.append(timing(result, turn: number, retries: 0, from: start, to: clock.now(), local: true)) }

        if stopRequested { return .ended(finishStopped()) }
        if let paused = takeTargetPause() { return .ended(paused) } // a macOS prompt, or the target changed twice
        if case .userInterrupt(let kind)? = t.abort {
            if kind == .voice { return .speech }
            pendingNotes.append(.userInterrupted(kind))
            if kind == .doubleEscape {
                stopRequested = true
                return .ended(finishStopped())
            }
            handle(.userInterrupted(kind))
            return .ended(.paused(.userInterrupt(kind)))
        }
        if let reason = blocked {
            // The request ends as failed, with the block's reason; no model call.
            await dropAdoptedSpeculation()
            handle(.failed(reason))
            return .ended(.paused(.error(reason)))
        }
        if finished {
            await dropAdoptedSpeculation()
            // `open-app` was checked: the loop saw the app in front. Keys and scrolls were not.
            return .finished(summary: summary, verified: commands.allSatisfy(\.isOpenApp) ? true : nil)
        }
        handle(.turnDrained(done: false))
        return .handedOver
    }

    /// One part of a quick request as the command a model would write, bound to the step's
    /// frame. Nil for a scroll with no window to scroll in (`scrollPoint`), and for a click
    /// (`quickClick` writes it).
    private func quickCommand(_ q: QuickCommand, seq: Int, turn t: TurnState) async -> ParsedCommand? {
        let command: Command
        switch q {
        case .openApp(let name):
            command = .openApp(name)
        case .key(let chord):
            command = .key([chord])
        case .scroll(let s):
            guard let at = await scrollPoint(t) else { return nil }
            command = .scroll(dy: s.dy, dx: s.dx, at: at)
        case .type(let text):
            command = .type(text)
        case .click:
            return nil
        }
        return ParsedCommand(seq: seq, frame: t.sentFrame.encoded.frameID, sourceLine: command.line, command: command)
    }

    /// A quick request's part as a command (and, for a click, the label of the element it
    /// names), or the line it would be and why it does not run.
    private enum QuickPart {
        case command(ParsedCommand, clicked: String?)
        case notRun(line: String, reason: String)
    }

    private func quickPart(_ q: QuickCommand, seq: Int, turn t: TurnState) async -> QuickPart {
        if case .click(let label) = q { return await quickClick(label, seq: seq, turn: t) }
        if let c = await quickCommand(q, seq: seq, turn: t) { return .command(c, clicked: nil) }
        // Only a scroll has no command here: it found no window to scroll in.
        var line = ""
        if case .scroll(let s) = q { line = Command.scroll(dy: s.dy, dx: s.dx, at: nil).line }
        return .notRun(line: line, reason: QuickRequests.noWindowToScroll)
    }

    /// A quick click: the one listed element `label` names (`QuickRequests.matches`), clicked as
    /// a model's `click "Label"` is (`click eN "Label"` when another listed element shares the
    /// label and a role word ruled it out), so the pick, the click and the review are one path.
    /// The list is read for the step's picture; once a part before it ran input, for a new
    /// picture taken after the settle wait, as a model's next turn would see the screen. Not
    /// run when there is no list, or no one element by that label.
    private func quickClick(_ label: QuickLabel, seq: Int, turn t: TurnState) async -> QuickPart {
        let notRun = QuickPart.notRun(line: Command.clickElement(.label(label.text), button: .left, count: 1).line,
                                      reason: QuickRequests.noOneElement(label.text))
        var frame = t.sentFrame
        if t.inputExecuted > 0 {
            if !t.settledAfterLastInput {
                await settleAfterTurn(t, turn: t.number)
                t.settledAfterLastInput = true
            }
            guard !stopRequested, t.abort == nil, let fresh = await encodeLatest(for: actorCaps) else { return notRun }
            frame = fresh.frame
        }
        var marks = TurnMarks() // a local step's timing line has no element numbers
        _ = await finishElementRead(startElementRead(), for: frame, marks: &marks)
        guard !stopRequested, t.abort == nil, let list = heldLists[frame.encoded.frameID] else { return notRun }
        // Exactly one enabled element by the label, on a list that is not cut short (`pick`).
        guard let e = QuickRequests.pick(label, in: list) else { return notRun }
        var target = ElementTarget.idAndLabel(e.id, e.label)
        if case .element(let id, _, _) = ElementListText.pick(.label(e.label), in: list.elements), id == e.id { target = .label(e.label) }
        let command = Command.clickElement(target, button: .left, count: 1)
        return .command(ParsedCommand(seq: seq, frame: frame.encoded.frameID, sourceLine: command.line, command: command), clicked: e.label)
    }

    /// Where a quick scroll goes: the center of the front app's focused window, in the step's
    /// picture, read when the scroll is next (after an `open-app` before it). Nil when that is
    /// not known (no element identities, Second Hand's own window keeps the focus, no focused
    /// window) or it lies off the picture.
    private func scrollPoint(_ t: TurnState) async -> ActionPoint? {
        guard let targets = dependencies.targets, let focus = await focusOutsideUs(targets), !focus.isOwnProcess,
              let pid = focus.frontmostPID ?? focus.pid, !stopRequested, t.abort == nil else { return nil }
        guard let facts = await untilStopped({ await targets.appFacts(pid: pid) }) ?? nil, let window = facts.focusedWindowFrame else { return nil }
        let center = CGPoint(x: window.midX, y: window.midY)
        return ElementListText.pictureCoordinates(center, mapper(for: t.sentFrame))
    }

    /// The plan made ahead for a request the loop ran itself is not needed: it is dropped (its
    /// planner call interrupted if it is on the wire), so a later request never takes it.
    private func dropAdoptedSpeculation() async {
        guard let s = adoptedSpeculation else { return }
        adoptedSpeculation = nil
        speculationGeneration += 1
        if speculativeCall == s.generation {
            speculativeCall = nil
            await dependencies.session(for: .planner).interrupt()
        }
    }

    // MARK: - Starting while the user talks

    /// The words of the utterance in progress (`VoiceEvent.draft`), or a stable draft (`stable`:
    /// the user paused), before the request they make starts: before the first request of a loop
    /// that has not run yet, or while a session that stays open waits for the next request.
    /// Two things may start early (docs/agent-loop.md, "Starting while the user talks"):
    /// - The words begin with a complete quick `open-app` clause, followed by a joiner and at
    ///   least one more word, or the draft is stable (`EarlyStart.openClause`): that app opens
    ///   now, once, through the same path, safety review and protected-app block as any
    ///   `open-app` (only with `AgentSettings.quickRequests`). Nothing else ever runs early.
    /// - A stable draft that is not a quick request: the request's first model turn goes out
    ///   with the draft as its text, and its reply is read but held: no command runs, no prompt
    ///   shows. The request takes it when its words are the same (`EarlyStart.normalized`);
    ///   otherwise, and when newer words come, on a stop and when the conversation ends, it is
    ///   taken back (`TurnRetracting`) and leaves nothing in the session's history. Only on an
    ///   actor session that can take a turn back, without a planner (its plan belongs in the
    ///   first turn), and not on a live audio session.
    /// Nothing happens in any other state. Never logs the words.
    public func hearDraft(_ text: String, stable: Bool) async {
        guard mayStartEarly else { return }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        if settings.quickRequests { startEarlyOpen(words, stable: stable) }
        let key = EarlyStart.normalized(words)
        if let call = earlyCall, call.key != key { dropEarlyCall(counted: true) } // newer words
        if stable, earlyCall == nil, earlyCallsAllowed, !key.isEmpty { startEarlyCall(words, key: key) }
    }

    /// The reason Hands gets when an early step ends (`ActionExecutor.abortAll`): it stops
    /// watching for the user, as at the end of a request.
    public static let earlyStepReason = "early step done"

    /// A request is being spoken that nothing has started yet: the first one of a loop that has
    /// not run, or the next one of a session waiting for it. Never for a live audio session,
    /// which hears the speech itself.
    private var mayStartEarly: Bool {
        guard !stopRequested, !actorCaps.liveAudioIn else { return false }
        if state == .idle { return !hasRun }
        guard state == .waitingForUser(.nextRequest), nextRequestWaiter != nil else { return false }
        return !conversationOver && !closing
    }

    /// A model call may start early: the actor session can take a turn back, and no planner
    /// call comes before the first turn.
    private var earlyCallsAllowed: Bool {
        guard let model = dependencies.model as? any TurnRetracting, model.canRetract else { return false }
        return dependencies.roles[.planner] == nil && !(settings.planFirst && planningEnabled)
    }

    /// Starts the early `open-app` for the words so far, if they begin with a clause for one
    /// (`EarlyStart.openClauseParts`). At most one opens per utterance (`earlyOpenAttempt`),
    /// whatever came of it; words that name no app are looked up once.
    private func startEarlyOpen(_ words: String, stable: Bool) {
        guard earlyOpenStep == nil, earlyOpenAttempt != earlyGeneration,
              let clause = EarlyStart.openClauseParts(words, stable: stable) else { return }
        let key = (clause.joined ? "and|" : "pause|") + clause.names.joined(separator: "|")
        guard earlyOpenTried.insert(key).inserted else { return }
        let generation = earlyGeneration
        earlyOpenStep = Task { await self.runEarlyOpen(clause.names, joined: clause.joined, generation: generation) }
    }

    private func runEarlyOpen(_ names: [String], joined: Bool, generation: Int) async {
        await openEarly(names, joined: joined, generation: generation)
        earlyOpenStep = nil
    }

    /// The early `open-app`: the one app `names` names (as a quick request finds it), opened as a
    /// model's `open-app` would be, in a step of its own that shows nothing, asks nothing and
    /// leaves no note, with the user's input winning as for any command (`userInterrupted`). After
    /// a pause with no joiner (`joined` false) it opens only when no installed app's name goes on
    /// from the spoken one ("Safari" while "Safari Technology Preview" is installed,
    /// `EarlyStart.isNamePrefixOfLonger`), and not at all when the installed names are not known.
    /// Kept (`earlyOpen`) only when the app came to the front.
    private func openEarly(_ names: [String], joined: Bool, generation: Int) async {
        guard let launcher = dependencies.launcher, let plan = await QuickRequests.resolvePlan([.openApp(names: names)], launcher: launcher),
              case .openApp(let name)? = plan.commands.first, mayStartEarly, generation == earlyGeneration, turn == nil else { return }
        if !joined {
            guard let installed = await launcher.installedAppNames() else { return }
            let spoken = names + [name]
            if spoken.contains(where: { EarlyStart.isNamePrefixOfLonger($0, installed: installed) }) { return }
        }
        // The window after an answer is the request's: nothing runs early in it.
        if let latch = dependencies.latch, await latch.windowActed() != nil { return }
        guard let sent = await encodeLatest(for: actorCaps), mayStartEarly, generation == earlyGeneration, turn == nil else { return }
        earlyOpenAttempt = generation // this utterance's one open, whatever comes of it
        startInterruptMonitor() // the user's input wins, also before the first request
        let (_, sink) = AsyncStream<TurnItem>.makeStream()
        let t = TurnState(number: 0, sentFrame: sent.frame, items: sink)
        t.modelFinished.set() // no model turn: nothing to interrupt
        t.quiet = true
        t.lookedUp[1] = plan.apps[name] // what the check found: no second lookup
        turn = t
        let c = ParsedCommand(seq: 1, frame: sent.frame.encoded.frameID, sourceLine: Command.openApp(name).line, command: .openApp(name))
        await process(c, parsedAt: clock.now(), turn: t)
        sink.finish()
        turn = nil
        await releaseEverything(reason: Self.earlyStepReason)
        if t.inputExecuted > 0 { earlyOpenRan = (generation, t, clock.now()) } // the early picture comes after it
        let ok = t.receipts.last?.outcome == .ok
        guard t.abort == nil, ok, let done = t.openAppWords[1], generation == earlyGeneration else { return }
        var after: ExpectedFocus?
        if case .afterOpenApp = t.expectedFocus { after = t.expectedFocus }
        let app = plan.apps[name]?.first { $0.refusal == nil }
        earlyOpen = EarlyOpen(names: names, app: name, launchable: app, words: done, focusAfter: after)
    }

    /// An `open-app` running for words that will make no request ends where it is (it finishes
    /// as interrupted at its next look).
    private func abortEarlyOpen() {
        guard let t = turn, t.quiet, t.abort == nil else { return }
        t.abort = .stopped
    }

    /// The early app is still in front (the request may skip opening it again).
    private func earlyAppInFront(_ open: EarlyOpen) async -> Bool {
        guard let launcher = dependencies.launcher, let app = open.launchable else { return false }
        return await launcher.isInFront(app)
    }

    private func startEarlyCall(_ text: String, key: String) {
        nextEarlyCallID += 1
        let call = EarlyCall(id: nextEarlyCallID, key: key, text: text, nextRequest: hasRun, generation: earlyGeneration)
        earlyCall = call
        let id = call.id
        call.task = Task { await self.sendEarly(id) }
    }

    /// The early call `id`, current or dropped.
    private func earlyCall(_ id: Int) -> EarlyCall? {
        if let c = earlyCall, c.id == id { return c }
        return droppedCalls.first { $0.id == id }
    }

    /// Sends the early call `id` as the request's first turn would go: after the early
    /// `open-app` (its picture shows the app in front), with the notes that turn would carry, and
    /// a picture taken now (never the one the model saw last). Not for a quick request: the loop
    /// runs that itself.
    private func sendEarly(_ id: Int) async {
        guard let call = earlyCall(id) else { return }
        if let step = earlyOpenStep { await step.value }
        guard !call.dropped, !stopRequested else { return }
        // A quick request the loop can run itself needs no model call; one it cannot (no such
        // app, no one element by the label, a focus that takes no typing) gets one.
        if settings.quickRequests, await quickResolvesNow(call.text) { return }
        guard !call.dropped, !stopRequested else { return }
        if let ran = earlyOpenRan, ran.generation == call.generation {
            // The picture shows what the early `open-app` did: after its settle wait (not counted
            // towards the request's settle time).
            let kept = settleSinceRequest
            await settleAfterTurn(ran.turn, turn: 0)
            settleSinceRequest = kept
            await waitForPicture(after: ran.endedAt)
        } else if call.nextRequest {
            await waitForPicture(after: clock.now())
        }
        guard !call.dropped, !stopRequested else { return }
        if case .sent(let s) = await sendTurn(userText: call.text, receipts: [], notes: earlyNotes(for: call), early: call) {
            call.turn = s // the request takes it, or it is taken back (also when it was dropped meanwhile)
        }
    }

    /// True when `text` is a quick request (by its words, `QuickRequests.parse`) that would run
    /// now: every app it names is one app; a click that is the first part (or comes right after
    /// an app now in front) finds exactly one listed element by the quick path's own matching
    /// (`QuickRequests.matches`, the element list read once); a `type` that is the first part
    /// (or comes right after such an app) finds a focus that takes typing. A click or a `type`
    /// after any other part cannot be judged before it runs: counted as resolving, as before.
    private func quickResolvesNow(_ text: String) async -> Bool {
        guard let steps = QuickRequests.parse(text) else { return false }
        guard let plan = await QuickRequests.resolvePlan(steps, launcher: dependencies.launcher) else { return false }
        var onScreen = true // the screen the part will meet is the one in front now
        for command in plan.commands {
            if stopRequested { return true }
            switch command {
            case .openApp(let name):
                let app = plan.apps[name]?.first { $0.refusal == nil }
                var inFront = false
                if let launcher = dependencies.launcher, let app { inFront = await launcher.isInFront(app) }
                onScreen = inFront
            case .click(let label):
                guard onScreen else { return true }
                guard let sent = await encodeLatest(for: actorCaps) else { return false }
                var marks = TurnMarks()
                _ = await finishElementRead(startElementRead(), for: sent.frame, marks: &marks)
                let list = heldLists[sent.frame.encoded.frameID]
                dropList(sent.frame.encoded.frameID)
                guard let list, QuickRequests.pick(label, in: list) != nil else { return false }
                onScreen = false
            case .type:
                guard onScreen else { return true }
                guard let targets = dependencies.targets else { return false }
                let focus = await focusOutsideUs(targets)
                let takes = focus.map { $0.isUsableFocus && $0.takesText == true } ?? false
                guard takes else { return false }
                onScreen = false
            case .key, .scroll:
                onScreen = false
            }
        }
        return true
    }

    /// The notes the request's first turn will carry if its words are the call's: those
    /// `beginRequest` and `takeEarlyStart` set, then the quick requests the actor never saw.
    private func earlyNotes(for call: EarlyCall) -> [TurnNote] {
        var notes: [TurnNote] = call.nextRequest ? [.nextRequest] : []
        if let open = earlyOpen, EarlyStart.openClause(call.text, stable: true) == open.names {
            notes.append(.text(EarlyStart.openedNote(open.words)))
        }
        if !quickFinished.isEmpty { notes.append(.text(QuickRequests.finishedNote(quickFinished))) }
        return notes
    }

    private func dropEarlyCall(counted: Bool) {
        guard let call = earlyCall else { return }
        earlyCall = nil
        drop(call, counted: counted)
    }

    /// The call is not used: it is taken back once its send has finished or been given up, in a
    /// task of its own that every later send waits for (`settleDroppedCalls`), so a retraction
    /// never meets a newer turn. `counted`: it counts for the next request's timing line.
    private func drop(_ call: EarlyCall, counted: Bool) {
        guard !call.dropped else { return }
        call.dropped = true
        call.counts = counted
        droppedCalls.append(call)
        let id = call.id
        call.settled = Task { await self.takeBack(id) }
    }

    private func takeBack(_ id: Int) async {
        guard let call = droppedCalls.first(where: { $0.id == id }) else { return }
        await call.task?.value
        if let s = call.turn {
            await retract(s)
            if call.counts, call.generation == earlyGeneration { earlyCallsCancelled += 1 }
        }
        droppedCalls.removeAll { $0 === call }
    }

    /// Waits until every dropped call older than `current` (all of them without one) is taken
    /// back. Only older ones: a call never waits for a newer one, so no two wait for each other.
    private func settleDroppedCalls(except current: EarlyCall? = nil) async {
        let limit = current?.id ?? .max
        for call in droppedCalls where call.id < limit { await call.settled?.value }
    }

    /// Takes the newest actor turn back (`TurnRetracting`): it leaves nothing in the session's
    /// history, and its reader ends with the turn and frees the session.
    private func retract(_ s: SentTurn) async {
        await (dependencies.model as? any TurnRetracting)?.retractTurn()
        dropList(s.sent.info.id)
    }

    /// The words in progress make no request (nothing said, the end words, the end of the
    /// conversation): what started early is not used. An app opened stays open.
    private func forgetEarlyStart() {
        abortEarlyOpen()
        dropEarlyCall(counted: false)
        earlyOpen = nil
        earlyOpenTried = []
        earlyOpenRan = nil
        earlyGeneration += 1
        earlyCallsCancelled = 0
    }

    /// A stop: everything started early ends, and an early call is taken back.
    private func cancelEarlyStart() async {
        forgetEarlyStart()
        await settleDroppedCalls()
        await dropAdoptedEarly()
    }

    /// The loop will never run its first request (the warm session it belongs to is dropped:
    /// the command bar closed mid-sentence): an early `open-app` stops where it is, and an early
    /// model call is taken back. Nothing once `run` was called.
    public func abandonEarlyStart() async {
        guard !hasRun else { return }
        if earlyOpenStep != nil {
            requestStop()
            await abortTurn(.stopped)
            await earlyOpenStep?.value
        }
        await cancelEarlyStart()
    }

    /// An early call the request took but will not use (it is a quick request, or it ended
    /// before its first model turn): taken back.
    private func dropAdoptedEarly() async {
        guard let s = adoptedEarly else { return }
        adoptedEarly = nil
        await retract(s)
    }

    /// The request with `text` starts at `start`: it takes what started early for its words.
    /// An app opened early counts when the request still begins with that clause: a quick chain
    /// then runs only its other parts (`runQuickRequest`), and the model is told
    /// (`EarlyStart.openedNote`). If the words changed, nothing is undone. The early call is
    /// taken when its words are the request's (waiting for its send if it is still on its way);
    /// otherwise it is taken back before anything else goes out.
    private func takeEarlyStart(for text: String, requestedAt start: MonotonicInstant) async {
        // An app being opened while the user spoke finishes first: nothing runs beside it. The
        // request has started (thinking), so a stop now stops it, and ends the open too.
        if let step = earlyOpenStep { await step.value }
        if stopRequested {
            await cancelEarlyStart()
            return
        }
        var sentBefore: Double?
        if let call = earlyCall {
            earlyCall = nil
            if call.key == EarlyStart.normalized(text) {
                // Sent by now, or not at all. Its notes read the early `open-app` below: kept until then.
                await call.task?.value
                if let s = call.turn {
                    adoptedEarly = s
                    pictureAfter = nil // its picture was taken while the user spoke, after the last turn
                    let ahead = Double(start.nanoseconds) - Double(s.sendAt.nanoseconds)
                    if ahead > 0 { sentBefore = (ahead / 100_000).rounded() / 10 }
                }
            } else {
                drop(call, counted: true)
            }
        }
        takenEarlyOpen = nil
        var appOpened = false
        // Only while that app is still in front: else a chain opens it again, and the model is not
        // told it is open.
        if let open = earlyOpen, EarlyStart.openClause(text, stable: true) == open.names, await earlyAppInFront(open) {
            takenEarlyOpen = open
            appOpened = true
            pendingNotes.append(.text(EarlyStart.openedNote(open.words)))
        }
        earlyOpen = nil
        earlyOpenTried = []
        await settleDroppedCalls()
        requestEarly = (sentBefore, earlyCallsCancelled, appOpened)
        earlyCallsCancelled = 0
        earlyOpenRan = nil
        earlyGeneration += 1 // the next utterance starts afresh
    }

    /// The early call the request took, for its first model turn: used when the turn would send
    /// the same (its words, receipts and notes) and the same app and window are in front; else
    /// taken back, and the turn is sent as usual.
    private func takeAdoptedEarly(notes: [TurnNote]) async -> SentTurn? {
        guard let s = adoptedEarly else { return nil }
        adoptedEarly = nil
        var same = EarlyStart.normalized(s.input.userText ?? "") == EarlyStart.normalized(pendingUserText ?? "")
        if same { same = s.input.receipts == pendingReceipts }
        if same { same = s.input.notes == notes }
        if same, let targets = dependencies.targets {
            // Read one by one: Swift 6.2 refuses a non-Sendable turn inside `&&`'s right-hand side.
            let now = await focusOutsideUs(targets)
            let frontNow: Int32? = now?.frontmostPID
            let frontThen: Int32? = s.focus?.frontmostPID
            let windowNow: TargetToken? = now?.window
            let windowThen: TargetToken? = s.focus?.window
            let sameFront = frontNow == frontThen
            let sameWindow = windowNow == windowThen
            same = sameFront && sameWindow
        }
        if same { return s }
        await retract(s)
        if var early = requestEarly {
            early.sentBeforeMs = nil
            early.cancelled += 1
            requestEarly = early
        }
        return nil
    }

    // MARK: - One turn

    /// One turn, and its line in the timing log. `again`: the same turn sent again after an
    /// empty reply (no new `turnStarted`); `retries`: how often this turn was sent before.
    private func runTurn(again: Bool = false, retries: Int = 0) async -> TurnResult {
        let start = clock.now()
        let r = await runOneTurn(again: again)
        if let log = timingLog { log.append(timing(r, turn: turnNumber, retries: retries, from: start, to: clock.now())) }
        return r
    }

    /// The timing log's line for a turn: numbers and one word, never text from the task, a
    /// command or the model. `local`: a quick request's step (no model call). The request's
    /// first line also carries its speech timing, when it was spoken.
    private func timing(_ r: TurnResult, turn: Int, retries: Int, from start: MonotonicInstant, to end: MonotonicInstant,
                        local: Bool = false) -> TurnTiming {
        func ms(_ a: MonotonicInstant?, _ b: MonotonicInstant?) -> Double? {
            guard let a, let b else { return nil }
            return TurnTiming.milliseconds(b.nanoseconds >= a.nanoseconds ? b.nanoseconds - a.nanoseconds : 0)
        }
        let m = r.marks
        let speech = requestSpeech
        requestSpeech = nil
        let early = requestEarly
        requestEarly = nil
        var line = TurnTiming(run: runStartedAtMs, at: (Date().timeIntervalSince1970 * 1000).rounded(), turn: turn, retries: retries,
                              settleMs: m.settleNanoseconds.map(TurnTiming.milliseconds),
                              sendToFirstTokenMs: ms(m.sentAt, m.firstTokenAt),
                              firstTokenToFirstCommandMs: m.firstCommandAt.flatMap { ms(m.firstTokenAt ?? $0, $0) },
                              turnTotalMs: ms(start, end) ?? 0, commands: m.commands, end: Self.endWord(r), pictureLongSide: m.pictureLongSide,
                              requestsSent: m.requestsSent, elements: local ? nil : m.elementNumbers, lastInputToFrameMs: m.lastInputToFrameMs,
                              request: settings.staysOpenAfterDone ? requestNumber : nil)
        line.local = local ? 1 : nil
        line.lastSpeechToRequestMs = speech?.toRequestMs
        line.speechEndPauseMs = speech?.endPauseMs
        line.speechSilenceMs = speech?.silenceMs
        line.speechEndedBy = speech?.endedBy?.rawValue
        line.earlyRequestMs = early?.sentBeforeMs
        line.earlyRequest = line.earlyRequestMs == nil ? nil : 1
        line.earlyCallsCancelled = (early?.cancelled ?? 0) > 0 ? early?.cancelled : nil
        line.appOpenedEarly = early?.appOpened == true ? 1 : nil
        return line
    }

    /// How a turn ended, in the timing log's one word.
    private static func endWord(_ r: TurnResult) -> TurnEnd {
        switch r.reply {
        case .empty: return .empty
        case .noCommand: return .noCommand
        case .commands: break
        }
        switch r.abort {
        case .userInterrupt?: return .interrupted
        case .stopped?: return .stopped
        case .stalled?: return .stalled
        case .replan?: return .replan
        case .cannotProceed?: return .paused
        case .unseen?, .holdReleased?, .missed?: return .heldBack
        case .stale?: return .stale
        case .blocked?: return .blocked
        case .declined?: return .declined
        case .question?: return .question
        case nil: break
        }
        switch r.end {
        case .continue: return .continued
        case .done: return .done
        case .question: return .question
        case .interrupted: return .interrupted
        case .failed: return .failed
        case .replan: return .replan
        }
    }

    /// Counts a wait for the screen to settle (after a turn, an answer or a re-plan) towards the
    /// next request's line in the timing log.
    private func noteSettle(from start: MonotonicInstant) {
        let now = clock.now().nanoseconds
        settleSinceRequest = (settleSinceRequest ?? 0) &+ (now >= start.nanoseconds ? now - start.nanoseconds : 0)
    }

    /// How sending a turn ended: sent (its reply is read into `SentTurn.items`), or not, with
    /// the turn's result.
    private enum SendResult {
        case sent(SentTurn)
        case ended(TurnResult)
    }

    /// The first half of an actor turn: the picture and, beside its encode, the element list of
    /// the front window; where keyboard input goes; the request, sent once the session is free.
    /// Its reply is read from then on and waits in `SentTurn.items`. `early`: sent while the user
    /// is still speaking (`hearDraft`): the user's talking and input do not hold it, it takes
    /// nothing from the next request (its settle wait, the last input's mark), and it is not sent
    /// once that call was dropped.
    private func sendTurn(userText: String?, receipts: [Receipt], notes: [TurnNote], early: EarlyCall? = nil) async -> SendResult {
        // A call taken back is out of the session's history before anything else goes out.
        await settleDroppedCalls(except: early)
        let turnStart = clock.now()
        let listRead = startElementRead()
        guard let sent = await encodeLatest(for: actorCaps) else {
            listRead?.timer.cancel()
            return .ended(TurnResult(end: .failed("No screen frame is available (is Screen Recording allowed?)")))
        }
        var marks = TurnMarks()
        if early == nil, let last = lastInputBeforePicture {
            // Negative: no frame came after that input (nothing new was captured).
            let gap = Double(sent.info.capturedAt.nanoseconds) - Double(last.nanoseconds)
            marks.lastInputToFrameMs = (gap / 100_000).rounded() / 10
            lastInputBeforePicture = nil
        }
        marks.pictureLongSide = Int(max(sent.frame.encoded.pixelSize.width, sent.frame.encoded.pixelSize.height).rounded())
        // Where keyboard input goes at this frame: shown to the model, and the first place its
        // keys and typing may go in this turn ("see before you type"). The app in front in it
        // is the turn's working app (rule 4).
        var focusLine: String?
        var expected = ExpectedFocus.unchecked
        var focus: TargetIdentity?
        if let targets = dependencies.targets {
            focus = await focusOutsideUs(targets)
            focusLine = Self.focusLine(focus, policy: lists)
            expected = focus.map { $0.isUsableFocus ? .reading($0, .seen) : .none } ?? .none
        }
        let elements = await finishElementRead(listRead, for: sent.frame, marks: &marks)
        let input = TurnInput(userText: userText, frames: [sent.frame], receipts: receipts, notes: notes, focus: focusLine, elements: elements)

        // Send (unless stop arrived while encoding or waiting for the session)
        let channel = channel(for: dependencies.model)
        let claim = Race<Void>()
        let claimed: Void? = await untilStopped {
            await channel.acquire()
            // Stopped while waiting: nobody will use or release this claim.
            if !claim.finish(()) { await channel.release() }
        }
        if claimed == nil || stopRequested {
            if !claim.finish(nil) { await channel.release() }
            return .ended(TurnResult(end: .continue, abort: .stopped, marks: marks))
        }
        if let early {
            if early.dropped {
                await channel.release()
                return .ended(TurnResult(end: .continue, abort: .stopped, marks: marks))
            }
        } else if speech != nil {
            // The user started talking while this turn was being prepared: nothing was sent.
            await channel.release()
            return .ended(TurnResult(end: .interrupted(.voice), marks: marks))
        } else if let kind = unhandledInterrupt {
            // The user took over between turns. Nothing was sent: keep the input for the resume.
            unhandledInterrupt = nil
            await channel.release()
            await releaseEverything(reason: "user input")
            return .ended(TurnResult(end: .interrupted(kind), marks: marks))
        }
        let sendAt = clock.now()
        marks.sentAt = sendAt
        if early == nil {
            marks.settleNanoseconds = settleSinceRequest
            settleSinceRequest = nil
        }
        let sendError: ModelError?? = await untilStopped { [model = dependencies.model] in
            do { try await model.send(input); return ModelError?.none } catch {
                return error as? ModelError ?? ModelError(kind: .provider, message: "\(error)")
            }
        }
        guard let sendError else {
            // Stopped while sending. The channel stays claimed: a turn may still open on it.
            return .ended(TurnResult(end: .continue, abort: .stopped, marks: marks))
        }
        if let e = sendError {
            await channel.release()
            return .ended(TurnResult(end: .failed(e.message), error: e, marks: marks))
        }
        let (items, itemSink) = AsyncStream<TurnItem>.makeStream()
        let finished = Flag()
        let pulse = StreamPulse()
        let hadText = Flag()
        let reader = Task { [settings, clock = dependencies.clock] in
            await Self.read(channel: channel, sink: itemSink, finished: finished, pulse: pulse, hadText: hadText, initialFrame: sent.frame.encoded.frameID,
                            instantTyping: settings.instantTyping && settings.mode == .streaming,
                            buffered: settings.mode == .classic, clock: clock)
        }
        return .sent(SentTurn(turnStart: turnStart, sent: sent, marks: marks, input: input, expected: expected, working: focus?.frontmostPID,
                              focus: focus, items: items, itemSink: itemSink, finished: finished, pulse: pulse,
                              hadText: hadText, reader: reader, sendAt: sendAt))
    }

    private func runOneTurn(again: Bool) async -> TurnResult {
        turnNumber += 1
        let number = turnNumber
        var turnStart = clock.now()
        if !again { updateContinuation.yield(.turnStarted(number)) }

        // Requests the loop ran itself since the actor's last turn: the actor never saw them.
        let notes = quickFinished.isEmpty ? pendingNotes : pendingNotes + [.text(QuickRequests.finishedNote(quickFinished))]
        let s: SentTurn
        if let early = await takeAdoptedEarly(notes: notes) {
            // Sent while the user was still speaking, with the same words: its reply, held so
            // far, is this turn's. The request counts from now; the settle wait is this request's.
            s = early
            s.marks.settleNanoseconds = settleSinceRequest
            settleSinceRequest = nil
        } else {
            switch await sendTurn(userText: pendingUserText, receipts: pendingReceipts, notes: notes) {
            case .ended(let r): return r
            case .sent(let sent): s = sent
            }
            turnStart = s.turnStart
        }
        let sent = s.sent
        let input = s.input
        let sendAt = s.sendAt
        var marks = s.marks
        let startFrame = sent.info.id

        // The input is with the model now; the next turn starts fresh.
        pendingUserText = nil
        pendingReceipts = []
        pendingNotes = []
        quickFinished = []
        lastActorFrame = sent.info.id

        let items = s.items
        let state = TurnState(number: number, sentFrame: sent.frame, items: s.itemSink, modelFinished: s.finished)
        state.promptRecord = carriedRecord // a question's, if the screen did not settle after its answer
        state.expectedFocus = s.expected
        state.workingApp = s.working
        carriedRecord = nil
        turn = state
        if let kind = unhandledInterrupt { // arrived while sending
            unhandledInterrupt = nil
            await abortTurn(.userInterrupt(kind))
        }
        if speech != nil { await abortTurn(.userInterrupt(.voice)) } // talked over while sending
        if replanPending != nil { await abortTurn(.replan) } // the person acted while this turn was prepared
        if stopRequested { await abortTurn(.stopped) }
        let finishedFlag = s.finished
        let pulse = s.pulse
        let hadText = s.hadText
        let reader = s.reader
        let watchdog = watchStream(turn: number, sentAt: sendAt, pulse: pulse, finished: finishedFlag)

        var firstTokenAt: MonotonicInstant?
        var sawFirstCommand = false
        var sawAction = false // a command other than a `frame` binding
        var usage = TokenUsage()
        var issues: [ParseIssue] = []
        var commandSeqs = Set<Int>()
        for await item in items {
            switch item {
            case .firstToken(let at):
                firstTokenAt = at
                marks.firstTokenAt = at
                await record(.sendToFirstToken, from: sendAt, to: at, turn: number)
            case .thought(let t):
                updateContinuation.yield(.thought(t))
            case .command(let c, let parsedAt):
                if c.command.category != .binding {
                    sawAction = true
                    commandSeqs.insert(c.seq) // the pieces of one streamed `type` are one command
                }
                if !sawFirstCommand {
                    sawFirstCommand = true
                    marks.firstCommandAt = parsedAt
                    await record(.firstTokenToFirstCommand, from: firstTokenAt ?? parsedAt, to: parsedAt, turn: number)
                    // From when the picture was current: a static screen's newest frame may be
                    // old, but it still shows the screen as it was when the turn started.
                    let seen = max(sent.info.capturedAt.nanoseconds, s.turnStart.nanoseconds)
                    await record(.frameToFirstCommand, from: MonotonicInstant(nanoseconds: seen), to: parsedAt, turn: number)
                    if self.state == .thinking { handle(.firstCommand) }
                }
                await process(c, parsedAt: parsedAt, turn: state)
            case .issue(let i):
                updateContinuation.yield(.parseIssue(i))
                await stopAfterBadLine(i, turn: state)
            case .error(let e):
                state.error = e
            case .finished(let u, let reason, let parseIssues):
                usage = u
                marks.requestsSent = u.requestsSent
                state.stopReason = reason
                issues = parseIssues
            }
        }
        watchdog.cancel()
        // After a stop or a stall a silent model may never end its turn; the reader then ends
        // (and frees the session) when the session ends the turn or closes. `stalled` is read
        // first: Swift 6.2 refuses `state` inside the nested right-hand side of `||` and `&&`.
        let stalled = state.abort == .stalled
        if finishedFlag.value || (!stopRequested && !stalled) { await reader.value }
        turn = nil
        updateContinuation.yield(.turnFinished(number, usage))

        // Carry the outcome into the next turn.
        pendingReceipts = state.receipts
        let bad = issues.filter { $0.kind == .invalidArguments || $0.kind == .lineTooLong }
        if !bad.isEmpty { pendingNotes.append(.parseIssues(bad)) }
        if state.declined { pendingNotes.append(.confirmation(approved: false)) }
        // Commands held back are not failures: one line says what ran and what to send again.
        if case .unseen(let h)? = state.abort, let line = HeldBack.note(state.receipts, h) { pendingNotes.append(.text(line)) }
        if state.abort == .stale, let seq = state.staleSeq, let line = HeldBack.note(state.receipts, .afterStale(seq)) {
            pendingNotes.append(.text(line))
        }
        // The click that missed its element has its own receipt; the line is about the rest.
        if state.abort == .missed, let seq = state.missedSeq,
           let line = HeldBack.note(state.receipts.filter { $0.seq != seq }, .afterMissed(seq)) {
            pendingNotes.append(.text(line))
        }
        // A discarded approval is not carried over: the model is not told it was given.
        if state.approvedConfirmations > 0, !state.declined, state.abort != .replan { pendingNotes.append(.confirmation(approved: true)) }

        marks.commands = commandSeqs.count
        marks.elementClicks = state.elementClicks
        marks.labelClicks = state.labelClicks
        marks.pointClicks = state.pointClicks
        var result = TurnResult(end: .continue, error: state.error, inputExecuted: state.inputExecuted, inputOK: state.inputOK,
                                startFrame: startFrame, abort: state.abort, noReply: state.stalledWithoutReply, marks: marks)
        // A finished reply without a command: empty (a passing server fault: its input is kept
        // to send again) or prose only.
        if !sawAction, state.abort == nil, !stopRequested, state.error == nil, state.stopReason == .completed || state.stopReason == .maxTokens {
            result.reply = hadText.value ? .noCommand : .empty
            if result.reply == .empty {
                pendingUserText = input.userText
                pendingReceipts = input.receipts + pendingReceipts
                pendingNotes = input.notes + pendingNotes
            }
        }
        switch state.abort {
        case .userInterrupt(let k)?:
            result.end = .interrupted(k)
        case .stopped?:
            result.end = .continue
        case .stalled?:
            // The request was cancelled: retried like any retryable error if nothing ran.
            result.end = .failed(state.error?.message ?? "The model stopped sending")
        case .replan?:
            result.end = .replan
        case .cannotProceed?:
            result.end = .continue // `targetPause` pauses the run
        case .unseen?:
            result.end = .continue // the next turn looks first
        default:
            if let q = state.question {
                result.end = .question(q)
            } else if let e = state.error, state.stopReason == .error || state.stopReason == nil {
                result.end = .failed(e.message)
            } else if let d = state.doneSummary {
                result.end = .done(d)
            }
        }

        // Nothing ran and the turn failed: keep its input for the retry or the resume.
        if case .failed = result.end, state.inputExecuted == 0 {
            pendingUserText = input.userText
            pendingReceipts = input.receipts + pendingReceipts
            pendingNotes = input.notes + pendingNotes
        }

        // Settle before the next frame (also when keyboard input waits for one: it is looked at next).
        // A `done` taken after `open-app` alone needs no next frame: the loop saw the app in
        // front, and the next request waits for its own picture (`doneWaits`).
        // Read one by one: Swift 6.2 refuses the turn's state inside `&&`'s right-hand side.
        let doneTaken = state.doneSummary != nil
        let notAborted = state.abort == nil
        let onlyAppsInFront = state.inputExecuted == state.appsInFront
        let doneAfterOpenApp = doneTaken && notAborted && onlyAppsInFront && !settings.verifyDone
        if case .interrupted = result.end {} else if !stopRequested, !doneAfterOpenApp, state.inputExecuted > 0 || state.abort?.isUnseen == true,
                                                   !state.settledAfterLastInput || state.abort?.isUnseen == true {
            await settleAfterTurn(state, turn: number)
        }
        latency.record(LatencySample(stage: .turnTotal, from: turnStart, to: clock.now(), turn: number, requestsSent: marks.requestsSent,
                                     elements: marks.elementNumbers))
        if let last = state.lastInputFinishedAt { lastInputBeforePicture = last }
        return result
    }

    // MARK: - The element list

    /// An element list being read for one turn: the read, and the timer that gives up on it.
    private struct ElementRead {
        let startedAt: MonotonicInstant
        /// The read's snapshot (nil: none) and when it came, or nil once the timer gave up first.
        let race: Race<(snapshot: ElementSnapshot?, at: MonotonicInstant)>
        let timer: Task<Void, Never>
    }

    /// Starts reading the element list for an actor turn, beside the picture's encode. Nil when
    /// the list is off or there is no element source.
    private func startElementRead() -> ElementRead? {
        guard settings.elementList, let source = dependencies.elements else { return nil }
        let budget = max(0, settings.elementListBudgetMs), cap = max(0, settings.elementListMaxElements)
        let race = Race<(snapshot: ElementSnapshot?, at: MonotonicInstant)>()
        let start = clock.now()
        Task.detached { [clock = dependencies.clock] in
            let snapshot = await source.snapshot(budgetMs: budget, maxElements: cap)
            race.finish((snapshot, clock.now()))
        }
        // The request never waits longer than the budget plus one Accessibility call for it.
        let wait = UInt64(budget + max(0, settings.elementListCallMs)) * 1_000_000
        let timer = Task.detached { [clock = dependencies.clock] in
            try? await clock.agentSleep(nanoseconds: wait)
            race.finish(nil)
        }
        return ElementRead(startedAt: start, race: race, timer: timer)
    }

    /// The turn's element list as the model reads it (`ElementListText`), in `sent`'s picture
    /// coordinates; it is kept with `sent`'s frame for the clicks by id bound to it. Nil, with
    /// no list kept for that frame, when none was read, it came too late, or no element lies on
    /// the picture: the turn runs as it would without a list.
    private func finishElementRead(_ read: ElementRead?, for sent: SentFrame, marks: inout TurnMarks) async -> String? {
        let frame = sent.encoded.frameID
        guard let read else {
            dropList(frame)
            return nil
        }
        let result = await read.race.value()
        read.timer.cancel()
        // The read's own time, or (too late) how long the request waited for it.
        let end = result?.at ?? clock.now()
        marks.elementsMs = TurnTiming.milliseconds(end.nanoseconds >= read.startedAt.nanoseconds ? end.nanoseconds - read.startedAt.nanoseconds : 0)
        marks.elementsCount = 0
        guard let snapshot = result?.snapshot else {
            dropList(frame)
            return nil
        }
        marks.elementsTruncated = snapshot.truncated
        (marks.elementsSeen, marks.elementsDropped) = (snapshot.seen, snapshot.dropped)
        let mapper = mapper(for: sent)
        guard let text = ElementListText.render(snapshot, mapper: mapper) else {
            dropList(frame)
            return nil
        }
        // Only what the model was shown: an element whose center is off the picture has no line.
        var listed = snapshot
        listed.elements = snapshot.elements.filter { ElementListText.pictureCoordinates($0.center, mapper) != nil }
        marks.elementsCount = listed.elements.count
        heldLists[frame] = listed
        heldListOrder.removeAll { $0 == frame }
        heldListOrder.append(frame)
        while heldListOrder.count > Self.keptLists { heldLists[heldListOrder.removeFirst()] = nil }
        return text
    }

    /// No list was sent with `frame` this time: an id bound to it means nothing.
    private func dropList(_ frame: FrameID) {
        heldLists[frame] = nil
        heldListOrder.removeAll { $0 == frame }
    }

    /// Watches the actor's stream for one turn: no first event within
    /// `firstByteTimeoutMs` of `send`, or no event for `streamIdleTimeoutMs` after that,
    /// cancels the request (`streamStalled`). Runs on the loop's clock.
    private func watchStream(turn number: Int, sentAt: MonotonicInstant, pulse: StreamPulse, finished: Flag) -> Task<Void, Never> {
        let first = actorCaps.isLocal ? settings.localFirstByteTimeoutMs : settings.firstByteTimeoutMs, idle = settings.streamIdleTimeoutMs
        guard first > 0 || idle > 0 else { return Task {} }
        return Task { [weak self, clock = dependencies.clock] in
            while !Task.isCancelled, !finished.value {
                let last = pulse.last
                if last != nil, idle <= 0 { return } // spoke, and gaps are not limited
                if last == nil, first <= 0 {
                    // No limit on the first event: look again an idle period later.
                    do { try await clock.agentSleep(ms: idle) } catch { return }
                    continue
                }
                let limit = last == nil ? first : idle
                // Waiting for the first event counts only from when the request was last sent:
                // the provider's backoff before a resend is not waiting for a reply.
                let since = last ?? max(sentAt, pulse.resentAt ?? sentAt)
                let deadline = since.nanoseconds &+ UInt64(limit) * 1_000_000
                let now = clock.now().nanoseconds
                if now >= deadline {
                    await self?.streamStalled(turn: number, firstEvent: last == nil, afterMs: limit, providerError: pulse.lastRetryError)
                    return
                }
                do { try await clock.agentSleep(nanoseconds: deadline - now) } catch { return }
            }
        }
    }

    /// The actor's stream went quiet: cancel the request and fail the turn with a
    /// retryable error. `runTurnWithRetries` resends it if no input ran; otherwise the
    /// loop pauses as on any provider error in the middle of a turn.
    private func streamStalled(turn number: Int, firstEvent: Bool, afterMs ms: Int, providerError: ModelError?) async {
        guard let t = turn, t.number == number, t.abort == nil, !t.modelFinished.value, !stopRequested else { return }
        if firstEvent, var e = providerError {
            // The request failed before (e.g. HTTP 429) and its resend went unanswered: say what
            // the provider said, not just that it timed out.
            e.retryable = true
            t.error = e
        } else {
            t.stalledWithoutReply = firstEvent // nothing came back at all: resent at once
            let seconds = ms % 1000 == 0 ? "\(ms / 1000)" : String(format: "%.1f", Double(ms) / 1000)
            let message = firstEvent ? "No reply from the model within \(seconds) s" : "The model stopped sending for \(seconds) s"
            t.error = ModelError(kind: .network, message: message, retryable: true)
        }
        await abortTurn(.stalled)
    }

    /// Reads one turn's events. Commands go to `sink` as soon as they parse (streaming)
    /// or all at once after `turnFinished` (classic).
    private static func read(channel: SessionChannel, sink: AsyncStream<TurnItem>.Continuation, finished: Flag, pulse: StreamPulse,
                             hadText: Flag, initialFrame: FrameID, instantTyping: Bool, buffered: Bool, clock: any TimeSource) async {
        var parser = ActionStreamParser(options: .init(instantTyping: instantTyping, initialFrame: initialFrame))
        var held: [TurnItem] = []
        var sawToken = false
        func emit(_ i: TurnItem) {
            if buffered, i.isParsed { held.append(i) } else { sink.yield(i) }
        }
        func emit(_ items: [ParserItem]) {
            for item in items {
                switch item {
                case .command(let c): emit(.command(c, clock.now()))
                case .issue(let i): if i.kind.dropsALine { emit(.issue(i)) }
                }
            }
        }
        defer { sink.finish() }
        while let e = await channel.next() {
            if case .retrying(let error, let seconds) = e {
                // Not a reply: the provider waits, then sends the request again.
                pulse.backoff(until: MonotonicInstant(nanoseconds: clock.now().nanoseconds &+ UInt64(max(0, seconds) * 1_000_000_000)), error: error)
                continue
            }
            pulse.beat(clock.now())
            switch e {
            case .actionText(let t):
                if !sawToken { sawToken = true; sink.yield(.firstToken(clock.now())) }
                if !t.allSatisfy(\.isWhitespace) { hadText.set() } // reasoning (`textDelta`) never counts
                emit(parser.feedItems(t))
            case .textDelta(let t):
                if !sawToken { sawToken = true; sink.yield(.firstToken(clock.now())) }
                sink.yield(.thought(t))
            case .speech, .retrying:
                break
            case .error(let m):
                sink.yield(.error(m))
            case .turnFinished(let usage, let reason):
                finished.set()
                emit(parser.finishItems())
                for h in held { sink.yield(h) }
                sink.yield(.finished(usage, reason, parser.takeIssues()))
                await channel.release()
                return
            }
        }
        finished.set()
        for h in held { sink.yield(h) }
        sink.yield(.error(ModelError(kind: .provider, message: "The model session closed")))
        sink.yield(.finished(TokenUsage(), .error, parser.takeIssues()))
        await channel.release()
    }

    // MARK: - Commands

    private func process(_ c: ParsedCommand, parsedAt: MonotonicInstant, turn t: TurnState) async {
        let cmd = c.command
        let acts = cmd.isInput || cmd.category == .app
        if t.abort != nil {
            // Dropped after an interrupt, decline, stale target or stop.
            if acts, t.abort == .stale {
                addReceipt(Receipt(seq: c.seq, outcome: HeldBack.afterStale(t.staleSeq ?? 0).receipt, startedAt: clock.now(), finishedAt: clock.now()), t)
            }
            if acts, t.abort == .missed {
                addReceipt(Receipt(seq: c.seq, outcome: HeldBack.afterMissed(t.missedSeq ?? 0).receipt, startedAt: clock.now(), finishedAt: clock.now()), t)
            }
            if acts, t.abort == .replan { addReceipt(Receipt(seq: c.seq, outcome: (replanPending ?? .afterAnswer).receipt, startedAt: clock.now(), finishedAt: clock.now()), t) }
            if acts, case .unseen(let h)? = t.abort {
                addReceipt(Receipt(seq: c.seq, outcome: h.receipt, startedAt: clock.now(), finishedAt: clock.now()), t)
            }
            if t.badLine != nil, case .done = cmd, case .unseen(let h)? = t.abort {
                // After a line that did not parse, `done` is not taken: the model is told so.
                addReceipt(Receipt(seq: c.seq, outcome: h.receipt, startedAt: clock.now(), finishedAt: clock.now()), t)
            }
            return
        }
        if t.doneSummary != nil, acts { return } // nothing runs after `done`

        switch cmd.category {
        case .binding:
            return
        case .pointer, .keyboard:
            await runInput(c, parsedAt: parsedAt, turn: t)
        case .timing:
            await runTiming(c, turn: t)
        case .overlay:
            let sent = t.sentFrame
            let bound = mapper(for: c.frame ?? sent.encoded.frameID)
            let mapper = bound ?? mapper(for: sent)
            let r = await dependencies.overlay.draw(c, mapper: mapper)
            addReceipt(r, t)
            await audit(c, verdict: nil, context: nil, receipt: r)
        case .user:
            await runUser(c, turn: t)
        case .app:
            await runOpenApp(c, parsedAt: parsedAt, turn: t)
        }
    }

    /// A line that would have been a command did not parse (`ParseIssue.Kind.dropsALine`):
    /// nothing after it in the turn runs, because the model wrote the rest expecting it to
    /// run first (a `key return` whose `type` was lost would send what is in the box), and a
    /// `done` after it is not taken. What ran before it stands. Once a `done` was taken, or
    /// the turn was already cut short, it changes nothing.
    private func stopAfterBadLine(_ issue: ParseIssue, turn t: TurnState) async {
        guard t.abort == nil, t.doneSummary == nil else { return }
        t.badLine = issue.line
        await abortTurn(.unseen(.afterBadLine(issue.line)))
    }

    /// A click on a listed element, resolved to the center of the element `locate` just found.
    struct LocatedClick: Sendable {
        /// Picked by its label (`ElementListText.pick`).
        var labelChecked: Bool
        /// For the receipt: which element the label picked, when the id written was another.
        var note: String?
    }

    /// `located`: a click on a listed element, resolved to the center `locate` just found.
    private func runInput(_ c: ParsedCommand, parsedAt: MonotonicInstant, turn t: TurnState, located: LocatedClick? = nil) async {
        let sentID = t.sentFrame.encoded.frameID
        let frameID = c.frame ?? sentID
        guard let mapper = mapper(for: frameID) else {
            // Written for a frame it never got (frames come with turns): held back, with the rest.
            let r = Receipt(seq: c.seq, outcome: HeldBack.unseenFrame(frameID).receipt, startedAt: clock.now(), finishedAt: clock.now())
            addReceipt(r, t)
            await audit(c, verdict: nil, context: nil, receipt: r)
            await abortTurn(.unseen(.unseenFrame(frameID)))
            return
        }

        if let target = c.command.elementTarget {
            // A click on a listed element (by label or id): the element is picked from the
            // list and found again now, before the review and before anything is posted, and
            // its center is clicked like any click below.
            guard let found = await locateElement(target, frame: frameID, mapper: mapper, command: c, turn: t) else { return }
            let resolved = ParsedCommand(seq: c.seq, frame: c.frame, sourceLine: c.sourceLine, command: c.command.resolved(at: found.at))
            await runInput(resolved, parsedAt: parsedAt, turn: t, located: found.click)
            return
        }

        // Stale check: the screen changed near the target since the command's frame.
        // Once this turn's own input has run, only changes before that input count:
        // typing into one field must not make the click on the next field stale. A click by
        // id skips it: `locate` has just found its element there and on top.
        let point = c.command.anchor.map { mapper.screenPoint($0) }
        if located == nil, let point, dependencies.frames.hasChanged(since: frameID, until: t.frameBeforeFirstInput, near: point,
                                                               radius: CGFloat(settings.staleRadiusPoints)) {
            // The same drop twice in a row (no input between): the pixels near the target keep
            // changing (a caret, a spinner). If the element under it is the one under it last
            // time, it runs; if not, asking a third time would not help: the run pauses. (Without
            // element identities, as in tests, each drop re-plans as before.)
            let target = RefusedTarget(verb: c.command.keyword, point: point)
            let here = await untilStopped { [targets = dependencies.targets] in await targets?.identity(at: point) } ?? nil
            if t.abort != nil || stopRequested { return }
            let repeated = dependencies.targets != nil && lastStaleDrop.map { $0.target.matches(target, radius: settings.staleRadiusPoints) } == true
            let then = lastStaleDrop?.element
            lastStaleDrop = repeated ? nil : (target, here)
            let sameElement = if let then, let here, then.element != nil, !here.isOwnProcess {
                here.element == then.element && here.window == then.window && here.pid == then.pid
            } else { false }
            if !(repeated && sameElement) {
                let r = Receipt(seq: c.seq, outcome: .skippedStale, startedAt: clock.now(), finishedAt: clock.now())
                addReceipt(r, t)
                await audit(c, verdict: nil, context: nil, receipt: r)
                t.staleSeq = c.seq
                if repeated {
                    targetPause = Self.targetChangedMessage(.pointer)
                    await abortTurn(.cannotProceed)
                } else {
                    await abortTurn(.stale)
                }
                return
            }
        }

        // Safety.
        let points = Self.points(of: c.command, mapper: mapper)
        var context = await untilStopped { [provider = dependencies.context] in
            await provider?.context(at: point) ?? ActionContext()
        } ?? ActionContext()
        if case .drag = c.command, let drop = points.last, points.count > 1, let provider = dependencies.context {
            // A drag acts at both ends: who owns the drop point counts too (a prompt there).
            let atDrop = await untilStopped { await provider.context(at: drop) } ?? ActionContext()
            context.pointerOwnerBundleIDs += atDrop.pointerOwnerBundleIDs
            context.pointerTargetBundleIDs += atDrop.pointerTargetBundleIDs // and a protected app there
        }
        if t.abort != nil { return }
        var reviewed = c
        if case .typeDelta(let fragment) = c.command {
            t.typedSoFar[c.seq, default: ""] += fragment
            reviewed = ParsedCommand(seq: c.seq, frame: c.frame, sourceLine: c.sourceLine, command: .typeDelta(t.typedSoFar[c.seq] ?? fragment))
        }
        // Check A's reference: a prompt earlier in this turn (or a question's, carried over).
        var reference = c.textAlreadyStreamed ? nil : t.promptRecord
        var alwaysCheck = reference != nil
        var focusFacts: FocusFacts?
        if Self.hasReturn(c.command), let targets = dependencies.targets {
            // The send rule looks at the focused box's placeholder and its window's title too.
            let f = await untilStopped { await targets.identity(at: nil) } ?? nil
            focusFacts = f.map { FocusFacts(bundleID: $0.bundleID, role: $0.role, subrole: $0.subrole, title: $0.title, placeholder: $0.placeholder,
                                            windowTitle: $0.windowTitle) }
            if t.abort != nil { return }
        }
        var verdict = dependencies.safety.review(reviewed, context: context, focus: focusFacts,
                                                 request: settings.requestCanApprove ? requestWords : nil)
        var review: Task<SafetyVerdict, Never>?
        if case .confirm(let reason) = verdict, !(t.approvedSeqs.contains(c.seq)) {
            // The person is asked at once; the safety model reviews the same command meanwhile.
            // A BLOCK before the answer closes the prompt; an ALLOW approves only when
            // `safetyModelMayAutoApprove`. Nothing runs before one of them decides.
            let frame = t.sentFrame
            review = Task { await self.reviewWithSafetyModel(reviewed, context: context, reason: reason, frame: frame) }
            // What is reviewed now is what an approval (by the safety model or the user) is for.
            reference = await takeRecord(points: points, reviewed: context)
            alwaysCheck = true
        } else if case .confirm = verdict {
            verdict = .allow // this line was approved already (a later fragment of the same `type`)
        }
        switch verdict {
        case .block(let reason):
            let r = Receipt(seq: c.seq, outcome: .blocked(reason: reason), startedAt: clock.now(), finishedAt: clock.now())
            addReceipt(r, t)
            await audit(c, verdict: verdict, context: context, receipt: r)
            if reason == DefaultSafetyPolicy.systemPromptReason { await pauseForSystemPrompt() } else { await abortTurn(.blocked) }
            return
        case .confirm(let reason):
            let answer = await askUserToConfirm(reason, turn: t, record: reference, review: review)
            if case .blocked(let why) = answer {
                // The safety model's BLOCK came before the person's answer.
                verdict = .block(reason: why)
                let r = Receipt(seq: c.seq, outcome: .blocked(reason: why), startedAt: clock.now(), finishedAt: clock.now())
                addReceipt(r, t)
                await audit(c, verdict: verdict, context: context, receipt: r)
                await abortTurn(.blocked)
                return
            }
            if answer == .allowedByReview { verdict = .allow } // the safety model approved before the person answered
            guard answer == .approved || answer == .allowedByReview else {
                let r = Receipt(seq: c.seq, outcome: answer.receiptOutcome(turn: t, replan: replanPending), startedAt: clock.now(), finishedAt: clock.now())
                addReceipt(r, t)
                await audit(c, verdict: verdict, context: context, receipt: r)
                return
            }
            t.approvedSeqs.insert(c.seq)
        case .allowedByRequest:
            // Said once per command (a streamed `type` is reviewed again for each piece).
            if !t.approvedSeqs.contains(c.seq) { updateContinuation.yield(.approvedByRequest(seq: c.seq)) }
            t.approvedSeqs.insert(c.seq)
        case .allow:
            break
        }
        if t.abort != nil { return }
        if !c.textAlreadyStreamed {
            // The pre-command window after an answer: the hold, then the person's quiet
            // periods. Movement only delays; an action re-plans.
            if reference == nil, let latch = dependencies.latch, await latch.windowActed() != nil {
                reference = await takeRecord(points: points, reviewed: context) // checked only if it waits
            }
            let before = clock.now()
            switch await waitOutWindow() {
            case .acted:
                await refuse(c, Self.usedTheMac, verdict: verdict, context: context, turn: t)
                await replan(.afterAnswer)
                return
            case .neverQuiet:
                await refuse(c, .interrupted, verdict: verdict, context: context, turn: t)
                await abortTurn(.userInterrupt(lastInterruptKind ?? .mouse))
                return
            case .stopped:
                return
            case .clear:
                if clock.now() > before { alwaysCheck = true } // it waited
            case .none:
                break
            }
            if alwaysCheck, let reference, let what = await changed(since: reference, points: points) {
                // Check A: the screen near the target, or where the input goes, changed since
                // it was reviewed. Not run; re-plan (the second time in a row, pause).
                await refuse(c, Replan.changed.receipt, verdict: verdict, context: context, turn: t)
                await checkARefused(RefusedTarget(verb: c.command.keyword, point: points.first), what)
                return
            }
            if stopRequested || t.abort != nil { return }
        }

        // See before you type (docs/agent-loop.md): keys and typing go only to the one expected
        // focus, read right before each post.
        var steps: [KeyboardStep]?
        var clicked: TargetIdentity?
        if Self.isTyping(c.command), !c.textAlreadyStreamed {
            guard let s = Self.keyboardSteps(c.command) else {
                await refuseUnseen(c, .controlCharacter, verdict: verdict, context: context, turn: t)
                return
            }
            steps = s
        } else if let targets = dependencies.targets, case .click(let at, _, _) = c.command, at != nil, let p = points.first {
            clicked = await untilStopped { await targets.identity(at: p) } ?? nil // where the click should put the focus
            if stopRequested || t.abort != nil { return }
            // Just outside the working app's window, on another app: it would come to the front.
            // Every click by coordinates (any button, any count); a click by id was located.
            // After `open-app` the working app is the opened one (rule 3), for this click too.
            if located == nil, case .afterOpenApp = t.expectedFocus {
                _ = await adoptOpenedApp(t, targets)
                if stopRequested || t.abort != nil { return }
            }
            if located == nil, let h = await nearMiss(under: clicked, at: p, turn: t, targets) {
                if stopRequested || t.abort != nil { return }
                await refuseUnseen(c, h, verdict: verdict, context: context, turn: t)
                return
            }
            if stopRequested || t.abort != nil { return }
        }

        // Execute.
        await dependencies.overlay.showIntent(c, mapper: mapper)
        if t.abort != nil || stopRequested { return } // stopped or interrupted while drawing
        if let steps, await !focusIsExpected(t, before: steps.first) {
            if stopRequested || t.abort != nil { return }
            await refuseUnseen(c, t.keyboardEndedBy ?? .noFocus, verdict: verdict, context: context, turn: t)
            return
        }
        if let first = steps?.first, let h = Self.markRefuses(first, t.expectedFocus) {
            await refuseUnseen(c, h, verdict: verdict, context: context, turn: t)
            return
        }
        if t.typingNeedsTextFocus, let first = steps?.first, Self.isTypedText(first), !Self.focusTakesText(t.expectedFocus) {
            // A quick `type`: only into an element known to take typing (without element
            // identities nothing is known, so it does not run).
            await refuseUnseen(c, .noFocus, verdict: verdict, context: context, turn: t)
            return
        }
        t.frameBeforeLastInput = dependencies.frames.latest()?.id ?? frameID
        if t.frameBeforeFirstInput == nil { t.frameBeforeFirstInput = t.frameBeforeLastInput }
        var receipt = if let steps { await runKeyboard(c, steps: steps, mapper: mapper, turn: t) } else { await execute(c, mapper: mapper) }
        if c.command.category == .pointer {
            // Whatever its receipt says, the model has not seen what it did (a `done` waits).
            // With `doneUnseen`, clicks on listed elements that found their element and ran
            // are the exception: they cannot miss it.
            t.pointerInputRan = true
            if case .click = c.command {} else { t.onlyClicksRan = false }
            if located == nil || receipt.outcome != .ok { t.onlyElementClicksRan = false }
        }
        if case .click = c.command, receipt.outcome == .ok {
            if let located {
                t.elementClicks += 1
                if located.labelChecked { t.labelClicks += 1 }
            } else {
                t.pointClicks += 1
            }
        }
        switch c.command {
        case .click(let at, _, _):
            // The next keyboard command waits for the focus to arrive where this clicked (rule C).
            if dependencies.targets == nil {
                t.expectedFocus = .unchecked
            } else if receipt.outcome == .ok, at != nil, let p = points.first {
                t.expectedFocus = .afterClick(target: clicked, point: p, at: receipt.finishedAt)
            } else {
                endKeyboard(t, by: c.command)
            }
        case .drag:
            endKeyboard(t, by: c.command)
        default:
            break
        }
        if receipt.outcome != .ok, let latch = dependencies.latch, await latch.windowActed() == true {
            // Hands refused it because the person acted: the loop takes the re-plan path.
            receipt = Receipt(seq: c.seq, outcome: Self.usedTheMac, startedAt: receipt.startedAt, finishedAt: receipt.finishedAt)
            await replan(.afterAnswer)
        } else if t.abort == .replan, receipt.outcome != .ok {
            receipt = Receipt(seq: c.seq, outcome: (replanPending ?? .afterAnswer).receipt, startedAt: receipt.startedAt, finishedAt: receipt.finishedAt)
        }
        if receipt.outcome == .ok {
            noteHeld(c, mapper: mapper)
            doneRejectedSinceInput = false // input really went out
            if let last = lastChangedRefusal, last.matches(RefusedTarget(verb: c.command.keyword, point: points.first), radius: settings.staleRadiusPoints) {
                lastChangedRefusal = nil // what was refused went through in the end
            }
            lastStaleDrop = nil // input ran: a later drop is not a repeat
            if var r = t.promptRecord {
                // From here the agent's own input changes the screen and the focus by design.
                if r.pixelsUntil == nil { r.pixelsUntil = t.frameBeforeLastInput }
                if Self.movesFocus(c.command) { r.guardsFocus = false }
                t.promptRecord = r
            }
        } else if Self.mayHaveReleased(receipt.outcome), !heldInput.isEmpty, let latch = dependencies.latch, await !latch.isHolding() {
            // Hands let go of everything when the command failed: say so.
            let held = heldInput
            heldInput = []
            if replanPending == nil {
                pendingNotes.append(.text(Self.letGoNote(held, when: "When command \(c.seq) did not run", problem: nil)))
            }
        }
        if !c.textAlreadyStreamed { await record(.commandToExecuted, from: parsedAt, to: receipt.finishedAt, seq: c.seq, turn: t.number) }
        if receipt.outcome == .ok, let note = located?.note { receipt = receipt.noting(note) }
        addReceipt(receipt, t)
        await audit(c, verdict: verdict, context: context, receipt: receipt)
        t.inputExecuted += 1
        t.lastInputFinishedAt = receipt.finishedAt
        t.settledAfterLastInput = false
        if receipt.outcome == .ok { t.inputOK += 1 }
        if receipt.outcome == .blocked(reason: DefaultSafetyPolicy.systemPromptReason), t.abort == nil {
            await pauseForSystemPrompt() // Hands' own last check found the prompt there
        }
        if receipt.outcome == .interrupted, t.abort == nil {
            // The executor saw real user input: release everything now. Its interrupt event
            // may still be in flight (it arrives through the monitor task), so wait for it
            // before the turn ends: it corrects the kind, and a double Escape must stop.
            let seen = interruptCount
            await abortTurn(.userInterrupt(ignoredInterrupt ?? lastInterruptKind ?? .mouse))
            if ignoredInterrupt == nil { await waitForInterruptEvent(after: seen) }
        }
    }

    /// The receipt of a command dropped because the person used the Mac around a prompt
    /// (the same words as Hands' own refusal).
    static let usedTheMac = ReceiptOutcome.failed(reason: "not run: the user clicked, typed or scrolled while the prompt was open or after answering")

    /// Outcomes after which Hands may have let go of everything it held.
    static func mayHaveReleased(_ o: ReceiptOutcome) -> Bool {
        switch o {
        case .failed, .interrupted: true
        case .ok, .skippedStale, .blocked, .needsUser: false
        }
    }

    /// Gives a command that will not run its receipt.
    private func refuse(_ c: ParsedCommand, _ outcome: ReceiptOutcome, verdict: SafetyVerdict?, context: ActionContext, turn t: TurnState) async {
        let r = Receipt(seq: c.seq, outcome: outcome, startedAt: clock.now(), finishedAt: clock.now())
        addReceipt(r, t)
        await audit(c, verdict: verdict, context: context, receipt: r)
    }

    /// The screen points a command acts on: its anchor, and a drag's drop point.
    static func points(of command: Command, mapper: CoordinateMapper) -> [CGPoint] {
        if case .drag(let from, let to) = command { return [mapper.screenPoint(from), mapper.screenPoint(to)] }
        return command.anchor.map { [mapper.screenPoint($0)] } ?? []
    }

    /// Commands that send keys or text to whatever has keyboard focus.
    static func isTyping(_ command: Command) -> Bool {
        switch command {
        case .type, .typeDelta, .key: true
        default: false
        }
    }

    /// Commands that click (and so may move keyboard focus to what they click).
    static func isClick(_ command: Command) -> Bool {
        switch command {
        case .click, .drag: true
        default: false
        }
    }

    /// Hands' reason when the focus moved while it posted (`InputExecutor.focusMovedReason`),
    /// and the person's words for every keyboard command held back by the focus rules
    /// (`isHeldBackForFocus`). The model is told `HeldBack`'s words instead.
    public static let focusMoved = "Focus moved, so I looked again."
    /// The earlier model wording of the rest of such a turn ("not run: dropped because ..."),
    /// still read by the app if a receipt carries it.
    static let lookedAgain = "the focus moved, so I looked again"

    /// True for the receipt reason of a key or typing command held back by the focus rules
    /// (the keyboard part of the turn ended, or the focus is not where the model saw it), and
    /// of the commands held back after it: the person is told `focusMoved`.
    public static func isHeldBackForFocus(_ reason: String) -> Bool {
        let rest: Substring
        if reason.hasPrefix(Receipt.notRunPrefix) { rest = reason.dropFirst(Receipt.notRunPrefix.count) }
        else if reason.hasPrefix("not run in full: ") { rest = reason.dropFirst("not run in full: ".count) }
        else { return false }
        let why = rest.prefix { $0 != ";" }
        if why.hasSuffix(" ended this turn") { return true }
        return [HeldBack.focusMoved, .focusNotAtClick, .noFocus, .focusMovedWhileTyping].contains { $0.why == why }
    }

    /// Keys and typing wait for a new frame after `command` (rules C to E).
    private func endKeyboard(_ t: TurnState, by command: Command) {
        t.expectedFocus = .none
        t.keyboardEndedBy = .endedBy(Self.describe(command))
    }

    /// A command as the model wrote it, for "... ended this turn": `key escape`, `open-app`,
    /// `the Return in your text`.
    static func describe(_ command: Command) -> String {
        switch command {
        case .type(let s), .typeDelta(let s):
            if s.contains(where: TypedText.isReturn) { return "the Return in your text" }
            return s.contains("\t") ? "the Tab in your text" : "your text"
        case .openApp: return "open-app"
        default: return command.line
        }
    }

    /// True if the command presses Return: a chord with Return, or a Return in typed text.
    static func hasReturn(_ command: Command) -> Bool {
        switch command {
        case .key(let chords): chords.contains { $0.key == .named(.return) }
        case .type(let t), .typeDelta(let t): t.contains(where: TypedText.isReturn)
        default: false
        }
    }

    /// What a chord does to the expected focus (rule D).
    static func keyClass(_ chord: KeyChord) -> KeyClass {
        let m = chord.modifiers
        if endsKeyboard(chord) { return .other }
        switch chord.key {
        case .character(let ch):
            if m.isEmpty || m == .shift { return .inPlace }
            if m == .cmd, "acxvzbiu".contains(ch) { return .inPlaceInText }
            if m == [.cmd, .shift], ch == "z" { return .inPlaceInText }
            return m.contains(.cmd) ? .shortcut : .other
        case .named(let n):
            switch n {
            case .space: return m.isEmpty ? .space : m.contains(.cmd) ? .shortcut : .other
            case .left, .right, .up, .down:
                if m.subtracting(.shift).isEmpty { return .inPlace }
                return m.subtracting([.shift, .opt, .cmd]).isEmpty ? .inPlaceInText : m.contains(.cmd) ? .shortcut : .other
            case .delete, .forwardDelete, .home, .end, .pageUp, .pageDown: return m.isEmpty ? .inPlaceInText : m.contains(.cmd) ? .shortcut : .other
            case .tab: return m.isEmpty || m == .shift ? .tab : .other
            case .return: return m.isEmpty ? .returnKey(shift: false) : m == .shift ? .returnKey(shift: true) : m.contains(.cmd) ? .shortcut : .other
            case .escape: return m.isEmpty ? .escape : .other
            default: return m.contains(.cmd) ? .shortcut : .other
            }
        }
    }

    /// Shortcuts with Command that the system or another app handles, or that send the working
    /// app away: Spotlight and the other Command-Space panels, the app switcher, Force Quit,
    /// Lock Screen, the screenshot tools, Quit, Hide, Minimize, and Command with a function key.
    /// Another process may take the focus a long time after them, so the keyboard part of the
    /// turn always ends (rule 2 does not apply).
    static func endsKeyboard(_ chord: KeyChord) -> Bool {
        let m = chord.modifiers
        guard m.contains(.cmd) else { return false }
        switch chord.key {
        case .named(let n):
            switch n {
            case .space, .tab, .escape: return true
            case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19, .f20: return true
            default: return false
            }
        case .character(let ch):
            if m == [.cmd, .ctrl], ch == "q" { return true }
            if m.isSuperset(of: [.cmd, .shift]), "3456".contains(ch) { return true }
            return m.subtracting([.opt, .shift]) == .cmd && "qhm".contains(ch)
        }
    }

    /// A keyboard command as the posts it is checked by: each chord of a `key`; typed text in
    /// runs of characters, with each Tab and each Return (line terminators and keypad Enter,
    /// `TypedText.isReturn`, posted as Return) on its own. Nil if the text has another control
    /// character, which is never typed.
    static func keyboardSteps(_ command: Command) -> [KeyboardStep]? {
        switch command {
        case .key(let chords):
            return chords.map { KeyboardStep(command: .key([$0]), kind: keyClass($0)) }
        case .type(let text), .typeDelta(let text):
            if text.contains(where: TypedText.isForbiddenControl) { return nil }
            let streamed: Bool = if case .typeDelta = command { true } else { false }
            func wrap(_ s: String) -> Command { streamed ? .typeDelta(s) : .type(s) }
            var steps: [KeyboardStep] = []
            var run = ""
            func flush() {
                if !run.isEmpty { steps.append(KeyboardStep(command: wrap(run), kind: .inPlace)) }
                run = ""
            }
            for ch in text {
                if TypedText.isReturn(ch) {
                    flush()
                    steps.append(KeyboardStep(command: wrap("\n"), kind: .returnKey(shift: false)))
                } else if ch == "\t" {
                    flush()
                    steps.append(KeyboardStep(command: wrap("\t"), kind: .tab))
                } else {
                    run.append(ch)
                }
            }
            flush()
            return steps
        default:
            return nil
        }
    }

    /// Rule A: true if keyboard input may be posted now, by the focus read now, in the turn's
    /// working app (rule 4). After a click this waits (up to `clickFocusWaitMs` from the click)
    /// for the focus to arrive there; after Return, Enter, Space or Escape (rule 1), a shortcut
    /// (rule 2) or `open-app` (rule 3) it reads where the focus went. `step`: what is about to
    /// be posted (after a shortcut, typed text waits for a field that takes it).
    private func focusIsExpected(_ t: TurnState, before step: KeyboardStep?) async -> Bool {
        switch t.expectedFocus {
        case .unchecked:
            return true
        case .none:
            return false
        case .reading(let expected, _):
            guard let targets = dependencies.targets else { return true }
            let now = await focusOutsideUs(targets)
            if expected.isSameFocus(as: now), Self.inWorkingApp(now, t.workingApp) { return true }
            t.keyboardEndedBy = .focusMoved
            return false
        case .afterClick(let target, let point, let at):
            guard let targets = dependencies.targets else { return true }
            let typing = step.map(Self.isTypedText) ?? false
            t.expectedFocus = await focusAfterClick(target, point: point, since: at, typing: typing, targets)
            if case .reading(let now, _) = t.expectedFocus { // just read: that is where it is
                t.workingApp = now.frontmostPID // the app the agent clicked into
                return true
            }
            t.keyboardEndedBy = .focusNotAtClick
            return false
        case .afterKey(let effect, let before, let mark, let at, let ended):
            guard let targets = dependencies.targets else { return true }
            var now = await focusAfterKey(effect, before: before, since: at, targets)
            if case .shortcut(_, let typingWaitMs) = effect, typingWaitMs > 0, let step, Self.isTypedText(step), !stopRequested,
               !Self.takesTyping(now, app: before.pid, working: t.workingApp) {
                // A new window or field may get the focus later than the first settled read.
                now = await typingFocusAfterShortcut(before: before, since: at, waitMs: typingWaitMs, working: t.workingApp, targets)
            }
            if let now, !stopRequested, Self.inWorkingApp(now, t.workingApp) {
                t.expectedFocus = .reading(now, mark)
                return true
            }
            t.expectedFocus = .none
            t.keyboardEndedBy = ended
            return false
        case .afterOpenApp:
            guard let targets = dependencies.targets else { return true }
            if await adoptOpenedApp(t, targets) != nil { return true }
            t.expectedFocus = .none
            t.keyboardEndedBy = .endedBy(Self.describe(.openApp("")))
            return false
        }
    }

    /// Rule 3: after a successful `open-app`, the opened app becomes the working app once its
    /// focus is there and the front-app reading names it (`focusAfterOpenApp`): read at the next
    /// keyboard command, or at a click by coordinates when one comes first, so the near-miss
    /// guard judges that click against the opened app, not the one in front before. Its focus,
    /// marked not seen; nil when it did not arrive (the expected focus is left as it was).
    private func adoptOpenedApp(_ t: TurnState, _ targets: any TargetIdentifying) async -> TargetIdentity? {
        guard case .afterOpenApp(let bundleID, let at) = t.expectedFocus else { return nil }
        guard let now = await focusAfterOpenApp(bundleID, since: at, targets), !stopRequested, t.abort == nil else { return nil }
        t.expectedFocus = .reading(now, .notSeen)
        // The app `open-app` brought forward, as its focus names it (the front-app reading
        // agrees by now): the turn's input goes there and nowhere else.
        t.workingApp = now.pid ?? now.frontmostPID
        return now
    }

    /// Rule 4: the app in front is the turn's working app (when both are known).
    static func inWorkingApp(_ now: TargetIdentity?, _ working: Int32?) -> Bool {
        guard let working else { return true }
        return now?.frontmostPID == working
    }

    /// Rules 1 and 2: where the focus is after a key posted at `since`, if `effect` allows it
    /// (nil: it does not). Rule 1 reads it `keyFocusWaitMs` after the key: the same app and the
    /// same window (a new sheet or dialog is another window). Rule 2 reads it once it settled
    /// (it moved and two reads 30 ms apart agree, or `waitMs` passed): the same app.
    private func focusAfterKey(_ effect: KeyEffect, before: TargetIdentity, since: MonotonicInstant, _ targets: any TargetIdentifying) async -> TargetIdentity? {
        switch effect {
        case .commit:
            await pause(until: since, plusMs: settings.keyFocusWaitMs)
            guard let now = await untilStopped({ await targets.identity(at: nil) }) ?? nil, now.isUsableFocus,
                  now.pid == before.pid, now.window == before.window else { return nil }
            return now
        case .shortcut(let waitMs, _):
            let deadline = since.nanoseconds &+ UInt64(max(0, waitMs)) * 1_000_000
            var last: TargetIdentity?
            var found: TargetIdentity?
            while !stopRequested {
                let now = await untilStopped { await targets.identity(at: nil) } ?? nil
                found = now
                if let now, !before.isSameFocus(as: now) {
                    if let last, last.isSameFocus(as: now) { break } // it moved and stays
                    last = now
                } else {
                    last = nil
                }
                if clock.now().nanoseconds >= deadline { break }
                await pause(ms: 30)
            }
            guard let now = found, now.isUsableFocus, now.pid == before.pid else { return nil }
            return now
        }
    }

    /// After a shortcut (rule 2), for a `type`: reads the focus every 30 ms until an element
    /// that takes typing has it in the app the shortcut went to and in the working app, or until
    /// `waitMs` after the shortcut. The newest reading, if it is still in that app (as rule 2
    /// reads it); nil if not. Rule 2 then decides on it.
    private func typingFocusAfterShortcut(before: TargetIdentity, since: MonotonicInstant, waitMs: Int, working: Int32?,
                                          _ targets: any TargetIdentifying) async -> TargetIdentity? {
        let deadline = since.nanoseconds &+ UInt64(max(0, waitMs)) * 1_000_000
        var last: TargetIdentity?
        while !stopRequested {
            last = await untilStopped { await targets.identity(at: nil) } ?? nil
            if Self.takesTyping(last, app: before.pid, working: working) { return last }
            if clock.now().nanoseconds >= deadline { break }
            await pause(ms: 30)
        }
        guard let now = last, now.isUsableFocus, now.pid == before.pid else { return nil }
        return now
    }

    /// The expected focus is a reading of an element that takes typing.
    static func focusTakesText(_ expected: ExpectedFocus) -> Bool {
        if case .reading(let e, _) = expected { return e.takesText == true }
        return false
    }

    /// The focus is an element that takes typing, in app `app` and in the working app.
    static func takesTyping(_ now: TargetIdentity?, app: Int32?, working: Int32?) -> Bool {
        guard let now, now.isUsableFocus, now.pid == app, inWorkingApp(now, working) else { return false }
        return now.takesText == true
    }

    /// A post of typed characters (not a Tab, a Return or a key).
    static func isTypedText(_ step: KeyboardStep) -> Bool { step.kind == .inPlace && step.command.keyword == "type" }

    /// Rule 3: the focus of the app `open-app` brought to the front (its bundle id), once it is
    /// there and the front-app reading agrees, waiting up to `shortcutFocusWaitMs` from `since`.
    /// Nil if it did not arrive. Live, right after the app comes forward, the focus can already
    /// be in it while the reading still names the app in front before (the workspace's
    /// frontmost app refreshes only when the main run loop turns): accepting the focus then
    /// made the old app the working app, and the turn's `type` was held back.
    private func focusAfterOpenApp(_ bundleID: String?, since: MonotonicInstant, _ targets: any TargetIdentifying) async -> TargetIdentity? {
        let deadline = since.nanoseconds &+ UInt64(max(0, settings.shortcutFocusWaitMs)) * 1_000_000
        while !stopRequested {
            if let now = await untilStopped({ await targets.identity(at: nil) }) ?? nil, now.isUsableFocus,
               bundleID.map({ now.bundleID == $0 && (now.frontmostPID == nil || now.frontmostPID == now.pid) }) ?? (now.pid == now.frontmostPID) {
                return now
            }
            if clock.now().nanoseconds >= deadline { return nil }
            await pause(ms: 25)
        }
        return nil
    }

    /// Waits until `ms` after `since` (no wait once that has passed).
    private func pause(until since: MonotonicInstant, plusMs ms: Int) async {
        let due = since.nanoseconds &+ UInt64(max(0, ms)) * 1_000_000
        let now = clock.now().nanoseconds
        guard due > now else { return }
        _ = await untilStopped(cancel: true) { [clock = dependencies.clock] in try? await clock.agentSleep(nanoseconds: due - now) }
    }

    /// Rules 2 and 3: what the expected focus's mark holds back before `step` is posted. Nil:
    /// it may run. A `type` needs an element that takes typing; Return, Enter, Space and Escape
    /// need, after a shortcut, text put in since or a text field or text area, and after
    /// `open-app` are held back. The model is told what ended the keyboard part.
    static func markRefuses(_ step: KeyboardStep, _ expected: ExpectedFocus) -> HeldBack? {
        guard case .reading(let e, let mark) = expected else { return nil }
        let typing = isTypedText(step)
        let commits: Bool = switch step.kind {
        case .returnKey, .escape: true
        case .space: e.takesText != true
        default: false
        }
        switch mark {
        case .seen:
            return nil
        case .notSeen:
            if typing, e.takesText != true { return .endedBy(describe(.openApp(""))) }
            if commits || step.kind == .space { return .endedBy(describe(.openApp(""))) }
            return nil
        case .afterShortcut(let by, let textPut):
            if typing, e.takesText != true { return .endedBy(by) }
            if commits, !textPut, !isTextEntry(e) { return .endedBy(by) }
            return nil
        }
    }

    /// A text field or a text area (rule 2): Return there commits what the model typed or pasted.
    static func isTextEntry(_ e: TargetIdentity) -> Bool {
        guard let role = e.role else { return false }
        return ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role)
    }

    /// Rule C: the focus once it arrived at the clicked element (the same element, an ancestor
    /// or descendant of it, or where that cannot be read an element whose frame holds the click
    /// point), in the same app and window, and stayed there for two reads in a row; `.none` if it
    /// did not arrive within `clickFocusWaitMs`. When the next step types (`typing`), an arrived
    /// focus that takes no typing is not the end of the wait: right after a click on a web page's
    /// text area the page itself (its ancestor) still has the focus, and the text area gets it a
    /// moment later. So it waits, up to `clickTypingFocusWaitMs`, for a focus that takes typing,
    /// stable for two reads; at that cap it gives the newest arrived focus (the caller then judges
    /// it as before: a quick `type` hands over, a model's `type` goes where the focus is).
    private func focusAfterClick(_ target: TargetIdentity?, point: CGPoint, since: MonotonicInstant, typing: Bool,
                                 _ targets: any TargetIdentifying) async -> ExpectedFocus {
        guard let target, target.isUsableFocus else { return .none }
        let arriveBy = since.nanoseconds &+ UInt64(max(0, settings.clickFocusWaitMs)) * 1_000_000
        let typeWait = typing ? max(settings.clickFocusWaitMs, settings.clickTypingFocusWaitMs) : settings.clickFocusWaitMs
        let deadline = since.nanoseconds &+ UInt64(max(0, typeWait)) * 1_000_000
        var previous: TargetIdentity? // the last read, when it had arrived
        while !stopRequested {
            var arrived: TargetIdentity?
            if let found = await untilStopped({ await targets.identity(at: nil) }), let now = found,
               await clickPutFocus(now, at: target, point: point, targets) {
                arrived = now
            }
            if let now = arrived {
                let stable = previous.map { $0.isSameFocus(as: now) } ?? false
                if stable, !typing || now.takesText == true { return .reading(now, .seen) }
            }
            previous = arrived
            let t = clock.now().nanoseconds
            if t >= deadline || (t >= arriveBy && previous == nil) { return previous.map { .reading($0, .seen) } ?? .none }
            await pause(ms: 25)
        }
        return .none
    }

    /// The focus `now` is where a click on `target` at `point` puts it: the same app and window,
    /// and the element itself, an ancestor or descendant of it (where that cannot be read, an
    /// element whose frame holds the point), or any element of an app without element data.
    private func clickPutFocus(_ now: TargetIdentity, at target: TargetIdentity, point: CGPoint, _ targets: any TargetIdentifying) async -> Bool {
        guard now.isUsableFocus, now.pid == target.pid, now.window == target.window else { return false }
        guard let te = target.element else { return true }
        guard let ne = now.element else { return false }
        if ne == te { return true }
        switch await targets.related(ne, te) {
        case true?: return true
        case nil: return now.frame?.contains(point) == true
        case false?: return false
        }
    }

    /// Posts a keyboard command step by step: each step after the first only if the focus read
    /// right before it is still the expected one (rule A), and the expected focus follows each
    /// step (rules D and E). One receipt for the command; when a step finds the focus moved,
    /// the rest of the command and of the turn do not run.
    private func runKeyboard(_ c: ParsedCommand, steps: [KeyboardStep], mapper: CoordinateMapper, turn t: TurnState) async -> Receipt {
        let start = clock.now()
        var finished = start
        for (i, step) in steps.enumerated() {
            if i > 0, await !focusIsExpected(t, before: step) || stopRequested || t.abort != nil {
                // The steps before this one were posted: the command ran in part.
                let h = t.keyboardEndedBy ?? .focusMoved
                if t.abort == nil, !stopRequested { await abortTurn(.unseen(h)) }
                return Receipt(seq: c.seq, outcome: h.partly, startedAt: start, finishedAt: clock.now())
            }
            if i > 0, let h = Self.markRefuses(step, t.expectedFocus) {
                t.keyboardEndedBy = h
                await abortTurn(.unseen(h))
                return Receipt(seq: c.seq, outcome: h.partly, startedAt: start, finishedAt: clock.now())
            }
            // Hands compares again after its own lookup and before each chunk it posts, so at most
            // one chunk can go out after the focus moved.
            if case .reading(let expected, _) = t.expectedFocus, let targets = dependencies.targets, let latch = dependencies.latch {
                await latch.armFocusGuard { expected.isSameFocus(as: await targets.identity(at: nil)) }
            }
            let r = await execute(ParsedCommand(seq: c.seq, frame: c.frame, sourceLine: c.sourceLine, command: step.command), mapper: mapper)
            finished = r.finishedAt
            guard r.outcome == .ok else {
                if step.kind != .inPlace { endKeyboard(t, by: step.command) } // it may have been posted
                if r.outcome == .failed(reason: Self.focusMoved) {
                    // Hands saw the focus move: a key was not posted; typing may have been in part.
                    let typing = Self.isTyping(step.command) && step.command.keyword == "type"
                    let h: HeldBack = typing ? .focusMovedWhileTyping : .focusMoved
                    t.expectedFocus = .none
                    t.keyboardEndedBy = h
                    if t.abort == nil, !stopRequested { await abortTurn(.unseen(h)) }
                    let outcome = typing || i > 0 ? h.partly : h.receipt
                    return Receipt(seq: c.seq, outcome: outcome, startedAt: start, finishedAt: r.finishedAt)
                }
                return Receipt(seq: c.seq, outcome: r.outcome, startedAt: start, finishedAt: r.finishedAt)
            }
            await afterKeyboard(step, turn: t)
        }
        return Receipt(seq: c.seq, outcome: .ok, startedAt: start, finishedAt: finished)
    }

    /// Rules D and E, and 1 to 3: what a posted keyboard step does to the expected focus.
    private func afterKeyboard(_ step: KeyboardStep, turn t: TurnState) async {
        switch step.kind {
        case .inPlace:
            if Self.putsText(step.command) { Self.notePutText(t) }
        case .inPlaceInText:
            // In a text box these edit; elsewhere they act (go back, select, delete): then one
            // with Command is a shortcut (rule 2), and the others end the keyboard part.
            switch t.expectedFocus {
            case .reading(let e, _) where e.takesText == true:
                if case .key(let chords) = step.command, chords.first.map(Self.isPaste) == true { Self.notePutText(t) }
            case .unchecked:
                return
            case .reading(let before, _) where Self.hasCommand(step.command):
                expectAfterShortcut(step, before: before, waitMs: settings.keyFocusWaitMs, typingWaitMs: 0, turn: t)
            default:
                endKeyboard(t, by: step.command)
            }
        case .space:
            switch t.expectedFocus {
            case .reading(let e, _) where e.takesText == true: Self.notePutText(t) // a space typed in place
            case .unchecked: return
            default: expectAfterCommit(step, turn: t)
            }
        case .tab:
            guard case .reading(let before, let mark) = t.expectedFocus, let targets = dependencies.targets else {
                if case .unchecked = t.expectedFocus { return }
                endKeyboard(t, by: step.command)
                return
            }
            let now = await settledFocus(targets)
            if let now, now.isUsableFocus, now.pid == before.pid, now.window == before.window {
                // A focus the model has not seen stays one: no text has gone into the new element.
                let next: FocusMark = switch mark {
                case .seen: .seen
                case .afterShortcut(let by, _): .afterShortcut(by: by, textPut: false)
                case .notSeen: .afterShortcut(by: Self.describe(.openApp("")), textPut: false)
                }
                t.expectedFocus = .reading(now, next)
            } else {
                endKeyboard(t, by: step.command)
            }
        case .returnKey, .escape:
            expectAfterCommit(step, turn: t)
        case .shortcut:
            guard case .reading(let before, _) = t.expectedFocus else {
                endKeyboard(t, by: step.command)
                return
            }
            expectAfterShortcut(step, before: before, waitMs: settings.shortcutFocusWaitMs, typingWaitMs: settings.shortcutTypeWaitMs, turn: t)
        case .other:
            endKeyboard(t, by: step.command)
        }
    }

    /// Rule 1: after Return, Enter, Space or Escape the next keyboard command reads the focus
    /// again (`keyFocusWaitMs` after the key); it goes on only in the same app and window.
    private func expectAfterCommit(_ step: KeyboardStep, turn t: TurnState) {
        guard case .reading(let before, let mark) = t.expectedFocus, dependencies.targets != nil else {
            endKeyboard(t, by: step.command)
            return
        }
        let next: FocusMark = if case .afterShortcut(let by, _) = mark { .afterShortcut(by: by, textPut: false) } else { mark }
        t.expectedFocus = .afterKey(.commit, before: before, mark: next, at: clock.now(), ended: .endedBy(Self.describe(step.command)))
    }

    /// Rule 2: after a shortcut with Command the next keyboard command reads the focus once it
    /// settled, even in a new window, tab or sheet of the same app; from then on its mark is
    /// `afterShortcut`. A `type` waits up to `typingWaitMs` for a field that takes it.
    private func expectAfterShortcut(_ step: KeyboardStep, before: TargetIdentity, waitMs: Int, typingWaitMs: Int, turn t: TurnState) {
        guard dependencies.targets != nil else {
            endKeyboard(t, by: step.command)
            return
        }
        let by = Self.describe(step.command)
        t.expectedFocus = .afterKey(.shortcut(waitMs: waitMs, typingWaitMs: typingWaitMs), before: before, mark: .afterShortcut(by: by, textPut: false),
                                    at: clock.now(), ended: .endedBy(by))
    }

    /// Text went into the expected focus (rule 2: Return may follow).
    private static func notePutText(_ t: TurnState) {
        if case .reading(let e, .afterShortcut(let by, false)) = t.expectedFocus { t.expectedFocus = .reading(e, .afterShortcut(by: by, textPut: true)) }
    }

    /// A step that types characters: typed text, or a character key without Command or Control.
    static func putsText(_ command: Command) -> Bool {
        switch command {
        case .type(let s), .typeDelta(let s): !s.isEmpty
        case .key(let chords): chords.allSatisfy { if case .character = $0.key { $0.modifiers.subtracting(.shift).isEmpty } else { false } }
        default: false
        }
    }

    static func isPaste(_ chord: KeyChord) -> Bool { chord.modifiers == .cmd && chord.key == .character("v") }

    static func hasCommand(_ command: Command) -> Bool {
        if case .key(let chords) = command { return chords.contains { $0.modifiers.contains(.cmd) } }
        return false
    }

    /// The focus after it settled: two reads 30 ms apart agree, or `keyFocusWaitMs` passed.
    private func settledFocus(_ targets: any TargetIdentifying) async -> TargetIdentity? {
        let start = clock.now()
        var last: TargetIdentity?
        while !stopRequested {
            await pause(ms: 30)
            let now = await untilStopped { await targets.identity(at: nil) } ?? nil
            if let last, let now, last.isSameFocus(as: now) { return now }
            last = now
            if clock.now().seconds(since: start) * 1000 >= Double(settings.keyFocusWaitMs) { return now }
        }
        return last
    }

    /// The focus line of a turn (`TurnInput.focus`). Focus in a macOS consent or password
    /// prompt (`DefaultSafetyPolicy.isSystemPrompt`) is named as such, with what to do.
    static func focusLine(_ t: TargetIdentity?, policy: DefaultSafetyPolicy) -> String {
        guard let t else { return "unknown" }
        if t.isOwnProcess { return "Second Hand's own window (click where you want to type first)" }
        if let bundle = t.bundleID, policy.isSystemPrompt(bundle) { return systemPromptFocusLine }
        let app = t.appName ?? "an app"
        guard t.element != nil else { return "\(app) (no focused element reported)" }
        var line = "\(app), \(t.roleDescription ?? "an element")"
        if let title = t.title, !title.isEmpty { line += " \"\(title)\"" }
        return line
    }

    /// A keyboard command that would go somewhere the model has not seen: it does not run,
    /// the rest of the turn is dropped, and the next turn starts from a settled frame.
    private func refuseUnseen(_ c: ParsedCommand, _ h: HeldBack, verdict: SafetyVerdict?, context: ActionContext, turn t: TurnState) async {
        await refuse(c, h.receipt, verdict: verdict, context: context, turn: t)
        await abortTurn(.unseen(h))
    }

    /// A click that just misses the working app's window (docs/agent-loop.md, "A click just
    /// outside the working window"): the element under `p` belongs to another app, that app is
    /// a regular one, and `p` lies outside the working app's focused window by no more than
    /// `nearMissPoints`. Then it is held back: the other app would come to the front and cover
    /// the target. Nil when any of that is not so, or cannot be read: the click runs.
    private func nearMiss(under: TargetIdentity?, at p: CGPoint, turn t: TurnState, _ targets: any TargetIdentifying) async -> HeldBack? {
        guard let working = t.workingApp, let under, !under.isOwnProcess, let other = under.pid, other != working else { return nil }
        guard let otherFacts = await untilStopped({ await targets.appFacts(pid: other) }) ?? nil, otherFacts.isRegular == true else { return nil }
        guard let workingFacts = await untilStopped({ await targets.appFacts(pid: working) }) ?? nil,
              let window = workingFacts.focusedWindowFrame else { return nil }
        let margin = CGFloat(max(0, settings.nearMissPoints))
        guard !window.contains(p), window.insetBy(dx: -margin, dy: -margin).contains(p) else { return nil }
        return .nearMiss(app: workingFacts.name, other: under.appName ?? otherFacts.name)
    }

    /// `click "Label"`, `click eN`, `click eN "Label"`: picks the element from the list sent
    /// with `frame` (`ElementListText.pick`: only what the model was shown counts), finds it
    /// again right before the click (`ElementSource.locate`), and answers its center in
    /// `mapper`'s picture coordinates. A miss (no list held for that frame, no element or
    /// several with the label, an id the list does not hold or did not show, the element
    /// gone, disabled, covered, or off the screen or the picture) gives the command its
    /// receipt and drops the rest of the turn like a stale click, so the next turn has a new
    /// picture and list. Nil then, and when the turn was stopped or dropped meanwhile.
    private func locateElement(_ target: ElementTarget, frame: FrameID, mapper: CoordinateMapper, command c: ParsedCommand,
                               turn t: TurnState) async -> (at: ActionPoint, click: LocatedClick)? {
        let list = heldLists[frame]
        let held: HeldBack
        switch ElementListText.pick(target, in: list?.elements ?? []) {
        case .element(let id, let checked, let instead):
            // A click by label names the element by its label; one by id, by its id.
            let name = checked ? ElementListText.quoted(list?.element(id)?.label ?? target.label ?? "") : "\(id)"
            var miss = ElementMiss.notListed
            if let list, let source = dependencies.elements {
                guard let found = await untilStopped({ await source.locate(id, in: list) }), t.abort == nil, !stopRequested else { return nil }
                switch found {
                case .success(let rect):
                    if let at = ElementListText.pictureCoordinates(CGPoint(x: rect.midX, y: rect.midY), mapper) {
                        return (at, LocatedClick(labelChecked: checked, note: instead.map { "clicked \(name) (\(id), not \($0))" }))
                    }
                    miss = .offScreen // it moved off the picture the command's frame was taken from
                case .failure(let m):
                    miss = m
                }
            }
            held = .elementMissed(name, miss)
        case .notListed(let id):
            held = .elementMissed(id, .notListed)
        case .idNotShown(let id):
            held = .idNotShown(id)
        case .noSuchLabel(let label):
            held = .noSuchLabel(label)
        case .sharedLabel(let label, let ids):
            held = .sharedLabel(label, ids)
        }
        let r = Receipt(seq: c.seq, outcome: held.receipt, startedAt: clock.now(), finishedAt: clock.now())
        addReceipt(r, t)
        await audit(c, verdict: nil, context: nil, receipt: r)
        t.missedSeq = c.seq
        await abortTurn(.missed)
        return nil
    }

    /// Input after which keyboard focus is where the agent put it: a click, a drag, keys.
    static func movesFocus(_ command: Command) -> Bool {
        switch command {
        case .click, .drag: true
        default: command.category == .keyboard
        }
    }

    /// What check A found changed.
    public enum Changed: Sendable {
        /// Something else is under the target, or the screen changed near it.
        case pointer
        /// Another app is in front (or the focus is in Second Hand's own UI).
        case app
        /// Another element has keyboard focus.
        case field
    }

    /// The words of a `targetChanged` pause, for the user.
    public static func targetChangedMessage(_ what: Changed) -> String {
        switch what {
        case .app: "The target app is not in front. Click it, then Resume."
        case .field: "The field the agent was typing into is no longer focused. Click it, then Resume."
        case .pointer: "What the agent was about to act on has changed. Check the screen, then Resume."
        }
    }

    /// The words of the pause when input would reach a macOS consent or password prompt
    /// (a `targetChanged` pause: its text, then Resume).
    public static let systemPromptMessage = "macOS is asking for a permission or a password. Answer it yourself, then Resume."
    /// What the model is told about that pause.
    public static let systemPromptNote = "The input would have gone to a macOS permission or password prompt, so it did not run and the run paused. The user was told to answer the prompt themselves. Never click, type or press keys in such a prompt. Look at the screen again before you continue."
    /// The focus line while keyboard focus is in such a prompt.
    public static let systemPromptFocusLine = "a macOS permission or password prompt (only the user may answer it: do not click, type or press keys in it)"

    /// The policy's app lists (the built-in ones for another policy).
    nonisolated var lists: DefaultSafetyPolicy { (dependencies.safety as? DefaultSafetyPolicy) ?? DefaultSafetyPolicy() }

    /// Input would reach a macOS consent or password prompt (`DefaultSafetyPolicy.systemPromptReason`):
    /// it did not run, the rest of the turn is dropped, and the run pauses until the person has
    /// answered the prompt and resumes.
    private func pauseForSystemPrompt() async {
        lastChangedRefusal = nil
        targetPause = Self.systemPromptMessage
        targetPauseNote = Self.systemPromptNote
        await abortTurn(.cannotProceed)
    }

    /// Takes check A's reference: the newest frame, the element with keyboard focus, and
    /// the element under each of `points`. `reviewed`: the review's own lookup, reused when
    /// there are no element identities.
    private func takeRecord(points: [CGPoint], reviewed: ActionContext?) async -> PromptRecord {
        var r = PromptRecord(frame: dependencies.frames.latest()?.id, points: points)
        if let targets = dependencies.targets {
            r.focus = await focusOutsideUs(targets)
            for p in points { r.pointTargets.append(await untilStopped { await targets.identity(at: p) } ?? nil) }
        } else if let provider = dependencies.context {
            r.focusContext = points.isEmpty && reviewed != nil ? reviewed : await untilStopped { await provider.context(at: nil) }
            for (i, p) in points.enumerated() {
                r.pointContexts.append(i == 0 && reviewed != nil ? reviewed : await untilStopped { await provider.context(at: p) })
            }
        }
        return r
    }

    /// The element with keyboard focus, once it is not in Second Hand's own UI (waits up to
    /// `ownFocusWaitMs` for that). Nil if nothing is known.
    private func focusOutsideUs(_ targets: any TargetIdentifying) async -> TargetIdentity? {
        let start = clock.now()
        while true {
            guard let now = await untilStopped({ await targets.identity(at: nil) }) else { return nil }
            guard now?.isOwnProcess == true, !stopRequested, clock.now().seconds(since: start) * 1000 < Double(settings.ownFocusWaitMs) else {
                return now
            }
            await pause(ms: 50)
        }
    }

    /// Check A, at the last moment, against `r`. Pointer commands: the screen near each
    /// point must be unchanged since the record's frame, and where the record has the element
    /// under a point, the element there now must be the same one (in the same window and
    /// app); an element of Second Hand's own, or none, leaves only the screen check. Keyboard
    /// commands (and commands without a point), while the record guards the focus: the same
    /// app in front, and where both lookups name one, the same focused element in the same
    /// window. Nil: nothing changed.
    private func changed(since r: PromptRecord, points: [CGPoint]) async -> Changed? {
        let radius = CGFloat(settings.staleRadiusPoints)
        if r.checksPixels, let f = r.frame {
            for p in points where dependencies.frames.hasChanged(since: f, until: r.pixelsUntil, near: p, radius: radius) { return .pointer }
        }
        if !points.isEmpty {
            for p in points {
                guard let i = r.index(of: p) else { continue }
                if let targets = dependencies.targets {
                    guard i < r.pointTargets.count, let then = r.pointTargets[i], then.element != nil, !then.isOwnProcess,
                          let found = await untilStopped({ await targets.identity(at: p) }), let now = found, now.element != nil,
                          !now.isOwnProcess else { continue }
                    if now.element != then.element || now.window != then.window || now.pid != then.pid { return .pointer }
                } else if let provider = dependencies.context, i < r.pointContexts.count, let then = r.pointContexts[i] {
                    guard let now = await untilStopped({ await provider.context(at: p) }) else { return nil }
                    if !Self.sameElement(then, now) { return .pointer }
                }
            }
            return nil
        }
        guard r.guardsFocus else { return nil }
        if let targets = dependencies.targets {
            let now = await focusOutsideUs(targets)
            if stopRequested { return nil }
            if now?.isOwnProcess == true { return .app } // keys would go to Second Hand's own UI
            guard let then = r.focus, !then.isOwnProcess else { return nil }
            if now?.frontmostPID != then.frontmostPID { return .app }
            if let a = then.element, let b = now?.element, a != b || then.window != now?.window { return .field }
            return nil
        }
        guard let provider = dependencies.context, let then = r.focusContext,
              let now = await untilStopped({ await provider.context(at: nil) }) else { return nil }
        if then.frontmostBundleID != now.frontmostBundleID { return .app }
        return Self.sameElement(then, now) ? nil : .field
    }

    /// Without element identities: the same role, title, description and secure flag.
    static func sameElement(_ a: ActionContext, _ b: ActionContext) -> Bool {
        a.targetAXRole == b.targetAXRole && a.targetAXTitle == b.targetAXTitle
            && a.targetAXDescription == b.targetAXDescription && a.targetIsSecureTextField == b.targetIsSecureTextField
    }

    /// Check A refused input at `target`: re-plan. If the last refusal was for the same
    /// verb at the same target and that command has not run since, asking the model a third
    /// time would not help: the run pauses with words for the user (`PauseReason.targetChanged`).
    private func checkARefused(_ target: RefusedTarget, _ what: Changed) async {
        if let last = lastChangedRefusal, last.matches(target, radius: settings.staleRadiusPoints) {
            lastChangedRefusal = nil
            targetPause = Self.targetChangedMessage(what)
            if turn != nil { await abortTurn(.cannotProceed) } else { await releaseEverything(reason: "target changed") }
            return
        }
        lastChangedRefusal = target
        await replan(.changed)
    }

    private func execute(_ c: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        noteFirstAction()
        return await dependencies.executor.execute(c, mapper: mapper)
    }

    /// Records the `firstAction` stage at the run's first action.
    private func noteFirstAction() {
        guard let requested = requestedAt else { return }
        requestedAt = nil
        let now = clock.now().nanoseconds
        let elapsed = now > requested.nanoseconds ? now - requested.nanoseconds : 0
        latency.record(LatencySample(stage: .firstAction, nanoseconds: elapsed > pausedNanoseconds ? elapsed - pausedNanoseconds : 0,
                                     turn: turnNumber))
    }

    /// `open-app "Name"`: starts the named app, or brings it to the front, and waits (up to
    /// `openAppWaitMs`) until it is frontmost with a window on screen; if the workspace has not
    /// brought it forward after `openAppActivateMs`, `AppLauncher.activate` does. No pointer, no keyboard,
    /// and no stale check (nothing on the screen is its target). It is a command like any
    /// other for the person's input: in the window after an answer it waits out the hold and
    /// begins in one locked step (an action re-plans); otherwise Hands watches from before it
    /// starts, so input before or during the wait is a takeover. Once the app is in front, the
    /// next keyboard command reads its focus, marked not seen (rule 3): shortcuts run, a `type`
    /// only into an element that takes typing, and Return, Enter, Space and Escape are held
    /// back. Otherwise (it failed, or there are no element identities) the keyboard part of
    /// the turn ends: the next keys wait for a frame that shows where the focus went.
    private func runOpenApp(_ c: ParsedCommand, parsedAt: MonotonicInstant, turn t: TurnState) async {
        guard case .openApp(let name) = c.command else { return }
        endKeyboard(t, by: c.command)
        let start = clock.now()
        guard let launcher = dependencies.launcher else {
            await finishOpenApp(c, .failed(reason: "open-app is not available here"), startedAt: start, bundleID: nil, turn: t)
            return
        }
        let candidates: [LaunchableApp]
        if let found = t.lookedUp.removeValue(forKey: c.seq) {
            candidates = await untilStopped { await launcher.reuse(found, named: name) } ?? [] // a quick request's own check
        } else {
            candidates = await untilStopped { await launcher.apps(named: name) } ?? []
        }
        if t.abort != nil || stopRequested { return }
        let found = candidates.filter { $0.refusal == nil }
        guard let app = found.first else {
            // Only copies it may not start: say why.
            await finishOpenApp(c, .failed(reason: candidates.first?.refusal.map { Self.refusedApp(candidates[0].name, $0) } ?? Self.noSuchApp(name)),
                                startedAt: start, bundleID: nil, turn: t)
            return
        }
        let context = ActionContext(frontmostBundleID: app.bundleID)
        if app.isOwn {
            let verdict = SafetyVerdict.block(reason: Self.protectedApp(app.bundleID ?? app.name))
            await finishOpenApp(c, .blocked(reason: Self.protectedApp(app.bundleID ?? app.name)), verdict: verdict, context: context,
                                startedAt: start, bundleID: app.bundleID, turn: t)
            await abortTurn(.blocked)
            return
        }
        var verdict = dependencies.safety.review(c, context: context)
        // A helper inside a protected app's bundle is protected too.
        for id in app.enclosingBundleIDs {
            if case .block = verdict { break }
            if case .block = dependencies.safety.review(c, context: ActionContext(frontmostBundleID: id)) {
                verdict = dependencies.safety.review(c, context: ActionContext(frontmostBundleID: id))
            }
        }
        if case .confirm = verdict, t.quiet {
            // Nobody is asked while still speaking: the request asks, if it opens the app.
            await finishOpenApp(c, .failed(reason: "\(Receipt.notRunPrefix)it waits for the user's OK"), verdict: verdict, context: context,
                                startedAt: start, bundleID: app.bundleID, turn: t)
            return
        }
        if case .confirm(let reason) = verdict {
            switch await askUserToConfirm(reason, turn: t, record: nil) {
            case .approved: verdict = .allow
            case let answer:
                await finishOpenApp(c, answer.receiptOutcome(turn: t, replan: replanPending), verdict: verdict, context: context,
                                    startedAt: start, bundleID: app.bundleID, turn: t)
                return
            }
        }
        if case .block(let reason) = verdict {
            await finishOpenApp(c, .blocked(reason: reason), verdict: verdict, context: context,
                                startedAt: start, bundleID: app.bundleID, turn: t)
            await abortTurn(.blocked)
            return
        }
        if t.abort != nil || stopRequested { return }
        // The person's input, as for any command.
        if let latch = dependencies.latch {
            if await latch.windowActed() != nil {
                switch await waitOutWindow() {
                case .acted:
                    await finishOpenApp(c, Self.usedTheMac, verdict: verdict, context: context,
                                        startedAt: start, bundleID: app.bundleID, turn: t)
                    await replan(.afterAnswer)
                    return
                case .neverQuiet:
                    await finishOpenApp(c, .interrupted, verdict: verdict, context: context,
                                        startedAt: start, bundleID: app.bundleID, turn: t)
                    await abortTurn(.userInterrupt(lastInterruptKind ?? .mouse))
                    return
                case .stopped:
                    return
                case .none, .clear:
                    break
                }
                guard await latch.beginCommand() else {
                    await finishOpenApp(c, Self.usedTheMac, verdict: verdict, context: context,
                                        startedAt: start, bundleID: app.bundleID, turn: t)
                    await replan(.afterAnswer)
                    return
                }
            } else {
                _ = await latch.beginCommand() // watch from here: input is a takeover
                let quiet = await untilStopped(cancel: true) { await latch.waitForQuiet() } ?? false
                if stopRequested || t.abort != nil { return }
                guard quiet else {
                    await finishOpenApp(c, .interrupted, verdict: verdict, context: context,
                                        startedAt: start, bundleID: app.bundleID, turn: t)
                    await abortTurn(.userInterrupt(lastInterruptKind ?? .mouse))
                    return
                }
            }
        }
        noteFirstAction()
        t.frameBeforeLastInput = dependencies.frames.latest()?.id ?? t.sentFrame.encoded.frameID
        if t.frameBeforeFirstInput == nil { t.frameBeforeFirstInput = t.frameBeforeLastInput }
        let several = found.count > 1 ? " Several apps are named \(name); this one is at \(app.path ?? "an unknown place")\(app.isRunning ? " (it was running)" : "")." : ""
        defer {
            t.inputExecuted += 1
            t.lastInputFinishedAt = clock.now()
            t.settledAfterLastInput = false
        }
        if await launcher.isInFront(app) {
            t.inputOK += 1
            t.appsInFront += 1
            t.openAppWords[c.seq] = Self.alreadyInFront(app.name)
            await finishOpenApp(c, .ok, verdict: verdict, context: context, note: Self.alreadyInFront(app.name) + several,
                                startedAt: start, bundleID: app.bundleID, turn: t)
            return
        }
        guard await untilStopped({ await launcher.open(app) }) ?? false else {
            if stopRequested || t.abort != nil { return }
            await finishOpenApp(c, .failed(reason: Self.couldNotOpen(app.name)), verdict: verdict, context: context,
                                startedAt: start, bundleID: app.bundleID, turn: t)
            return
        }
        let deadline = start.nanoseconds &+ UInt64(max(0, settings.openAppWaitMs)) * 1_000_000
        // The workspace's request to come forward may not be honoured (an app behind another
        // one): then bring it forward another way, until that is done once.
        var activateAt: UInt64? = clock.now().nanoseconds &+ UInt64(max(0, settings.openAppActivateMs)) * 1_000_000
        while true {
            if stopRequested { return }
            if t.abort != nil {
                // The person took over during the wait: it ends here.
                await finishOpenApp(c, .interrupted, verdict: verdict, context: context, startedAt: start, bundleID: app.bundleID, turn: t)
                return
            }
            if await launcher.isInFront(app) {
                t.inputOK += 1
                t.appsInFront += 1
                t.openAppWords[c.seq] = Self.opened(app.name)
                await finishOpenApp(c, .ok, verdict: verdict, context: context, note: Self.opened(app.name) + several,
                                    startedAt: start, bundleID: app.bundleID, turn: t)
                return
            }
            if clock.now().nanoseconds >= deadline {
                await finishOpenApp(c, .failed(reason: Self.didNotComeToFront(app.name)), verdict: verdict, context: context,
                                    startedAt: start, bundleID: app.bundleID, turn: t)
                return
            }
            if let at = activateAt, clock.now().nanoseconds >= at {
                activateAt = await launcher.activate(app) ? nil : at &+ UInt64(max(50, settings.openAppActivateMs)) * 1_000_000
                continue
            }
            await pause(ms: 50)
        }
    }

    /// The end of one `open-app`: its receipt (from `start`), audit entry and note. An actor
    /// method, not a local function: Swift 6.2 takes a local async function for a nonisolated
    /// one and refuses to send it the turn, which `runOpenApp`'s `defer` uses as well.
    private func finishOpenApp(_ c: ParsedCommand, _ outcome: ReceiptOutcome, verdict: SafetyVerdict? = nil, context: ActionContext? = nil,
                               note: String? = nil, startedAt start: MonotonicInstant, bundleID: String?, turn t: TurnState) async {
        let r = Receipt(seq: c.seq, outcome: outcome, startedAt: start, finishedAt: clock.now(), frameAfter: dependencies.frames.latest()?.id)
        addReceipt(r, t)
        await audit(c, verdict: verdict, context: context, receipt: r)
        if let note, !t.quiet { pendingNotes.append(.text(note)) }
        if outcome == .ok, dependencies.targets != nil, t.abort == nil {
            // Rule 3: this app is the working app now; its focus is read at the next key.
            t.expectedFocus = .afterOpenApp(bundleID: bundleID, at: clock.now())
        }
    }

    /// The receipt reason when no installed app has the name.
    public static func noSuchApp(_ name: String) -> String { "No app named \(name) is installed." }
    /// `open-app`'s notes and receipt reasons, in one place (the app shows them: `LoopWording`).
    public static func opened(_ app: String) -> String { "Opened \(app)." }
    public static func alreadyInFront(_ app: String) -> String { "\(app) was already in front." }
    public static func didNotComeToFront(_ app: String) -> String { "\(app) did not come to the front." }
    public static func couldNotOpen(_ app: String) -> String { "\(app) could not be opened." }
    public static func protectedApp(_ app: String) -> String { "\(app) is protected; Second Hand does not operate it" }

    /// The receipt reason when every app with the name is one `open-app` may not start.
    public static func refusedApp(_ name: String, _ why: LaunchRefusal) -> String {
        switch why {
        case .notInApplicationsFolder: "\(name) is not in an Applications folder, so it was not opened."
        case .quarantined: "\(name) was downloaded and has not been opened by the person yet, so it was not opened."
        }
    }

    private func runTiming(_ c: ParsedCommand, turn t: TurnState) async {
        let start = clock.now()
        var outcome = ReceiptOutcome.ok
        switch c.command {
        case .wait(let ms):
            await pause(ms: min(max(0, ms), settings.maxWaitMs))
        case .waitChange(let timeout):
            if settings.mode == .classic {
                await pause(ms: settings.classicPauseMs)
            } else {
                // Changes since the last input, or (none yet this turn) since the frame the
                // model is looking at: what appeared while it was thinking counts.
                let after = t.frameBeforeLastInput ?? t.sentFrame.encoded.frameID
                let limit = min(timeout ?? settings.waitChangeTimeoutMs, settings.maxWaitMs)
                let r = await settle(after: after, timeoutMs: limit)
                if let last = t.lastInputFinishedAt { await record(.actionToSettle, from: last, to: clock.now(), seq: c.seq, turn: t.number) }
                // Report the wait that really happened (long waits are capped at maxWaitMs).
                if let r, r.timedOut, !r.changed { outcome = .failed(reason: "no change within \(limit) ms") }
            }
            t.settledAfterLastInput = true
        default:
            break
        }
        let r = Receipt(seq: c.seq, outcome: outcome, startedAt: start, finishedAt: clock.now(), frameAfter: dependencies.frames.latest()?.id)
        addReceipt(r, t)
        await audit(c, verdict: nil, context: nil, receipt: r)
    }

    private func runUser(_ c: ParsedCommand, turn t: TurnState) async {
        let now = clock.now()
        switch c.command {
        case .say(let text):
            updateContinuation.yield(.say(text))
            addReceipt(Receipt(seq: c.seq, outcome: .ok, startedAt: now, finishedAt: now), t)
        case .ask(let q):
            t.question = q
            addReceipt(Receipt(seq: c.seq, outcome: .needsUser, startedAt: now, finishedAt: now), t)
            await abortTurn(.question)
        case .confirm(let reason, _):
            let answer = await askUserToConfirm(reason, turn: t, record: nil)
            addReceipt(Receipt(seq: c.seq, outcome: answer == .approved ? .ok : answer.receiptOutcome(turn: t, replan: replanPending),
                               startedAt: now, finishedAt: clock.now()), t)
        case .done(let summary):
            if !settings.verifyDone, let h = doneWaits(t) {
                // Written before the model could see what its input did (a click may miss, a
                // line may be lost, Return may repeat a sum): the turn ends, and the next one,
                // with the picture after that input, may say done.
                addReceipt(Receipt(seq: c.seq, outcome: h.receipt, startedAt: now, finishedAt: now), t)
                await abortTurn(.unseen(h))
                break
            }
            t.doneSummary = summary
            addReceipt(Receipt(seq: c.seq, outcome: .ok, startedAt: now, finishedAt: now), t)
        default:
            break
        }
        await audit(c, verdict: nil, context: nil, receipt: t.receipts.last { $0.seq == c.seq })
    }

    /// Why a `done` in turn `t` waits for the next picture; nil when it is taken now. By
    /// default it waits after any input of the turn (keys, typing, clicks, an `open-app` that
    /// failed): the model has not seen a picture taken after it. When the only input of the
    /// turn was `open-app` that the loop saw come to the front, it is taken at once: the loop
    /// checked the result itself. With `doneUnseen` it waits only after input by coordinates
    /// (a click on a listed element that ran cannot miss it).
    private func doneWaits(_ t: TurnState) -> HeldBack? {
        if settings.doneUnseen {
            guard t.pointerInputRan, !t.onlyElementClicksRan else { return nil }
            return .doneBeforeSeeing(t.onlyClicksRan ? "clicks" : "mouse input")
        }
        return t.inputExecuted > 0 && t.inputExecuted != t.appsInFront ? .doneBeforeSeeing("actions") : nil
    }

    /// Blocks on the user's approval. A decline drops the rest of the turn. What the agent
    /// holds is let go for the wait and pressed again after it; a held mouse button is not
    /// (it may have dropped something), so the pending command does not run and the turn
    /// ends with a note.
    ///
    /// A new prompt never opens while the last answer's window is open: it waits that out
    /// first, and if the person acted in it, the loop re-plans instead. `record` (check A's
    /// reference, taken at the review) is taken now if not given; every later command of
    /// the turn is held to it too. After an approval in the app the hold and the person's
    /// quiet periods pass before anything else happens.
    ///
    /// `review`: the safety model's review of the same command, running beside the prompt. A
    /// BLOCK, or an ALLOW (only with `safetyModelMayAutoApprove`), that comes before the
    /// person's answer closes the prompt and decides, as an answer given by code would (input
    /// during the wait is a takeover). Any other reply, or one after the answer, changes nothing.
    private func askUserToConfirm(_ reason: String, turn t: TurnState, record given: PromptRecord?,
                                  review: Task<SafetyVerdict, Never>? = nil) async -> ConfirmAnswer {
        switch await waitOutWindow() {
        case .acted:
            await replan(.afterAnswer)
            return .ended
        case .neverQuiet:
            await abortTurn(.userInterrupt(lastInterruptKind ?? .mouse))
            return .ended
        case .stopped:
            return .ended
        case .none, .clear:
            break
        }
        if t.abort != nil || stopRequested { return .ended }
        let held = await releaseHeldForWait()
        let record: PromptRecord
        if let given { record = given } else { record = await takeRecord(points: [], reviewed: nil) }
        if t.abort != nil || stopRequested { return .ended }
        t.promptRecord = record
        promptShownAt = clock.now()
        if let latch = dependencies.latch, await !latch.promptShown(at: promptShownAt!) { // before anyone can see it
            await replan(.afterAnswer) // the person acted in the last answer's window just now
            return .ended
        }
        let id = PromptID()
        pendingPromptID = id
        updateContinuation.yield(.confirmationNeeded(reason: reason, id: id))
        handle(.needsUser(.confirmation(reason)))
        let reviewWatch = review.map { review in
            Task { [weak self] in
                let verdict = await review.value
                await self?.safetyArrived(verdict, for: id)
            }
        }
        let (reply, outcome) = await waitForUser()
        reviewWatch?.cancel() // a verdict from now on is for a prompt that is gone (`safetyArrived` checks the id)
        if case .confirmed(let approved, _, _) = reply {
            switch outcome {
            case .takeover(let kind):
                // Input during the wait did not give this answer: the user took over.
                handle(.userConfirmed(approved: approved))
                await abortTurn(.userInterrupt(kind))
                return .ended
            case .acted:
                // The person used the Mac while the prompt was open: nothing planned runs.
                handle(.userConfirmed(approved: approved))
                await replan(.duringPrompt)
                return .ended
            case .clean, .tooSoon:
                break
            }
        }
        if case .reviewed(let verdict) = reply, case .takeover(let kind) = outcome {
            // The safety model decided, but the person used the Mac during the wait: a takeover.
            handle(.safetyReviewed(allowed: verdict == .allow))
            await abortTurn(.userInterrupt(kind))
            return .ended
        }
        switch reply {
        case .confirmed(true, _, _):
            handle(.userConfirmed(approved: true))
            t.approvedConfirmations += 1
            return await afterApproval(held: held, record: record, turn: t, answer: .approved)
        case .confirmed(false, _, _):
            handle(.userConfirmed(approved: false))
            t.declined = true
            _ = await restoreHeld(held, record: record, replanIfChanged: false)
            await abortTurn(.declined)
            return .declined
        case .reviewed(.block(let why)):
            handle(.safetyReviewed(allowed: false))
            _ = await restoreHeld(held, record: record, replanIfChanged: false)
            return .blocked(why)
        case .reviewed:
            handle(.safetyReviewed(allowed: true))
            return await afterApproval(held: held, record: record, turn: t, answer: .allowedByReview)
        case .stop, .answer:
            await abortTurn(.stopped)
            return .ended
        }
    }

    /// After an approval: the window after the answer, then what was held is pressed again.
    private func afterApproval(held: [HeldInput], record: PromptRecord, turn t: TurnState, answer: ConfirmAnswer) async -> ConfirmAnswer {
        switch await waitOutWindow() {
        case .acted:
            await replan(.afterAnswer)
            return .ended
        case .neverQuiet:
            await abortTurn(.userInterrupt(lastInterruptKind ?? .mouse))
            return .ended
        case .stopped:
            return .ended
        case .none, .clear:
            break
        }
        guard await restoreHeld(held, record: record) else {
            if t.abort == nil, replanPending == nil, targetPause == nil { await abortTurn(.holdReleased) }
            return .ended
        }
        return answer
    }

    /// The safety model's verdict on the command whose prompt `id` is open. A BLOCK, or an
    /// ALLOW (it gives one only with `safetyModelMayAutoApprove`), ends the wait as an answer
    /// given by code would; a CONFIRM, a failure or a timeout leaves it to the person. While the
    /// person's own answer is being judged, it is kept for the case that answer is refused.
    private func safetyArrived(_ verdict: SafetyVerdict, for id: PromptID) async {
        if case .confirm = verdict { return }
        guard pendingPromptID == id, userWait != nil else { return } // answered, stopped or replaced
        if answering {
            heldSafetyVerdict = (id, verdict)
            return
        }
        answering = true
        let outcome = await judgeAnswer(.programmatic, at: clock.now(), question: false)
        answering = false
        guard pendingPromptID == id, let w = userWait else { return }
        userWait = nil
        pendingPromptID = nil
        w.resume(returning: (.reviewed(verdict), outcome))
    }

    // MARK: - Held input

    /// Lets go of everything the agent holds before a wait for the user (the user acts in
    /// the HUD meanwhile, and a held key or button would change what their input does).
    /// Returns what was held.
    private func releaseHeldForWait() async -> [HeldInput] {
        let held = heldInput
        if !held.isEmpty { await releaseEverything(reason: "waiting for the user") }
        releasedForWait = held
        return held
    }

    /// After the answer: presses held keys again, so the run continues as the model left
    /// it. A held mouse button is not pressed again: letting it go may have dropped what it
    /// dragged. Nor are keys if check A finds the focus changed since `record` (they would
    /// go somewhere else): the loop re-plans. Then, or if a key cannot be pressed again, the
    /// model is told what was let go and nothing stays held. False in those cases.
    private func restoreHeld(_ held: [HeldInput], record: PromptRecord?, replanIfChanged: Bool = true) async -> Bool {
        guard !held.isEmpty, !stopRequested else {
            releasedForWait = []
            return true
        }
        if held.contains(where: \.isMouse) {
            releasedForWait = []
            pendingNotes.append(.text(Self.letGoNote(held, when: "While Second Hand waited for the user", problem: nil)))
            return false
        }
        if let record, let what = await changed(since: record, points: []) {
            if replanIfChanged {
                await checkARefused(RefusedTarget(verb: "hold", point: nil), what) // its note names what was let go
            } else {
                releasedForWait = []
                pendingNotes.append(.text(Self.letGoNote(held, when: "While Second Hand waited for the user",
                                                         problem: "the focus changed, so it was not pressed again")))
            }
            return false
        }
        for h in held {
            let r = if let latch = dependencies.latch { await latch.restore(h.command, mapper: h.mapper) } else { await execute(h.command, mapper: h.mapper) }
            await audit(h.command, verdict: nil, context: nil, receipt: r)
            guard r.outcome == .ok else {
                if replanPending == nil, turn?.abort != .replan, let latch = dependencies.latch, await latch.windowActed() == true {
                    await replan(.afterAnswer) // Hands refused it because the person acted
                }
                if replanPending != nil || turn?.abort == .replan { return false } // that re-plan's note says it
                await releaseEverything(reason: "could not hold again")
                releasedForWait = []
                pendingNotes.append(.text(Self.letGoNote(held, when: "While Second Hand waited for the user",
                                                         problem: "\(h.name) could not be pressed again (\(r.outcome.summary))")))
                return false
            }
            heldInput.append(h)
        }
        releasedForWait = []
        return true
    }

    /// Tells the model what it held was let go (`when`: a phrase like "While Second Hand
    /// waited for the user").
    static func letGoNote(_ held: [HeldInput], when: String, problem: String?) -> String {
        var note = "\(when), Second Hand let go of what you held (\(held.map(\.name).joined(separator: ", ")))."
        if let problem { note += " \(problem.prefix(1).uppercased() + problem.dropFirst())." }
        return note + " Nothing is held now. Look at the screen again before you continue."
    }

    /// Releases every key and button and forgets what was held.
    private func releaseEverything(reason: String) async {
        await dependencies.executor.abortAll(reason: reason)
        heldInput = []
    }

    /// Keeps `heldInput` in step with a command that ran.
    private func noteHeld(_ c: ParsedCommand, mapper: CoordinateMapper) {
        switch c.command {
        case .hold(let target):
            if !heldInput.contains(where: { $0.target == target }) { heldInput.append(HeldInput(target: target, command: c, mapper: mapper)) }
        case .release(.all):
            heldInput = []
        case .release(.key(let k)):
            heldInput.removeAll { $0.target == .key(k) }
        case .release(.mouse(let b)):
            heldInput.removeAll { $0.target == .mouse(b) }
        default:
            break
        }
    }

    /// Asks the safety role about a command the local policy flagged, with the turn's `frame`.
    /// The model may escalate to a block; it may only approve on its own when settings allow it.
    private func reviewWithSafetyModel(_ c: ParsedCommand, context: ActionContext, reason: String, frame: SentFrame) async -> SafetyVerdict {
        var lines = earlierRequestLines + ["The user's task: \(task)",
                                           "The assistant wants to run: \(AuditRecord.redactedLine(c.command))"]
        if let title = context.targetAXTitle { lines.append("Target: \"\(title)\" (\(context.targetAXRole ?? "unknown role")) in \(context.frontmostBundleID ?? "unknown app")") }
        lines.append("A local rule flagged it: \(reason)")
        lines.append("Reply ALLOW, CONFIRM or BLOCK on the first line, then one short reason.")
        let reply = await callRole(.safety, TurnInput(userText: lines.joined(separator: "\n"), frames: [frame]))
        guard let r = reply.flatMap({ RoleReply.parse($0, allowed: ["ALLOW", "CONFIRM", "BLOCK"]) }) else { return .confirm(reason: reason) }
        switch r.verdict {
        case "BLOCK": return .block(reason: r.reason.isEmpty ? reason : "safety check: \(r.reason)")
        case "ALLOW" where settings.safetyModelMayAutoApprove: return .allow
        default: return .confirm(reason: r.reason.isEmpty || r.verdict == "ALLOW" ? reason : "\(reason) (\(r.reason))")
        }
    }

    // MARK: - Settling, roles, checks

    /// Before the next turn's picture: the screen settles after this turn's input. Only what
    /// happened after the last input was posted counts. Live, after quick clicks (Calculator's
    /// keys about 90 ms apart) an earlier click's change, and quiet counted before the last
    /// click, ended the settle 35 to 53 ms after it, before its own result showed. So the
    /// picture is taken no earlier than `settleQuietMs` after the last input, and after
    /// `settleQuietMs` without change from the last input or the last change after it,
    /// whichever is later. When nothing has changed since the frame before the last input, the
    /// app has until `turnChangeTimeoutMs` after that input to start; `turnSettleTimeoutMs`
    /// caps the whole wait.
    private func settleAfterTurn(_ t: TurnState, turn number: Int) async {
        let settleStart = clock.now()
        defer { noteSettle(from: settleStart) }
        if settings.mode == .classic {
            await pause(ms: settings.classicPauseMs)
            return
        }
        let frames = dependencies.frames
        let deadline = settleStart.nanoseconds &+ UInt64(max(0, settings.turnSettleTimeoutMs)) * 1_000_000
        /// Milliseconds from now until `t` (never past the deadline), 0 once it has passed.
        func msUntil(_ t: UInt64) -> Int {
            let end = min(t, deadline), now = clock.now().nanoseconds
            return end > now ? Int((end - now + 999_999) / 1_000_000) : 0
        }
        guard let last = t.lastInputFinishedAt, let base = t.frameBeforeLastInput else {
            // No input of this turn to look after (input held back): wait for quiet.
            _ = await settle(after: nil, timeoutMs: settings.turnSettleTimeoutMs)
            return
        }
        let quietAfterInput = last.nanoseconds &+ UInt64(max(0, settings.settleQuietMs)) * 1_000_000
        // Never sooner than the quiet time after the last input.
        let first = msUntil(quietAfterInput)
        if first > 0 { await pause(ms: first) }
        if stopRequested { return }
        if !frames.hasChanged(since: base, near: nil, radius: 0) {
            // Nothing yet: give the app until `turnChangeTimeoutMs` after the input to start. An
            // action that changes nothing costs only that.
            let wait = msUntil(last.nanoseconds &+ UInt64(max(0, settings.turnChangeTimeoutMs)) * 1_000_000)
            if wait > 0 { _ = await settle(after: base, timeoutMs: wait) }
            if stopRequested { return }
            guard frames.hasChanged(since: base, near: nil, radius: 0) else {
                await record(.actionToSettle, from: last, to: clock.now(), turn: number)
                return
            }
        }
        // Changing: quiet for `settleQuietMs` after the last change (the time after the input
        // has passed already).
        let rest = msUntil(UInt64.max)
        if rest > 0 { _ = await settle(after: nil, timeoutMs: rest) }
        await record(.actionToSettle, from: last, to: clock.now(), turn: number)
    }

    /// Asks the watcher whether `done` is real, from a fresh frame.
    ///
    /// Without `verifyDone` (the default) nothing is asked: `done` is taken at once, also in a
    /// turn that ran keyboard input (one in the same reply as pointer input never gets here: it
    /// is held back, and the next turn looks first). With it, a blind `done` (input ran earlier
    /// in the same turn, so the actor wrote it before it could see the result) is not a result:
    /// it is always checked, whatever `verifyDoneOnlyWhenUnseen` says, and never accepted
    /// unchecked. When the watcher gives no verdict, the loop drops it instead and the next turn,
    /// with a fresh frame, may say `done` again. After the watcher said NO `maxDoneRejections`
    /// times, any `done` ends the run without another check: done, not confirmed (a wrong NO
    /// must not keep the actor redoing its work).
    private func verifyDone(summary: String, turn r: TurnResult) async -> (accepted: Bool, verified: Bool?, note: String) {
        guard settings.verifyDone else { return (true, nil, "") }
        // The watcher said NO `maxDoneRejections` times: no third check (it may not read the
        // screen); the run ends, done but not confirmed, and the person sees why.
        if doneRejections >= settings.maxDoneRejections, doneRejections > 0 { return (true, false, "") }
        let blind = r.inputExecuted > 0
        let unchecked: (accepted: Bool, verified: Bool?, note: String) = blind ? (false, nil, Self.blindDoneNote) : (true, nil, "")
        if blind {
            guard doneRejections < settings.maxDoneRejections else { return unchecked }
        } else {
            guard settings.verifyDone, doneRejections < settings.maxDoneRejections, !actorSawTheResult(r) else { return unchecked }
        }
        updateContinuation.yield(.activity(.checkingResult))
        let start = clock.now()
        defer {
            latency.record(LatencySample(stage: .doneCheck, from: start, to: clock.now()))
            updateContinuation.yield(.activity(nil))
        }
        guard let frame = await encodeLatest(for: caps(.watcher)) else { return unchecked }
        let q = earlierRequestPrefix + """
        Task: \(task)
        The assistant says the task is done: \(summary.isEmpty ? "(no summary)" : summary)
        Look at the screen. Is the task complete? Reply YES or NO on the first line, then one short reason.
        """
        guard let text = await callRole(.watcher, TurnInput(userText: q, frames: [frame.frame])),
              let v = RoleReply.parse(text, allowed: ["YES", "NO"]) else { return unchecked }
        updateContinuation.yield(.watcher("\(v.verdict): \(v.reason)"))
        if v.verdict == "YES" { return (true, true, "") }
        doneRejections += 1
        doneRejectedSinceInput = true
        let reason = v.reason.isEmpty ? "the screen does not show the result" : v.reason
        lastDoneRejection = reason
        return (false, false, CheckWording.notConfirmed(reason, last: doneRejections >= settings.maxDoneRejections))
    }

    /// Why a blind `done` was not taken.
    static let blindDoneNote = "Your done came in the same turn as input, before you could see what that input did, so it was not taken. Look at the new frame; if the task is finished, say done again."

    /// True when `verifyDoneOnlyWhenUnseen` lets the actor's own view stand: its turn ran
    /// no input, the screen is still the one it was shown, and the watcher has not said NO
    /// since the last input (a NO stands until something was done about it).
    private func actorSawTheResult(_ r: TurnResult) -> Bool {
        guard settings.verifyDoneOnlyWhenUnseen, !doneRejectedSinceInput, r.inputExecuted == 0, let start = r.startFrame else { return false }
        return !dependencies.frames.hasChanged(since: start, near: nil, radius: 0)
    }

    private func afterTurnChecks(_ r: TurnResult) async {
        // Progress: did the screen change at all during the turn?
        if let start = r.startFrame {
            stalledTurns = dependencies.frames.hasChanged(since: start, near: nil, radius: 0) ? 0 : stalledTurns + 1
        }
        if stalledTurns >= settings.stallTurns {
            stalledTurns = 0
            await classifyStall()
        }
        // Failed turns: input ran and none of it worked, or nothing usable at all.
        let failed = (r.inputExecuted > 0 && r.inputOK == 0) || (r.inputExecuted == 0 && pendingReceipts.contains { $0.outcome != .ok })
        failedTurns = failed ? failedTurns + 1 : 0
        if failedTurns >= settings.failedTurnsBeforePlanning, planningEnabled {
            failedTurns = 0
            await during(.recovering) { await timedPlan(reason: "The last \(settings.failedTurnsBeforePlanning) turns did not work.") }
        }
    }

    private func classifyStall() async {
        var reply: RoleReply?
        await during(.recovering) {
            guard let frame = await encodeLatest(for: caps(.watcher)) else { return }
            let q = earlierRequestPrefix + """
            Task: \(task)
            The screen has not changed for \(settings.stallTurns) turns. Recent receipts: \(pendingReceipts.map(\.description).joined(separator: ", "))
            Is the assistant making progress? Reply PROGRESSING, STUCK or BLOCKED on the first line, then one short reason.
            """
            reply = await callRole(.watcher, TurnInput(userText: q, frames: [frame.frame]))
                .flatMap { RoleReply.parse($0, allowed: ["PROGRESSING", "STUCK", "BLOCKED"]) }
        }
        guard let r = reply else { return }
        updateContinuation.yield(.watcher("\(r.verdict): \(r.reason)"))
        switch r.verdict {
        case "STUCK":
            stuckVerdicts += 1
            if stuckVerdicts >= max(1, settings.maxStuckVerdicts) {
                stuckFailure = CheckWording.noProgress(r.reason) // the run ends after this turn
                return
            }
            pendingNotes.append(.text("You seem stuck: \(r.reason). Try a different approach."))
            if planningEnabled { await during(.recovering) { await timedPlan(reason: "The assistant is stuck: \(r.reason)") } }
        case "BLOCKED":
            pendingNotes.append(.text("Something blocks the task: \(r.reason). If you need the user, use ask."))
        default:
            break
        }
    }

    /// A recovery plan, recorded as a `plan` stage.
    private func timedPlan(reason: String) async {
        let start = clock.now()
        await plan(reason: reason)
        await record(.plan, from: start, to: clock.now(), turn: nil)
    }

    private func plan(reason: String?) async {
        guard let frame = await encodeLatest(for: caps(.planner)) else { return }
        let q = Self.planQuestion(task: task, reason: reason, receipts: pendingReceipts, earlier: earlierRequestLines)
        guard let text = await callRole(.planner, TurnInput(userText: q, frames: [frame.frame])), !text.isEmpty else { return }
        usePlan(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The planner's question. A speculative plan asks exactly this for the draft. `earlier`:
    /// context lines for the requests this session finished before (`earlierRequestLines`).
    static func planQuestion(task: String, reason: String?, receipts: [Receipt], earlier: [String] = []) -> String {
        var q = earlier.map { "\($0)\n" }.joined() + "Task: \(task)"
        if let reason { q += "\n\(reason) Recent receipts: \(receipts.map(\.description).joined(separator: ", "))" }
        return q + "\nWrite the plan."
    }

    private func usePlan(_ plan: String) {
        updateContinuation.yield(.plan(plan))
        // Plans are notes, never parsed: a numbered step must not run as a command.
        pendingNotes.append(.text("Plan:\n\(plan)"))
    }

    /// One role call with a timeout. Nil on error, interruption or timeout. A stoppable
    /// call (the default) is left at once by a stop.
    private func callRole(_ role: ModelRole, _ input: TurnInput, stoppable: Bool = true) async -> String? {
        let session = dependencies.session(for: role)
        let channel = channel(for: session)
        let timeout = Task { [clock = dependencies.clock, ms = settings.roleTimeoutMs] in
            try? await clock.agentSleep(ms: ms)
            if !Task.isCancelled { await session.interrupt() }
        }
        let reply = stoppable ? await untilStopped { await channel.call(input) } : await channel.call(input)
        timeout.cancel()
        guard let result = reply else {
            // Stopped: do not wait for a reply nobody will use.
            Task { await session.interrupt() }
            return nil
        }
        if let e = result.error { updateContinuation.yield(.warning("\(role.rawValue) check failed: \(e.message)")) }
        else if result.stop == .interrupted { updateContinuation.yield(.warning("\(role.rawValue) check gave no answer in time")) }
        return result.ok ? result.text : nil
    }

    // MARK: - Interrupts and waits

    private func startInterruptMonitor() {
        guard interruptMonitor == nil else { return }
        let stream = dependencies.executor.userInterrupts
        interruptMonitor = Task { [weak self] in
            for await i in stream { await self?.userInterrupted(i) }
        }
    }

    /// Waits (bounded) for the interrupt event behind an `.interrupted` receipt. The
    /// monitor puts the right kind on the turn when it arrives.
    private func waitForInterruptEvent(after seen: Int) async {
        guard interruptCount == seen, !stopRequested else { return }
        let timer = Task { [weak self, clock = dependencies.clock, ms = settings.interruptEventGraceMs] in
            try? await clock.agentSleep(ms: ms)
            if !Task.isCancelled { await self?.wakeInterruptWaiters() }
        }
        await withCheckedContinuation { interruptWaiters.append($0) }
        timer.cancel()
    }

    private func wakeInterruptWaiters() {
        let waiters = interruptWaiters
        interruptWaiters = []
        for w in waiters { w.resume() }
    }

    private func userInterrupted(_ i: UserInterrupt) async {
        lastInterruptKind = i.kind
        interruptCount += 1
        defer { wakeInterruptWaiters() }
        if let t = turn, t.quiet, i.kind == .mouse || i.kind == .keyboard || i.kind == .doubleEscape {
            // An app being opened while the user speaks: their own input wins, as over any command.
            await abortTurn(.userInterrupt(i.kind))
        }
        if state == .waitingForUser(.nextRequest) {
            // The user's own mouse and keyboard do nothing to a session waiting for the next
            // request (it posts nothing); a double Escape ends it.
            if i.kind == .doubleEscape { endConversationNow() }
            return
        }
        if i.kind == .mouse || i.kind == .keyboard, state.isActive, let judged = judgedUntil, i.at <= judged,
           let latch = dependencies.latch, await !latch.isLatched() {
            // Hands' arbiter judged that input when the answer came (or a re-plan opened its
            // window): it excused it or counted it then. Only a latch now means a takeover.
            return
        }
        if i.kind == .mouse || i.kind == .keyboard, state.isActive, let latch = dependencies.latch, await latch.windowActed() == true {
            // Hands reports this in the pre-command window only when the person acted: not a
            // takeover; nothing planned before may run.
            await replan(lastAnswerAt.map { i.at <= $0 } == true ? .duringPrompt : .afterAnswer)
            return
        }
        switch state {
        case .waitingForUser:
            if i.kind == .doubleEscape {
                requestStop()
            } else {
                ignoredInterrupt = i.kind
            }
        case .paused:
            if i.kind == .doubleEscape { // a stop also ends a paused run
                requestStop()
                handle(.stop)
            }
        case .thinking, .acting:
            if i.kind == .doubleEscape { // a stop: also ends a check or a timed wait
                requestStop()
                if turn == nil { await releaseEverything(reason: "user input") }
            }
            if turn != nil { await abortTurn(.userInterrupt(i.kind)) } else if unhandledInterrupt != .doubleEscape { unhandledInterrupt = i.kind }
        default:
            break
        }
    }

    /// Stops the current turn: drops queued commands, releases input, interrupts the model.
    private func abortTurn(_ reason: TurnState.Abort) async {
        guard let t = turn else { return }
        if let existing = t.abort {
            // A user interrupt or stop outranks a softer reason; a double Escape or stop is final.
            if existing == .stopped || (existing == .userInterrupt(.doubleEscape) && reason != .stopped) { return }
            guard existing != reason, reason == .stopped || { if case .userInterrupt = reason { true } else { false } }() else { return }
        }
        t.abort = reason
        if reason == .stopped || reason == .userInterrupt(.doubleEscape) || reason == .stalled {
            // The turn ends after the grace even if the model never ends it.
            Task { [clock = dependencies.clock, ms = settings.stopGraceMs, items = t.items] in
                try? await clock.agentSleep(ms: ms)
                items.finish()
            }
        }
        switch reason {
        case .userInterrupt, .stopped:
            await releaseEverything(reason: reason == .stopped ? "stopped" : "user input")
        case .replan:
            await releaseEverything(reason: "re-plan")
        case .cannotProceed:
            await releaseEverything(reason: "target changed")
        default:
            break
        }
        if !t.modelFinished.value { await dependencies.model.interrupt() }
    }

    /// What the person did around a prompt, decided when the answer arrived.
    private enum AnswerOutcome {
        case clean
        /// Answered in the app, but they also used the Mac while the prompt was open.
        case acted
        /// Answered by voice or code after real input during the wait.
        case takeover(UserInterrupt.Kind)
        /// Refused: given in the app with a press right after the previous answer.
        case tooSoon
    }

    /// Input stamped at or before this was judged by Hands' arbiter already: at the last
    /// answer it judged, or when the last re-plan opened its window.
    private var judgedUntil: MonotonicInstant? {
        let answer = handsJudgedTheAnswer ? lastAnswerAt : nil
        switch (answer, windowOpenedAt) {
        case let (a?, w?): return max(a, w)
        case let (a, w): return a ?? w
        }
    }

    /// Waits for the user's answer (`accept` judges it first). Hands watches from the
    /// moment the prompt is shown.
    private func waitForUser() async -> (UserReply, AnswerOutcome) {
        if stopRequested || Task.isCancelled || unhandledInterrupt == .doubleEscape {
            pendingPromptID = nil
            return (.stop, .clean)
        }
        unhandledInterrupt = nil // the loop is already waiting for the user
        ignoredInterrupt = nil
        // A cancelled run (the caller went away) stops instead of waiting forever.
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { userWait = $0 }
        } onCancel: {
            Task { await self.resolveWait(.stop) }
        }
        pendingPromptID = nil // answered or stopped: no id answers anything now
        return result
    }

    /// The answer arrived at `at` (T). Hands' arbiter decides what the person's input
    /// around it means (docs/agent-loop.md, "Answers and the user's input").
    private func judgeAnswer(_ source: AnswerSource, at: MonotonicInstant, question: Bool) async -> AnswerOutcome {
        let latch = dependencies.latch
        if source == .userInterface || source == .terminal, let shown = promptShownAt,
           at.nanoseconds < shown.nanoseconds &+ UInt64(max(0, settings.promptMinVisibleMs)) * 1_000_000 {
            // Nobody reads a prompt that fast: a press meant for something else, or typed ahead.
            if source == .userInterface { await latch?.refuseAnswer(at: at) }
            return .tooSoon
        }
        let outcome: AnswerOutcome
        switch (source, question) {
        case (.userInterface, _):
            // Hands syncs with the tap, then excuses the answering gesture. For a confirmation
            // any other action during the prompt means the person used the Mac; for a question
            // the next turn is planned from a fresh frame anyway.
            switch await latch?.answered(at: at, inApp: true, countsBefore: !question) ?? .clean {
            case .tooSoon: return .tooSoon
            case .acted: outcome = .acted
            case .clean: outcome = .clean
            }
            if latch != nil { answerHoldUntil = MonotonicInstant(nanoseconds: at.nanoseconds &+ UInt64(max(0, settings.answerHoldMs)) * 1_000_000) }
        case (.terminal, _), (_, true):
            // Up to T is the answering act (or, for a question, irrelevant); after T is a takeover.
            _ = await latch?.answered(at: at, inApp: false, countsBefore: false)
            outcome = .clean
        case (.voice, false), (.programmatic, false):
            // No input gave this answer: input during the wait is a takeover (the latch stays).
            outcome = ignoredInterrupt.map { .takeover($0) } ?? .clean
        }
        ignoredInterrupt = nil
        lastAnswerAt = at
        handsJudgedTheAnswer = latch != nil && (source == .userInterface || source == .terminal || question)
        return outcome
    }

    /// What `waitOutWindow` found.
    private enum WindowWait {
        /// No window is open.
        case none
        /// The hold and the quiet periods passed; nothing counted.
        case clear
        /// The person acted in the window: re-plan.
        case acted
        /// The person never went quiet (`InputExecutor.Configuration.maxQuietWait`).
        case neverQuiet
        /// Stopped, or the turn was dropped meanwhile.
        case stopped
    }

    /// The pre-command window after an answer (or a re-plan): nothing new (a command, a
    /// prompt, a re-pressed key) begins until `answerHoldMs` after an answer given in the
    /// app, and until the person's quiet periods have passed. Pointer movement only delays.
    private func waitOutWindow() async -> WindowWait {
        guard let latch = dependencies.latch, await latch.windowActed() != nil else { return .none }
        if let until = answerHoldUntil {
            let now = clock.now()
            if until > now {
                let ns = until.nanoseconds - now.nanoseconds
                _ = await untilStopped(cancel: true) { [clock = dependencies.clock] in try? await clock.agentSleep(nanoseconds: ns) }
            }
        }
        if stopRequested || turn?.abort != nil { return .stopped }
        let quiet = await untilStopped(cancel: true) { await latch.waitForQuiet() } ?? false
        if stopRequested || turn?.abort != nil { return .stopped }
        if await latch.windowActed() == true { return .acted }
        return quiet ? .clear : .neverQuiet
    }

    /// Why the loop drops what it planned and starts again from a fresh frame.
    enum Replan {
        case duringPrompt, afterAnswer, changed

        var receipt: ReceiptOutcome {
            self == .changed ? .failed(reason: "not run: the screen or focus changed after it was approved") : AgentLoop.usedTheMac
        }

        var note: String {
            switch self {
            case .duringPrompt: "The user clicked, typed or scrolled while the prompt was open, so the approved action did not run and nothing more from your last plan ran."
            case .afterAnswer: "The user clicked, typed or scrolled after answering, so nothing more from your last plan ran."
            case .changed: "The screen or focus changed after the user approved, so the approved action did not run and nothing more from your last plan ran."
            }
        }
    }

    /// Drops the pending command and the turn in flight (with receipts), releases held
    /// input, and makes the next turn start from a fresh frame (`restartAfterReplan`). Not a
    /// pause. An approval is not carried over.
    private func replan(_ reason: Replan) async {
        guard replanPending == nil else { return }
        replanPending = reason
        // Before anything is let go: what is held now, and what was let go for the wait.
        var names: [String] = []
        for h in heldInput + releasedForWait where !names.contains(h.name) { names.append(h.name) }
        heldWhenReplanned = names
        releasedForWait = []
        if turn != nil { await abortTurn(.replan) } else { await releaseEverything(reason: "re-plan") }
    }

    /// After `replan`: waits until the person is quiet (a stop ends the wait at once) and
    /// the screen settles; the next turn has a note and a new pre-command window. Nil to go
    /// on; a pause if the person never went quiet.
    private func restartAfterReplan() async -> RunOutcome? {
        guard let reason = replanPending else { return nil }
        replanPending = nil
        answerHoldUntil = nil
        if stopRequested { return finishStopped() }
        let quiet: Bool
        if let latch = dependencies.latch {
            quiet = await untilStopped(cancel: true) { await latch.waitForQuiet() } ?? false
        } else {
            quiet = true
        }
        if stopRequested { return finishStopped() }
        guard quiet else { return pauseForInput() }
        let settleStart = clock.now()
        _ = await settle(after: nil, timeoutMs: settings.turnSettleTimeoutMs)
        noteSettle(from: settleStart)
        if stopRequested { return finishStopped() }
        var note = reason.note
        if !heldWhenReplanned.isEmpty { note += " What you held (\(heldWhenReplanned.joined(separator: ", "))) was let go." }
        pendingNotes.append(.text(note + " Look at the screen again before you continue. If the action is still needed, ask for it again."))
        heldWhenReplanned = []
        // The next plan comes from the fresh frame: any action after it counts again.
        let now = clock.now()
        windowOpenedAt = now
        await dependencies.latch?.openWindow(at: now)
        return nil
    }

    /// Ends the wait for the user without an answer (a stop).
    private func resolveWait(_ reply: UserReply) {
        userWait?.resume(returning: (reply, .clean))
        userWait = nil
    }

    // MARK: - Helpers

    private var clock: any TimeSource { dependencies.clock }
    private var actorCaps: ProviderCapabilities { dependencies.model.capabilities }
    private func caps(_ role: ModelRole) -> ProviderCapabilities { dependencies.session(for: role).capabilities }

    private func channel(for session: any ModelSession) -> SessionChannel {
        let id = ObjectIdentifier(session)
        if let c = channels[id] { return c }
        let c = SessionChannel(session)
        channels[id] = c
        return c
    }

    /// The newest frame, encoded for a role: its `maxImageLongSide`, within its
    /// `maxImagePixels` for this picture's shape.
    private func encodeLatest(for caps: ProviderCapabilities) async -> (frame: SentFrame, info: FrameInfo)? {
        guard let info = dependencies.frames.latest() else { return nil }
        let p = info.pictureSize
        let maxLongSide = caps.pictureLongSide(aspect: max(p.width, p.height) / max(1, min(p.width, p.height)))
        do {
            let enc = try await dependencies.frames.encode(info.id, as: settings.encoding, maxLongSide: maxLongSide)
            await record(.captureToEncoded, from: info.capturedAt, to: enc.encodedAt, turn: turnNumber)
            let sent = SentFrame(encoded: enc, info: info)
            sentFrames[info.id] = sent
            if sentFrames.count > 64, let oldest = sentFrames.keys.min() { sentFrames[oldest] = nil }
            return (sent, info)
        } catch {
            return nil
        }
    }

    private func mapper(for id: FrameID) -> CoordinateMapper? {
        guard let sent = sentFrames[id] else { return nil }
        return mapper(for: sent)
    }

    private func mapper(for sent: SentFrame) -> CoordinateMapper {
        CoordinateMapper(geometry: sent.info.geometry, pictureSize: actorCaps.modelPictureSize(for: sent.encoded.pixelSize),
                         space: actorCaps.preferredCoordinates)
    }

    /// Keeps one receipt per command; fragments of one `type` line share a seq, and a
    /// failure in any fragment wins over later `ok`s.
    private func addReceipt(_ r: Receipt, _ t: TurnState) {
        if let i = t.receipts.firstIndex(where: { $0.seq == r.seq }) {
            guard t.receipts[i].outcome == .ok else { return } // the first problem stays, and is reported once
            t.receipts[i] = r
        } else {
            t.receipts.append(r)
        }
        if !t.quiet { updateContinuation.yield(.receipt(r)) }
    }

    private func record(_ stage: LatencyStage, from: MonotonicInstant, to: MonotonicInstant, seq: Int? = nil, turn: Int?,
                        requestsSent: Int? = nil) async {
        latency.record(LatencySample(stage: stage, from: from, to: to, seq: seq, turn: turn, requestsSent: requestsSent))
    }

    private func audit(_ c: ParsedCommand, verdict: SafetyVerdict?, context: ActionContext?, receipt: Receipt?) async {
        guard let sink = dependencies.audit else { return }
        await sink.record(AuditRecord(session: settings.sessionID, command: c, verdict: verdict, context: context, receipt: receipt))
    }
}

// MARK: - Internal types

/// A `hold` the agent has in effect.
struct HeldInput: Sendable {
    var target: HoldTarget
    var command: ParsedCommand
    var mapper: CoordinateMapper

    var isMouse: Bool { if case .mouse = target { true } else { false } }
    var name: String {
        switch target {
        case .mouse(let b): "mouse \(b.rawValue)"
        case .key(.named(let n)): n.rawValue
        case .key(.character(let c)): String(c)
        }
    }
}

/// How a wait for the user's approval ended.
private enum ConfirmAnswer: Equatable {
    case approved, declined
    /// The safety model approved before the user answered (`safetyModelMayAutoApprove`).
    case allowedByReview
    /// The safety model blocked before the user answered, for this reason.
    case blocked(String)
    /// Stopped, taken over, or the held input could not be restored: the turn has ended.
    case ended

    func receiptOutcome(turn t: TurnState, replan: AgentLoop.Replan?) -> ReceiptOutcome {
        switch self {
        case .approved, .allowedByReview: .ok
        case .declined: .blocked(reason: "declined by the user")
        case .blocked(let reason): .blocked(reason: reason)
        case .ended where t.abort == .holdReleased:
            .failed(reason: "not run: what you held was released while waiting for the user")
        case .ended where t.abort == .replan:
            (replan ?? .afterAnswer).receipt
        case .ended: .interrupted
        }
    }
}

private enum UserReply: Sendable {
    /// The answer, how it was given, and when it was received (T).
    case answer(String, AnswerSource, MonotonicInstant)
    case confirmed(Bool, AnswerSource, MonotonicInstant)
    /// The safety model's BLOCK or ALLOW closed the prompt before the user answered it.
    case reviewed(SafetyVerdict)
    case stop

    /// How and when an answer was given (nil for a stop or a verdict).
    var given: (AnswerSource, MonotonicInstant)? {
        switch self {
        case .answer(_, let s, let at), .confirmed(_, let s, let at): (s, at)
        case .reviewed, .stop: nil
        }
    }
}

private enum TurnItem: Sendable {
    case firstToken(MonotonicInstant)
    case thought(String)
    case command(ParsedCommand, MonotonicInstant)
    /// A line that did not parse (`ParseIssue.Kind.dropsALine`), in stream order.
    case issue(ParseIssue)
    case error(ModelError)
    case finished(TokenUsage, StopReason, [ParseIssue])

    /// What the parser gives: held back to the end of the turn in classic mode.
    var isParsed: Bool {
        switch self {
        case .command, .issue: true
        default: false
        }
    }
}

/// Mutable state of the turn in flight. Only touched on the loop's actor.
private final class TurnState {
    enum Abort: Hashable {
        case userInterrupt(UserInterrupt.Kind)
        case stale, blocked, declined, question, stopped
        /// The actor's stream went quiet (`firstByteTimeoutMs`, `streamIdleTimeoutMs`).
        case stalled
        /// What the agent held was let go while it waited for the user; the model re-plans.
        case holdReleased
        /// The person used the Mac around a prompt, or the target changed after approval.
        case replan
        /// Check A refused the same command twice in a row: the run pauses (`targetPause`).
        case cannotProceed
        /// Keys or typing would go somewhere the model has not seen (another app or window, or
        /// after Return), or a command was written for a frame it was never sent: the rest of
        /// the turn is held back and the next one looks first.
        case unseen(HeldBack)
        /// A click by id did not find its element (`missedSeq`): like `stale`, the rest of the
        /// turn is held back and the next turn has a new picture and list.
        case missed

        var isUnseen: Bool { if case .unseen = self { true } else { false } }
        var isUserInterrupt: Bool { if case .userInterrupt = self { true } else { false } }
    }

    let number: Int
    let sentFrame: SentFrame
    /// Finishing it ends the turn even if the model never does.
    let items: AsyncStream<TurnItem>.Continuation
    var receipts: [Receipt] = []
    var abort: Abort?
    var question: String?
    var doneSummary: String?
    var declined = false
    var approvedConfirmations = 0
    var approvedSeqs: Set<Int> = []
    var typedSoFar: [Int: String] = [:]
    var error: ModelError?
    var stopReason: StopReason?
    var inputExecuted = 0
    var inputOK = 0
    /// `open-app` commands of this turn whose app the loop saw in front (an ok receipt). When
    /// they are all of its input, a `done` after them is taken at once (`doneWaits`).
    var appsInFront = 0
    /// What each of those `open-app` commands did, by seq: "Opened X." or "X was already in
    /// front." (a quick request's summary).
    var openAppWords: [Int: String] = [:]
    /// A quick request's `open-app` commands, by seq: the apps its check found, used instead of
    /// a second lookup (`AppLauncher.reuse`).
    var lookedUp: [Int: [LaunchableApp]] = [:]
    /// Pointer input went to Hands in this turn (a click, drag, scroll, move or held button):
    /// with `doneUnseen` a `done` in the same reply waits for the next picture, unless all of
    /// it was clicks on listed elements that found their element and ran
    /// (`onlyElementClicksRan`). `onlyClicksRan`: all of it was clicks (for the receipt's words).
    var pointerInputRan = false
    var onlyClicksRan = true
    var onlyElementClicksRan = true
    /// Clicks that ran with an ok receipt: on listed elements (of them, those picked by their
    /// label), and by coordinates or where the pointer is.
    var elementClicks = 0
    var labelClicks = 0
    var pointClicks = 0
    /// The line of the reply that did not parse and stopped the turn (`stopAfterBadLine`).
    var badLine: Int?
    /// The click by id that did not find its element (the rest of the turn is held back).
    var missedSeq: Int?
    var lastInputFinishedAt: MonotonicInstant?
    var frameBeforeLastInput: FrameID?
    /// The newest frame just before this turn's first input ran (bounds the stale check).
    var frameBeforeFirstInput: FrameID?
    var settledAfterLastInput = true
    /// Check A's reference once a prompt was raised in this turn (or a question's, carried over).
    var promptRecord: PromptRecord?
    /// Where this turn's keys and typing may go: one expected focus ("see before you type").
    var expectedFocus = ExpectedFocus.unchecked
    /// A quick request's step: typed text goes only where the focus is read to take it.
    var typingNeedsTextFocus = false
    /// The app in front that keys and typing may go to (rule 4): the one in front in the turn's
    /// frame, then the one a click put the focus in or `open-app` brought to the front.
    var workingApp: Int32?
    /// The stream watchdog cut a request that got nothing back at all (no provider error).
    var stalledWithoutReply = false
    /// What set the expected focus to `.none` (open-app, Return, ...); nil: nothing usable
    /// had focus when the turn began.
    var keyboardEndedBy: HeldBack?
    /// The command the stale check dropped (the rest of the turn is held back after it).
    var staleSeq: Int?
    /// Set by the reader once the model's `turnFinished` arrived (no interrupt needed then).
    let modelFinished: Flag
    /// A step run while the user is still speaking (`runEarlyOpen`): its receipts are not shown,
    /// it never asks the user anything, and it leaves no note for the model.
    var quiet = false

    init(number: Int, sentFrame: SentFrame, items: AsyncStream<TurnItem>.Continuation, modelFinished: Flag = Flag()) {
        self.number = number
        self.items = items
        self.sentFrame = sentFrame
        self.modelFinished = modelFinished
    }
}

/// An actor turn sent whose reply has not been taken yet (`AgentLoop.sendTurn`): the reply is
/// read into `items` from the moment it went out, and waits there. Only touched on the loop's actor.
private final class SentTurn {
    /// Before its picture was encoded.
    let turnStart: MonotonicInstant
    let sent: (frame: SentFrame, info: FrameInfo)
    var marks: TurnMarks
    let input: TurnInput
    let expected: ExpectedFocus
    let working: Int32?
    /// The keyboard focus read at its picture (nil: none, or no element identities).
    let focus: TargetIdentity?
    let items: AsyncStream<TurnItem>
    let itemSink: AsyncStream<TurnItem>.Continuation
    let finished: Flag
    let pulse: StreamPulse
    let hadText: Flag
    let reader: Task<Void, Never>
    let sendAt: MonotonicInstant

    init(turnStart: MonotonicInstant, sent: (frame: SentFrame, info: FrameInfo), marks: TurnMarks, input: TurnInput, expected: ExpectedFocus,
         working: Int32?, focus: TargetIdentity?, items: AsyncStream<TurnItem>,
         itemSink: AsyncStream<TurnItem>.Continuation, finished: Flag, pulse: StreamPulse, hadText: Flag, reader: Task<Void, Never>,
         sendAt: MonotonicInstant) {
        self.turnStart = turnStart
        self.sent = sent
        self.marks = marks
        self.input = input
        self.expected = expected
        self.working = working
        self.focus = focus
        self.items = items
        self.itemSink = itemSink
        self.finished = finished
        self.pulse = pulse
        self.hadText = hadText
        self.reader = reader
        self.sendAt = sendAt
    }
}

/// An app opened while the user was still speaking (`AgentLoop.hearDraft`).
private struct EarlyOpen {
    /// The names the clause gave (`EarlyStart.openClause`): the request must begin with them.
    let names: [String]
    /// The app's display name, as its `open-app` carried it.
    let app: String
    /// The app the step opened, to check it is still in front (nil: not known).
    let launchable: LaunchableApp?
    /// What the step did: "Opened Slack." or "Slack was already in front."
    let words: String
    /// Where the next key's focus is read (rule 3), as after an `open-app` in the same chain.
    let focusAfter: ExpectedFocus?
}

/// A model call started on a stable draft (`AgentLoop.hearDraft`). Only touched on the loop's actor.
private final class EarlyCall {
    let id: Int
    /// The draft, as `EarlyStart.normalized` gives it, and as said.
    let key: String
    let text: String
    /// For the next request of a session that stays open (else the first request).
    let nextRequest: Bool
    /// `AgentLoop.earlyGeneration` when it started.
    let generation: Int
    /// Prepares and sends it.
    var task: Task<Void, Never>?
    /// Once sent.
    var turn: SentTurn?
    /// Not used: taken back (`settled`) once its send is over.
    var dropped = false
    /// Counts for the next request's timing line.
    var counts = false
    var settled: Task<Void, Never>?

    init(id: Int, key: String, text: String, nextRequest: Bool, generation: Int) {
        self.id = id
        self.key = key
        self.text = text
        self.nextRequest = nextRequest
        self.generation = generation
    }
}

/// When the actor's stream last sent anything (nil: nothing yet), and the provider's last
/// backoff before a resend. Written by the reader, read by the stream watchdog.
private final class StreamPulse: Sendable {
    private struct State {
        var last: MonotonicInstant?
        var resentAt: MonotonicInstant?
        var retryError: ModelError?
    }
    private let state = Mutex(State())
    var last: MonotonicInstant? { state.withLock { $0.last } }
    /// When the request goes out again after the newest backoff.
    var resentAt: MonotonicInstant? { state.withLock { $0.resentAt } }
    /// Why the provider backed off last.
    var lastRetryError: ModelError? { state.withLock { $0.retryError } }
    func beat(_ at: MonotonicInstant) { state.withLock { $0.last = at } }
    func backoff(until: MonotonicInstant, error: ModelError) {
        state.withLock { $0.resentAt = until; $0.retryError = error }
    }
}

/// A thread-safe one-way flag.
private final class Flag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// One result, whoever gives it first. Nil means the other side gave up.
private final class Race<T: Sendable>: Sendable {
    private enum State {
        case open(CheckedContinuation<T?, Never>?)
        case done(T?)
    }
    private let state = Mutex<State>(.open(nil))

    /// False if there was a result already.
    @discardableResult
    func finish(_ result: T?) -> Bool {
        let (first, waiter): (Bool, CheckedContinuation<T?, Never>?) = state.withLock { s in
            guard case .open(let c) = s else { return (false, nil) }
            s = .done(result)
            return (true, c)
        }
        waiter?.resume(returning: result)
        return first
    }

    func value() async -> T? {
        await withCheckedContinuation { c in
            let ready: T?? = state.withLock { s in
                if case .done(let r) = s { return .some(r) }
                s = .open(c)
                return .none
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}

private struct TurnResult {
    enum End {
        case `continue`
        case done(String)
        case question(String)
        case interrupted(UserInterrupt.Kind)
        case failed(String)
        /// The person used the Mac around a prompt, or the target changed after approval:
        /// start again from a fresh frame.
        case replan
    }

    enum Reply { case commands, empty, noCommand }

    var end: End
    var error: ModelError?
    var inputExecuted = 0
    var inputOK = 0
    var startFrame: FrameID?
    /// Why the turn's commands stopped running, if they did (the timing log's word).
    var abort: TurnState.Abort?
    /// The request got nothing back at all: its first resend goes out at once.
    var noReply = false
    /// When the turn's parts happened, for the timing log.
    var marks = TurnMarks()
    /// Whether the reply had a command (`commands` also for a turn that ended otherwise).
    var reply = Reply.commands
}

/// When one turn's parts happened, for its line in the timing log.
private struct TurnMarks {
    var sentAt: MonotonicInstant?
    var firstTokenAt: MonotonicInstant?
    var firstCommandAt: MonotonicInstant?
    /// The waits for the screen to settle since the request before this one.
    var settleNanoseconds: UInt64?
    /// From the last input of the turn before to the capture of this turn's picture.
    var lastInputToFrameMs: Double?
    /// Commands in the reply (the pieces of a streamed `type` count once; `frame` not at all).
    var commands = 0
    var pictureLongSide: Int?
    /// Copies of the request sent (`TokenUsage.requestsSent`), once the model's turn ended.
    var requestsSent: Int?
    /// The element list: its read, what was sent, whether it was cut short (`TurnElementNumbers`).
    var elementsMs: Double?
    var elementsCount: Int?
    var elementsTruncated: Bool?
    var elementsSeen: Int?
    var elementsDropped: Int?
    /// Clicks that ran: on listed elements (of them, by label), and by coordinates.
    var elementClicks = 0
    var labelClicks = 0
    var pointClicks = 0

    var elementNumbers: TurnElementNumbers {
        TurnElementNumbers(elementsMs: elementsMs, elementsCount: elementsCount, elementsTruncated: elementsTruncated,
                           elementClicks: elementClicks, labelClicks: labelClicks, pointClicks: pointClicks, elementsSeen: elementsSeen,
                           elementsDropped: elementsDropped)
    }
}
