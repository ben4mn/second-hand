import ApplicationServices
import CoreGraphics
import Foundation
import SecondHandCore

/// Parsed `secondhand` command line.
public enum CLICommand: Hashable, Sendable {
    case run(RunArguments)
    case checkSetup(CheckArguments)
    case transcribe(TranscribeArguments)
    case elements(ElementsArguments)
    case permissions
    case help
}

/// `secondhand elements`: one element-list snapshot of the front window, read only.
public struct ElementsArguments: Hashable, Sendable {
    public var budgetMs = ElementSnapshotDefaults.budgetMs
    public var maxElements = ElementSnapshotDefaults.maxElements
    /// Also print the list as the model would read it (centers in screen points).
    public var list = false

    public init(budgetMs: Int = ElementSnapshotDefaults.budgetMs, maxElements: Int = ElementSnapshotDefaults.maxElements, list: Bool = false) {
        self.budgetMs = budgetMs
        self.maxElements = maxElements
        self.list = list
    }
}

/// When the watcher checks a `done` against the screen (`--verify-done`).
public enum VerifyDone: String, Hashable, Sendable {
    /// Every `done`.
    case always
    /// Only after a turn that ran input or saw the screen change (`verifyDoneOnlyWhenUnseen`).
    case unseen
    /// Never: `done` is taken as given (the default, `AgentSettings.verifyDone` off).
    case never
}

/// What to do when the agent asks for a confirmation.
public enum ConfirmAnswer: String, Hashable, Sendable {
    /// Decline every confirmation (the default when nobody is at a terminal).
    case deny
    /// Approve every confirmation.
    case approve
    /// Ask on the terminal, y/N (the default when stdin and stderr are a terminal).
    case ask
}

public struct RunArguments: Hashable, Sendable {
    public var task: String
    public var setup: String
    public var maxTurns: Int?
    public var timeoutSeconds: Double?
    public var classic = false
    /// Ask the planner before the first turn and wait for its plan (`AgentSettings.planFirst`).
    public var planFirst = false
    /// Nil: the loop's default (`always`).
    public var verifyDone: VerifyDone?
    public var latencyJSON: String?
    public var audit: String?
    public var baseURL: String?
    public var runAnyway = false
    public var showOverlay = true
    /// Nil: `ask` at a terminal, else `deny` (see `confirmAnswer(interactive:)`).
    public var onConfirm: ConfirmAnswer?
    public var quiet = false
    /// `--no-elements` turns it off: no element list in the actor's turns
    /// (`AgentSettings.elementList`).
    public var elementList = true
    /// `--done-unseen`: `done` is taken at once after keys and clicks on listed elements
    /// (`AgentSettings.doneUnseen`, `LiveConfiguration.doneUnseen`).
    public var doneUnseen = false
    /// `--then "<next request>"`, in order: the session stays open after `done`
    /// (`AgentSettings.staysOpenAfterDone`) and runs each after the `done` before it, then
    /// ends after the last one's `done`. Empty: one task, as before.
    public var then: [String] = []
    /// `--no-quick` turns it off: every request goes to the model, also one the loop could run
    /// itself (`AgentSettings.quickRequests`), for measuring.
    public var quickRequests = true
    /// `--ask-always` turns it off: the request's own words never approve a send, a post or a
    /// delete, so each asks (`AgentSettings.requestCanApprove`, `LiveConfiguration.requestCanApprove`).
    public var requestCanApprove = true

    public init(task: String, setup: String) {
        self.task = task
        self.setup = setup
    }

    /// The confirmation policy for this run: the flag, or ask when someone is at a
    /// terminal and deny when not (automated runs, SSH without a TTY).
    public func confirmAnswer(interactive: Bool) -> ConfirmAnswer {
        onConfirm ?? (interactive ? .ask : .deny)
    }
}

public struct CheckArguments: Hashable, Sendable {
    public var setup: String
    /// Run the synthetic readiness probes against the real model (needs a key).
    public var measure = false
    public var baseURL: String?

    public init(setup: String) { self.setup = setup }
}

/// `secondhand transcribe <audio-file>`: the on-device transcriber on a file (macOS 26).
public struct TranscribeArguments: Hashable, Sendable {
    public var file: String
    /// A locale identifier such as `en-US`; nil uses the system language.
    public var locale: String?

    public init(file: String, locale: String? = nil) {
        self.file = file
        self.locale = locale
    }
}

public struct CLIUsageError: Error, Hashable, Sendable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum CLIParser {
    /// Exit code for bad arguments (sysexits EX_USAGE), apart from the run outcomes 0...4.
    public static let usageExitCode: Int32 = 64

