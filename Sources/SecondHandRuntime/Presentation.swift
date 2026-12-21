import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol

// View logic shared by the app's views, kept here so it is unit-tested with
// `swift test`. Views only render these values.

// MARK: - Readiness banner

/// What the setup chip and the readiness banner show for a `SetupReadiness`.
public struct ReadinessBanner: Hashable, Sendable {
    public enum Style: String, Hashable, Sendable {
        /// Grade A or B: no banner, just the chip.
        case none
        /// Grade C: yellow banner, Run works.
        case caution
        /// Grade F: red block, Run needs "Run anyway".
        case blocked
    }

    public var grade: ReadinessGrade
    public var style: Style
    public var title: String
    /// Reasons, worst first (info-level notes left out of the banner).
    public var messages: [String]
    /// Every note, for the settings detail list.
    public var allNotes: [String]
    /// A better preset to switch to.
    public var recommendation: CatalogPreset?
    public var basis: String
    /// The actor's speed or accuracy was never measured: show "untested" beside the grade.
    public var untested: Bool

    public var allowsRunAnyway: Bool { style == .blocked }

    /// `taskResults`: the preset's real test tasks, when the setup is the preset's own.
    public init(_ r: SetupReadiness, catalog: ModelCatalog, measuredAt: Date? = nil, taskResults: TaskResults? = nil) {
        grade = r.grade
        untested = r.untested
        switch r.grade {
        case .A, .B:
            style = .none
            title = r.grade == .A ? "Ready" : "Ready, a little slower"
        case .C:
            style = .caution
            title = r.untested ? "Untested setup: it may be slow or miss clicks" : "This setup may be slow or miss clicks"
        case .F:
            style = .blocked
            title = "This setup cannot drive the screen well"
        }
        messages = r.warnings.filter { $0.severity != .info }.map(\.message)
        if messages.isEmpty, style != .none { messages = r.warnings.map(\.message) }
        allNotes = r.warnings.map(\.message)
        recommendation = r.recommendedPresetID.flatMap { catalog.preset(id: $0) }
        // The measured or tested fact first, saying plainly which it is.
        switch r.basis {
        case .catalog:
            if let t = taskResults {
                basis = "Tested: passed \(t.passed) of \(t.total) real test tasks (\(t.date))"
                let repeated = "Passed \(t.passed) of \(t.total) test tasks"
                messages.removeAll { $0.hasPrefix(repeated) }
            } else {
                basis = "Estimated from the model catalog; not tested"
            }
        case .measured:
            if let d = measuredAt {
                basis = "Measured on this Mac \(d.formatted(date: .abbreviated, time: .shortened))"
            } else {
                basis = "Measured on this Mac by the readiness check"
            }
        }
    }

    /// Whether Run is allowed: grade F only with the user's explicit "Run anyway".
    public func mayRun(runAnyway: Bool) -> Bool { style != .blocked || runAnyway }
}

// MARK: - Setup picker

/// One row of the preset picker.
public struct PresetOption: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    public var warning: String?
    public var grade: ReadinessGrade
    /// Never measured here; the grade is capped at C until it is.
    public var untested: Bool
    /// False when the preset needs something this build lacks (a live session).
    public var runnable: Bool
}

extension PresetOption {
    /// An item of the Settings preset pop-up: "Anthropic Fast (A)", "OpenAI (C, untested)".
    public var menuTitle: String {
        "\(name) (\(grade.rawValue)\(untested ? ", untested" : ""))"
    }
}

/// The card under the Settings preset pop-up: everything about the chosen preset.
public struct PresetDetail: Hashable, Sendable {
    public struct Role: Hashable, Sendable {
        public var role: String
        public var model: String
    }

    public var name: String
    public var summary: String
    public var warning: String?
    public var grade: ReadinessGrade
    public var untested: Bool
    /// Actor, planner, watcher and safety, with the model each uses.
    public var roles: [Role]

