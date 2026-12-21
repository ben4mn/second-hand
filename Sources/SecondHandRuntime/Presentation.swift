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

    public init(_ r: SetupReadiness, catalog: ModelCatalog, measuredAt: Date? = nil) {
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
        switch r.basis {
        case .catalog:
            basis = "Estimated from the model catalog"
        case .measured:
            if let d = measuredAt {
                basis = "Measured \(d.formatted(date: .abbreviated, time: .shortened))"
            } else {
                basis = "Measured by the readiness check"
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

    /// "Same as actor" / "Preset default" text for an unset role.
    public static func fallbackLabel(for role: ModelRole, setup: ModelSetup, catalog: ModelCatalog) -> String {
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

    public init() {}

    public mutating func apply(_ event: SessionEvent, now: Date = Date()) {
        switch event {
        case .readiness:
            break
        case .preparing:
            mode = .preparing
            startedAt = now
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
        case .resumed:
            mode = .running
            warning = nil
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

    public var isVisible: Bool { mode != .hidden }

    public var isActive: Bool {
        switch mode {
        case .preparing, .running, .waiting, .paused: true
        case .hidden, .finished: false
        }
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
        case .finished(let o): o.summary
        }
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
        case .finished(.done): "checkmark.circle"
        case .finished(.stopped): "stop.circle"
        case .finished: "exclamationmark.triangle"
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

    /// A short human description of a command for the pill.
    public static func describe(_ c: ParsedCommand) -> String {
        switch c.command {
        case .typeDelta: return "Typing"
        default:
            let line = c.sourceLine.trimmingCharacters(in: .whitespaces)
            return line.count > 48 ? String(line.prefix(47)) + "…" : line
        }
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