    public static let usage = """
    Usage:
      secondhand run "<task>" --setup <preset|path.json> [--max-turns N] [--timeout seconds]
                     [--classic] [--plan-first] [--verify-done always|unseen|never]
                     [--latency-json out.json] [--audit out.jsonl] [--base-url URL]
                     [--run-anyway] [--no-overlay] [--on-confirm deny|approve|ask]
                     [--auto-deny-confirms] [--no-elements] [--done-unseen] [--no-quick]
                     [--ask-always] [--quiet] [--then "<next request>" ...]
      secondhand check-setup <preset|path.json> [--measure] [--base-url URL]
      secondhand transcribe <audio-file> [--locale en-US]
      secondhand elements [--budget-ms N] [--max N] [--list]
      secondhand permissions

    Keys come from ANTHROPIC_API_KEY, OPENAI_API_KEY, GEMINI_API_KEY and
    SH_OPENAI_COMPAT_API_KEY, or else the Keychain (the app's Settings). An
    OpenAI-compatible key saved in the app belongs to one server and goes only there;
    no key goes over http unless the server is on this Mac. A run that sends that key
    says so on stderr first.

    The OpenAI-compatible server: --base-url, else SH_OPENAI_COMPAT_BASE_URL, else the
    setup's own baseURL, else http://localhost:11434/v1.

    Confirmations are asked on the terminal when there is one and denied when not;
    --auto-deny-confirms (same as --on-confirm deny) denies them without asking. A send,
    post or delete that the task itself asks for in plain words ("send Sam a message")
    runs without one, and the trace says "confirm: not asked, the request asked for this";
    never a payment or a transfer. --ask-always asks for each of them.

    The actor starts at once; --plan-first asks the setup's planner for a plan first and
    waits for it. By default no watcher checks done (--verify-done never), and a done
    written in the same reply as input waits for the next picture, unless that input was
    only open-app and the app came to the front; --done-unseen takes it
    at once after keys and clicks on listed elements: faster by one model call, but a wrong
    result can be reported as done. --verify-done always has the watcher check every done
    against the screen, and --verify-done unseen skips that check when the last turn ran no
    input and the screen did not change.

    Exit codes (run): 0 done, 1 failed, 2 timeout, 3 stopped by user, 4 setup grade F.

    --then "<next request>" (as often as needed) keeps the session open after done: each
    next request runs in order after the done before it, with the same model session, and
    the session ends after the last one's done. --max-turns and --timeout apply to each
    request. A request that fails, times out or is stopped ends the run with its exit code,
    and the requests after it do not run; exit 0 only when every request ended in done. The
    trace has a "request N:" line when each next request starts and a "result:" line when
    each one ends in done.

    Each turn sends the model the element list of the front window, so it can click a
    listed element by its label (click "Save"); --no-elements sends none.

    A request that is only opening an app, pressing a key or a named shortcut, scrolling,
    clicking an element by its label or typing ("open Slack", "press command k", "copy",
    "scroll down", "click send", "type hello", or up to four of them joined by "and" or
    "then") runs with no model call: the trace shows its step as "turn N (quick request, no
    model call)". Anything else goes to the model. --no-quick sends every request to the model.

    A line of the reply that looks like a command but does not parse stops the rest of
    that turn; the trace shows it as a "<" line with its kind and message.

    transcribe prints the on-device recognizer's partial and final results with their
    times, then the transcript (macOS 26; the speech model downloads once).

    elements reads the element list of the front window once and prints the app, the
    count, how many elements the walk saw and the cut dropped, whether it was cut short and
    the time it took; --list also prints the list, centers in screen points. It only reads
    (Accessibility) and sends nothing.
    """