    public init?(presetID: String?, catalog: ModelCatalog) {
        guard let id = presetID, let p = catalog.preset(id: id) else { return nil }
        let graded = SetupGrader.grade(preset: p, catalog: catalog)
        name = p.name
        summary = p.summary
        warning = p.warning
        grade = graded.grade
        untested = graded.untested
        func title(_ c: ModelChoice) -> String { catalog.model(c)?.displayName ?? c.modelID }
        let actor = title(p.setup.actor)
        roles = ModelRole.allCases.map { role in
            let model: String
            switch (role, p.setup.explicitChoice(for: role)) {
            case (.actor, _): model = actor
            case (.planner, nil): model = "No planner"
            case (_, nil): model = "Same as actor (\(actor))"
            case (_, let c?): model = title(c)
            }
            return Role(role: role.rawValue.capitalized, model: model)
        }
    }
}

/// One entry of a per-role model menu.
public struct ModelOption: Hashable, Sendable, Identifiable {
    public var choice: ModelChoice
    public var title: String
    public var detail: String
    public var recommended: Bool
    public var id: String { choice.description }
}

public enum SetupPicker {
    /// Catalog presets in catalog order; unrunnable ones last.
    public static func presets(_ catalog: ModelCatalog) -> [PresetOption] {
        let all = catalog.presets.map { p -> PresetOption in
            let graded = SetupGrader.grade(preset: p, catalog: catalog)
            return PresetOption(id: p.id, name: p.name, summary: p.summary, warning: p.warning,
                         grade: graded.grade, untested: graded.untested,
                         runnable: RuntimeCatalog.isRunnable(p, catalog: catalog))
        }
        return all.filter(\.runnable) + all.filter { !$0.runnable }
    }

    /// Models that can play `role`: vision models (the watcher and actor need frames),
    /// not live-only, recommended ones first. `current` is kept even if not in the
    /// catalog (a custom local model).
    public static func models(for role: ModelRole, catalog: ModelCatalog, current: ModelChoice?) -> [ModelOption] {
        var out = catalog.models
            .filter { $0.liveOnly != true && ($0.vision || role == .safety) }
            .map { m in
                ModelOption(choice: m.choice, title: m.displayName,
                            detail: "\(m.provider.displayName) · \(m.cost.rawValue) cost" + (m.firstTokenMs.map { " · ~\($0) ms" } ?? ""),
                            recommended: m.recommendedRoles.contains(role))
            }
            .sorted { $0.recommended && !$1.recommended }
        if let c = current, !out.contains(where: { $0.choice == c }) {
            out.append(ModelOption(choice: c, title: c.modelID, detail: "\(c.provider.displayName) · not in the catalog", recommended: false))
        }
        return out
    }

    /// The preset row to show as selected: the saved one, or, when the catalog lacks it,
    /// the one the app falls back to and really uses. Showing it never writes it: the
    /// saved id stays, so a user preset comes back once its file loads again.
    public static func selectedPresetID(_ settings: AppSettings, catalog: ModelCatalog) -> String? {
        settings.preset(catalog: catalog)?.id
    }

    /// "Same as actor" / "Preset default" text for an unset role.
    /// An unset planner means no planner (none runs); other unset roles use the actor.
    public static func fallbackLabel(for role: ModelRole, setup: ModelSetup, catalog: ModelCatalog) -> String {
        if role == .planner, setup.planner == nil { return "No planner" }
        let c = setup.choice(for: role)
        let name = catalog.model(c)?.displayName ?? c.modelID
        return setup.explicitChoice(for: role) == nil && role != .actor ? "Same as actor (\(name))" : name
    }
}

// MARK: - Command bar

public enum CommandBarLogic {
    /// Run is enabled for a non-empty task when no run is active and the grade allows it.
    public static func canRun(task: String, isRunning: Bool, banner: ReadinessBanner, runAnyway: Bool, missingKeys: [ProviderKind]) -> Bool {
        !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isRunning && banner.mayRun(runAnyway: runAnyway) && missingKeys.isEmpty
    }

    /// The hint under the text field, if any.
    public static func hint(banner: ReadinessBanner, runAnyway: Bool, missingKeys: [ProviderKind]) -> String? {
        if let p = missingKeys.first { return "Add your \(p.displayName) API key in Settings." }
        switch banner.style {
        case .blocked: return runAnyway ? "Running anyway: \(banner.messages.first ?? banner.title)" : banner.messages.first ?? banner.title
        case .caution: return banner.messages.first
        case .none: return nil
        }
    }
}

