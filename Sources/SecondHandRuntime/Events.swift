import SecondHandAgent
import SecondHandCore
import SecondHandProtocol

/// What the session is waiting on the user for.
public enum SessionPrompt: Hashable, Sendable {
    /// A safety confirmation or a `confirm` command: Allow / Deny.
    case confirm(String)
    /// An `ask` command: the user types an answer.
    case question(String)

    /// The reason or the question.
    public var text: String {
        switch self {
        case .confirm(let t), .question(let t): t
        }
    }
}

/// A prompt and the id that answers it: `Session.confirm(id:approved:)` for `.confirm`,
/// `Session.answer(id:text:)` for `.question`. An answer with any other id is ignored.
public struct PromptRequest: Hashable, Sendable {
    public var id: PromptID
    public var prompt: SessionPrompt

    public init(id: PromptID, prompt: SessionPrompt) {
        self.id = id
        self.prompt = prompt
    }
}

/// Why a session paused.
public enum PauseInfo: Hashable, Sendable {
    /// Real user input took over (mouse or keyboard).
    case userTookOver(UserInterrupt.Kind)
    /// `Session.pause()` was called (for example the HUD's pause button).
    case requested
    /// The loop paused on an error (provider failure, turn limit).
    case error(String)
    /// What the agent was about to act on is no longer there (another app in front, the
    /// field lost focus): the words say what to do, then Resume. Not an error.
    case targetChanged(String)
}

/// How a session ended. Maps one to one onto the CLI's exit codes.
public enum SessionOutcome: Hashable, Sendable {
    /// `done` ran. `verified` is the watcher's verdict when one was given.
    case done(summary: String, verified: Bool?)
    /// Setup, permission, provider or loop error.
    case failed(String)
    /// The run took longer than its timeout and was stopped.
    case timedOut
    /// Stopped by the user: Stop button, double Escape, or taking over with no one to resume.
    case stopped
    /// Grade F setup without "Run anyway".
    case blockedByReadiness(String)

    /// Process exit code for the CLI: 0 done, 1 failed, 2 timeout, 3 stopped by user, 4 setup grade F.
    public var exitCode: Int32 {
        switch self {
        case .done: 0
        case .failed: 1
        case .timedOut: 2
        case .stopped: 3
        case .blockedByReadiness: 4
        }
    }

    /// One line for logs and the HUD.
    public var summary: String {
        switch self {
        case .done(let s, let v):
            let text = s.isEmpty ? "Done" : "Done: \(s)"
            return v == true ? text : "\(text) (not verified)"
        case .failed(let m): return "Failed: \(m)"
        case .timedOut: return "Timed out"
        case .stopped: return "Stopped"
        case .blockedByReadiness(let r): return "Blocked: \(r)"
        }
    }
}

/// A wait the session is in, so the UI can say what it is for (shown with `.activity`).
public enum SessionActivity: String, Hashable, Sendable {
    /// The planner writes the plan before the first turn (`AgentSettings.planFirst`).
    case planning
    /// The watcher checks a `done` against the screen.
    case checkingResult
    /// The watcher classifies a stall, or the planner writes a new plan after failed turns.
    case recovering
}

/// Everything a UI (or the CLI) needs to follow a session. Delivered in order on
/// `Session.events`; `.finished` is always the last event.
public enum SessionEvent: Hashable, Sendable {
    /// The setup's grade and whether the task may start. First event of every run.
    case readiness(SetupReadiness, StartDecision)
    /// Building capture, input and model sessions.
    case preparing
    /// Components are up and the task was handed to the agent loop.
    case started(task: String)
    /// Agent loop state change.
    case state(AgentState)
    case turnStarted(Int)
    case thought(String)
    case say(String)
    /// An input or overlay command is about to run.
    case command(ParsedCommand)
    case receipt(Receipt)
    /// A step finished and says so in a normal line, such as `open-app`'s "Opened X."
    case stepDone(String)
    /// The agent waits for the user (confirmation or question). Comes right after the
    /// matching `.promptRequest`, which carries the id to answer with.
    case prompt(SessionPrompt)
    /// The prompt with its id. Answer with the id, so an answer meant for this prompt
    /// can never approve one that replaced it.
    case promptRequest(PromptRequest)
    case paused(PauseInfo)
    case resumed
    case warning(String)
    /// The model's reply had no command: empty (and maybe sent again) or prose only.
    case noCommand(NoCommandReply)
    /// A line of the reply that would have been a command did not parse, so nothing after
    /// it in the turn ran (`AgentUpdate.parseIssue`).
    case parseIssue(ParseIssue)
    case plan(String)
    case watcher(String)
    /// A wait started (non-nil) or ended (nil): planning, checking the result, recovering.
    case activity(SessionActivity?)
    /// Microphone and speech state while voice is on (no audio, ever).
    case voice(VoiceEvent)
    /// Latency summaries after each turn (and once more at the end).
    case latency([StageSummary])
    /// Teardown finished. `issues` lists components that threw while shutting down.
    case teardown(issues: [String])
    /// In a session that stays open after `done` (`AgentSettings.staysOpenAfterDone`): a
    /// request ended in `done` (the payload of `SessionOutcome.done`). The session goes on.
    case requestFinished(summary: String, verified: Bool?)
    /// The session waits for the user's next request (`UserWait.nextRequest`): `submitRequest`,
    /// speech, `endConversation`, or the idle limit ends the wait.
    case waitingForNextRequest
    /// The next request started: its number in the session (2, 3, ...), its text (as
    /// `.started(task:)` carries the first) and how it was given.
    case requestStarted(number: Int, text: String, source: AnswerSource)
    /// The loop runs the request itself, with no model call (a quick request,
    /// `AgentSettings.quickRequests`): its local step `turn` started, in place of `.turnStarted`.
    case quickRequest(turn: Int)
    /// A command the safety rules would have asked about ran without a prompt, because the
    /// request asked for it in plain words (`AgentUpdate.approvedByRequest`): its seq, no text.
    case approvedByRequest(seq: Int)
    case finished(SessionOutcome)
}

extension SessionEvent {
    /// Short tag, for tests and logs.
    public var tag: String {
        switch self {
        case .readiness: "readiness"
        case .preparing: "preparing"
        case .started: "started"
        case .state: "state"
        case .turnStarted: "turnStarted"
        case .thought: "thought"
        case .say: "say"
        case .command: "command"
        case .receipt: "receipt"
        case .stepDone: "stepDone"
        case .prompt: "prompt"
        case .promptRequest: "promptRequest"
        case .paused: "paused"
        case .resumed: "resumed"
        case .warning: "warning"
        case .noCommand: "noCommand"
        case .parseIssue: "parseIssue"
        case .plan: "plan"
        case .watcher: "watcher"
        case .activity: "activity"
        case .voice: "voice"
        case .latency: "latency"
        case .teardown: "teardown"
        case .requestFinished: "requestFinished"
        case .waitingForNextRequest: "waitingForNextRequest"
        case .requestStarted: "requestStarted"
        case .quickRequest: "quickRequest"
        case .approvedByRequest: "approvedByRequest"
        case .finished: "finished"
        }
    }
}