    /// Parses arguments without the program name.
    public static func parse(_ args: [String]) throws(CLIUsageError) -> CLICommand {
        guard let verb = args.first else { return .help }
        var rest = Array(args.dropFirst())
        switch verb {
        case "help", "-h", "--help":
            return .help
        case "permissions":
            guard rest.isEmpty else { throw CLIUsageError("permissions takes no arguments") }
            return .permissions
        case "transcribe":
            var files: [String] = []
            var locale: String?
            while !rest.isEmpty {
                let a = rest.removeFirst()
                switch a {
                case "--locale": locale = try value(a, &rest)
                default:
                    if a.hasPrefix("--") { throw CLIUsageError("Unknown option \(a)") }
                    files.append(a)
                }
            }
            guard files.count == 1 else { throw CLIUsageError("transcribe needs one audio file") }
            return .transcribe(TranscribeArguments(file: files[0], locale: locale))
        case "elements":
            var e = ElementsArguments()
            while !rest.isEmpty {
                let a = rest.removeFirst()
                switch a {
                case "--budget-ms":
                    let v = try value(a, &rest)
                    guard let n = Int(v), n > 0 else { throw CLIUsageError("--budget-ms needs a positive whole number, got \(v)") }
                    e.budgetMs = n
                case "--max":
                    let v = try value(a, &rest)
                    guard let n = Int(v), n > 0 else { throw CLIUsageError("--max needs a positive whole number, got \(v)") }
                    e.maxElements = n
                case "--list": e.list = true
                default: throw CLIUsageError(a.hasPrefix("--") ? "Unknown option \(a)" : "elements takes no arguments, got \(a)")
                }
            }
            return .elements(e)
        case "check-setup":
            var positional: [String] = []
            var check = CheckArguments(setup: "")
            while !rest.isEmpty {
                let a = rest.removeFirst()
                switch a {
                case "--measure": check.measure = true
                case "--base-url": check.baseURL = try value(a, &rest)
                case "--setup": positional.append(try value(a, &rest))
                default:
                    if a.hasPrefix("--") { throw CLIUsageError("Unknown option \(a)") }
                    positional.append(a)
                }
            }
            guard positional.count == 1 else { throw CLIUsageError("check-setup needs exactly one preset or setup file") }
            check.setup = positional[0]
            return .checkSetup(check)
        case "run":
            var task: String?
            var setup: String?
            var run = RunArguments(task: "", setup: "")
            while !rest.isEmpty {
                let a = rest.removeFirst()
                switch a {
                case "--setup": setup = try value(a, &rest)
                case "--max-turns":
                    let v = try value(a, &rest)
                    guard let n = Int(v), n > 0 else { throw CLIUsageError("--max-turns needs a positive whole number, got \(v)") }
                    run.maxTurns = n
                case "--timeout":
                    let v = try value(a, &rest)
                    guard let s = Double(v), s > 0, s.isFinite else { throw CLIUsageError("--timeout needs a positive number of seconds, got \(v)") }
                    run.timeoutSeconds = s
                case "--classic": run.classic = true
                case "--plan-first": run.planFirst = true
                case "--verify-done":
                    let v = try value(a, &rest)
                    guard let d = VerifyDone(rawValue: v) else { throw CLIUsageError("--verify-done is always, unseen or never, got \(v)") }
                    run.verifyDone = d
                case "--latency-json": run.latencyJSON = try value(a, &rest)
                case "--audit": run.audit = try value(a, &rest)
                case "--base-url":
                    let v = try value(a, &rest)
                    guard let u = URL(string: v), u.scheme == "http" || u.scheme == "https", u.host() != nil else {
                        throw CLIUsageError("--base-url needs an http(s) URL, got \(v)")
                    }
                    run.baseURL = v
                case "--run-anyway": run.runAnyway = true
                case "--no-overlay": run.showOverlay = false
                case "--quiet", "-q": run.quiet = true
                case "--on-confirm":
                    let v = try value(a, &rest)
                    guard let c = ConfirmAnswer(rawValue: v) else { throw CLIUsageError("--on-confirm is deny, approve or ask, got \(v)") }
                    run.onConfirm = c
                case "--auto-deny-confirms": run.onConfirm = .deny
                case "--no-elements": run.elementList = false
                case "--done-unseen": run.doneUnseen = true
                case "--no-quick": run.quickRequests = false
                case "--ask-always": run.requestCanApprove = false
                case "--then":
                    let v = try value(a, &rest)
                    guard !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CLIUsageError("--then needs a request in quotes") }
                    run.then.append(v)
                case "--":
                    if task == nil, !rest.isEmpty { task = rest.removeFirst() }
                default:
                    if a.hasPrefix("--") { throw CLIUsageError("Unknown option \(a)") }
                    guard task == nil else { throw CLIUsageError("Only one task: put it in quotes") }
                    task = a
                }
            }
            guard let task, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CLIUsageError("run needs a task in quotes") }
            guard let setup else { throw CLIUsageError("run needs --setup <preset|path.json>") }
            run.task = task
            run.setup = setup
            return .run(run)
        default:
            throw CLIUsageError("Unknown command \(verb)")
        }
    }

    private static func value(_ flag: String, _ rest: inout [String]) throws(CLIUsageError) -> String {
        guard let v = rest.first, !v.hasPrefix("--") else { throw CLIUsageError("\(flag) needs a value") }
        rest.removeFirst()
        return v
    }
}

// MARK: - Permissions

/// TCC status as this process sees it.
public struct PermissionReport: Hashable, Sendable {
    public var screenRecording: Bool
    public var accessibility: Bool
    public var postEvents: Bool
    public var inputMonitoring: Bool

    public init(screenRecording: Bool, accessibility: Bool, postEvents: Bool, inputMonitoring: Bool) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.postEvents = postEvents
        self.inputMonitoring = inputMonitoring
    }

    public static func current() -> PermissionReport {
        PermissionReport(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
                         postEvents: CGPreflightPostEventAccess(), inputMonitoring: CGPreflightListenEventAccess())
    }

    /// Everything a run needs.
    public var allGranted: Bool { screenRecording && accessibility && postEvents && inputMonitoring }

    public var lines: [String] {
        func mark(_ b: Bool) -> String { b ? "granted" : "MISSING" }
        return [
            "Screen Recording   \(mark(screenRecording))   (see the screen)",
            "Accessibility      \(mark(accessibility))   (read controls, drive input)",
            "Post events        \(mark(postEvents))   (send synthetic mouse and keyboard)",
            "Input Monitoring   \(mark(inputMonitoring))   (notice the user taking over)",
        ]
    }
}