// MARK: - HUD

/// What the HUD pill shows, folded from session events.
public struct HUDState: Hashable, Sendable {
    public enum Mode: Hashable, Sendable {
        case hidden
        case preparing
        case running
        case waiting(SessionPrompt)
        case paused(PauseInfo)
        case finished(SessionOutcome)
    }

    public var mode: Mode = .hidden
    public var task: String = ""
    public var agentState: AgentState = .idle
    /// The command running now (or the last one).
    public var currentCommand: String?
    public var lastSay: String?
    public var warning: String?
    public var turn = 0
    public var startedAt: Date?
    public var finishedAt: Date?
    public var commandCount = 0
    /// The microphone and the live caption, while voice is on.
    public var voice = VoiceCaption()
    /// The error the run is paused on, until it resumes. A stop that follows it reads as
    /// a failure ("Stopped after an error").
    public var pausedError: String?

    public init() {}

    /// The pill for a task the user just started: it names the task at once, before the
    /// session has built anything, and the clock runs from here.
    public init(task: String, startedAt: Date = Date()) {
        mode = .preparing
        self.task = task
        self.startedAt = startedAt
    }

    public mutating func apply(_ event: SessionEvent, now: Date = Date()) {
        switch event {
        case .readiness:
            break
        case .preparing:
            mode = .preparing
            if startedAt == nil { startedAt = now }
            finishedAt = nil
        case .started(let t):
            task = t
            mode = .running
        case .state(let s):
            agentState = s
            switch s {
            case .thinking, .acting:
                if case .finished = mode { break }
                mode = .running
            case .waitingForUser(let w):
                switch w {
                case .question(let q): mode = .waiting(.question(q))
                case .confirmation(let r): mode = .waiting(.confirm(r))
                case .speech: if case .finished = mode {} else { mode = .running } // listening; the task goes on
                }
            case .idle, .paused:
                break
            }
        case .turnStarted(let n):
            turn = n
        case .command(let c):
            currentCommand = Self.describe(c)
            commandCount += 1
        case .say(let s):
            lastSay = s
        case .prompt(let p):
            mode = .waiting(p)
        case .paused(let p):
            mode = .paused(p)
            if case .error(let m) = p { pausedError = m }
        case .resumed:
            mode = .running
            warning = nil
            pausedError = nil
        case .warning(let w):
            warning = w
        case .finished(let o):
            mode = .finished(o)
            finishedAt = now
        case .voice(let e):
            voice.apply(e)
        case .thought, .receipt, .plan, .watcher, .latency, .teardown, .activity, .promptRequest:
            break
        }
    }

    /// False for events `apply` ignores, so a UI can drop them before they reach the
    /// main actor. A case not listed here is kept (it reaches `apply`, which decides).
    public static func shows(_ event: SessionEvent) -> Bool {
        switch event {
        case .readiness, .thought, .receipt, .plan, .watcher, .latency, .teardown: false
        case .voice(.stableDraft), .voice(.audio): false
        default: true
        }
    }

    public var isVisible: Bool { mode != .hidden }

    public var isActive: Bool {
        switch mode {
        case .preparing, .running, .waiting, .paused: true
        case .hidden, .finished: false
        }
    }

    /// How the run ended, once it has.
    public var result: RunResult? {
        guard case .finished(let o) = mode else { return nil }
        return RunResult(o, pausedError: pausedError)
    }

    /// Headline text.
    public var title: String {
        switch mode {
        case .hidden: ""
        case .preparing: "Getting ready"
        case .running where agentState == .waitingForUser(.speech): "Listening"
        case .running: agentState == .acting ? "Working" : "Thinking"
        case .waiting(.confirm): "Needs your OK"
        case .waiting(.question): "Has a question"
        case .paused(.userTookOver): "Paused, you took over"
        case .paused(.requested): "Paused"
        case .paused(.error): "Paused on an error"
        case .finished: result?.headline ?? ""
        }
    }

    /// The line under the headline: what the agent is doing now, in plain words, else
    /// the task. While it waits on the user (a prompt, a pause) or has finished, the
    /// task: the last command would be stale.
    public var subtitle: String {
        switch mode {
        case .finished, .waiting, .paused: task
        default: currentCommand ?? (task.isEmpty ? "Starting…" : task)
        }
    }

    /// True when `subtitle` is what the agent is doing (one line); false when it is the
    /// task, which wraps so it is never cut.
    public var subtitleIsCommand: Bool {
        switch mode {
        case .preparing, .running: currentCommand != nil
        default: false
        }
    }

    /// The agent's latest `say` line while the run is active (the HUD wraps it to three
    /// lines). Nil once the run ends: the result takes its place.
    public var sayLine: String? {
        guard isActive, let s = lastSay?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// SF Symbol for the state.
    public var symbol: String {
        switch mode {
        case .hidden: "circle"
        case .preparing: "hourglass"
        case .running where agentState == .waitingForUser(.speech): "waveform"
        case .running: agentState == .acting ? "cursorarrow.motionlines" : "sparkles"
        case .waiting: "hand.raised"
        case .paused: "pause.circle"
        case .finished:
            switch result?.kind {
            case .done?: "checkmark.circle"
            case .stopped?: "stop.circle"
            default: "exclamationmark.triangle"
            }
        }
    }

    /// Seconds since the run began, frozen when it ends.
    public func elapsed(now: Date = Date()) -> TimeInterval {
        guard let s = startedAt else { return 0 }
        return max(0, (finishedAt ?? now).timeIntervalSince(s))
    }

    public static func formatElapsed(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// What the agent is doing, in plain words, for the pill (never the raw command).
    public static func describe(_ c: ParsedCommand) -> String {
        switch c.command {
        case .click(_, let button, let count):
            if button == .right { return "Right-clicking" }
            return count >= 3 ? "Triple-clicking" : count == 2 ? "Double-clicking" : "Clicking"
        case .type, .typeDelta: return "Typing"
        case .key: return "Pressing keys"
        case .scroll: return "Scrolling"
        case .drag: return "Dragging"
        case .move: return "Moving the pointer"
        case .hold: return "Holding down"
        case .release: return "Letting go"
        case .wait: return "Waiting"
        case .waitChange: return "Waiting for the screen"
        case .point, .circle, .arrow, .box, .label: return "Pointing something out"
        case .clear: return "Clearing its marks"
        default: return "Working"
        }
    }
}

/// The pill's buttons. The ones after which the agent goes on typing give the
/// keyboard back, so its keys never land in the pill.
public enum HUDAction: Hashable, Sendable {
    case allow, deny, answer, pause, resume, toggleMicrophone, stop, close, copy, tryAgain

    public var givesFocusBack: Bool {
        switch self {
        case .allow, .deny, .answer, .pause, .resume, .toggleMicrophone: true
        case .stop, .close, .copy, .tryAgain: false
        }
    }
}

// MARK: - Results

/// How a finished run reads: a short headline and the full message under it. Used by
/// the HUD's result and the recent-runs list.
public struct RunResult: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case done
        case failed
        /// Stopped by the user, with no error behind it.
        case stopped
    }

    public var kind: Kind
    /// "Done", "Failed", "Stopped after an error", ...
    public var headline: String
    /// The summary or the error message in full, nil when there is nothing more to say.
    public var detail: String?

    /// How long a result that does not stay is shown. The countdown stops while the
    /// pointer is over the pill.
    public static let hideAfterSeconds: TimeInterval = 15

    /// `pausedError` is the error the run was paused on when it stopped: that stop
    /// reads as a failure.
    public init(_ outcome: SessionOutcome, pausedError: String? = nil) {
        func text(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        switch outcome {
        case .done(let summary, let verified):
            kind = .done
            headline = verified == true ? "Done" : "Done (not verified)"
            detail = text(summary)
        case .failed(let m):
            kind = .failed
            headline = "Failed"
            detail = text(m)
        case .timedOut:
            kind = .failed
            headline = "Timed out"
            detail = nil
        case .blockedByReadiness(let r):
            kind = .failed
            headline = "Did not start"
            detail = text(r)
        case .stopped:
            if let m = pausedError.flatMap(text) {
                kind = .failed
                headline = "Stopped after an error"
                detail = m
            } else {
                kind = .stopped
                headline = "Stopped"
                detail = nil
            }
        }
    }

    /// A failure stays on screen until the user closes it or starts another task.
    public var staysUntilClosed: Bool { kind == .failed }

    /// Headline and message, for Copy.
    public var fullText: String { detail.map { "\(headline): \($0)" } ?? headline }

    /// The first line of `fullText`, at most 100 characters, for lists and menus.
    public var oneLine: String {
        let first = fullText.split(whereSeparator: \.isNewline).first.map(String.init) ?? fullText
        return first.count > 100 ? String(first.prefix(99)) + "…" : first
    }
}

/// Counts down a result's time on screen. The count stops while the pointer is over
/// the pill, and when the pointer leaves at least `graceAfterHover` seconds are left.
public struct ResultCountdown: Hashable, Sendable {
    public let seconds: TimeInterval
    public let graceAfterHover: TimeInterval
    public private(set) var elapsed: TimeInterval = 0
    public private(set) var hovering = false
    private var last: Date

    public init(seconds: TimeInterval = RunResult.hideAfterSeconds, graceAfterHover: TimeInterval = 3, start: Date) {
        self.seconds = seconds
        self.graceAfterHover = graceAfterHover
        last = start
    }

    /// The countdown for a result that hides on its own; nil for one that stays.
    public static func forResult(_ result: RunResult?, start: Date) -> ResultCountdown? {
        guard let result, !result.staysUntilClosed else { return nil }
        return ResultCountdown(start: start)
    }

    /// Moves the count to `now`. True when the result should hide.
    public mutating func tick(now: Date, hovering: Bool) -> Bool {
        if !self.hovering { elapsed += max(0, now.timeIntervalSince(last)) }
        if self.hovering, !hovering { elapsed = min(elapsed, max(0, seconds - graceAfterHover)) }
        self.hovering = hovering
        last = now
        return !hovering && elapsed >= seconds
    }
}

// MARK: - Voice

/// What the listening orb and the live caption show, folded from voice events. The
/// command bar folds `VoiceController.updates`; the HUD folds `.voice` session events.
public struct VoiceCaption: Hashable, Sendable {
    public var availability: VoiceAvailability?
    public var isListening = false
    /// Microphone level, 0...1.
    public var level: Double = 0
    public var isSpeaking = false
    /// The utterance in progress. Views dim `draft.volatile`.
    public var draft = VoiceDraft()
    /// The last finished utterance, shown until the next one starts.
    public var lastUtterance: String?
    public var error: String?

    public init() {}

    public mutating func apply(_ event: VoiceEvent) {
        switch event {
        case .availability(let a):
            availability = a
            if a == .ready { error = nil }
        case .listening(let on):
            isListening = on
            if !on {
                level = 0
                isSpeaking = false
            }
        case .level(let l):
            level = l
        case .speechStarted:
            isSpeaking = true
            draft = VoiceDraft()
            lastUtterance = nil
            error = nil
        case .draft(let d):
            draft = d
        case .utteranceEnded(let u):
            isSpeaking = false
            draft = VoiceDraft()
            lastUtterance = u.isEmpty ? nil : u.text
        case .error(let m):
            error = m
        case .stableDraft, .audio:
            break
        }
    }

    /// The draft while the user speaks, else the last utterance.
    public var caption: String {
        isSpeaking ? draft.text : (lastUtterance ?? "")
    }
}

/// Why the microphone does nothing, as a short caption the command bar shows when the
/// user clicks it (or presses ⌘L), and the voice settings show at the top.
public enum VoiceNotice {
    /// Nil when voice can run, or while it is still being checked.
    public static func caption(_ availability: VoiceAvailability?) -> String? {
        switch availability {
        case .needsNewerSystem?: "Voice needs macOS 26 or later. You can type the task instead."
        case .unsupportedLocale(let id)?: "On-device speech does not support \(id) yet. You can type the task instead."
        case .microphoneDenied?: VoiceAvailability.microphoneDenied.summary
        case .unavailable(let reason)?: "Voice is off: \(reason)"
        case .ready?, .needsDownload?, .preparing?, nil: nil
        }
    }
}
