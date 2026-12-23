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
    /// Reasons, worst first (info-level notes left out of the banner), each a sentence.
    /// None repeats the title or the basis line.
    public var messages: [String]
    /// Every note, for the settings detail list.
    public var allNotes: [String]
    /// A better preset to switch to.
    public var recommendation: CatalogPreset?
    /// Why to switch, one sentence beside the button: "Anthropic Fast is tested and graded A."
    public var recommendationLine: String?
    /// What the letter rests on: "Tested: ...", "Measured on this Mac ...", "Estimated
    /// from the model catalog". Empty when there is no letter (`notTested`).
    public var basis: String
    /// The actor's speed or accuracy was never measured (no check, no test results, no
    /// verified catalog numbers).
    public var untested: Bool
    /// Why the setup cannot run at all (its server address), nil when it can. Then there
    /// is no grade and no "Ready": the headline is "Cannot run" and the reason is the basis.
    public private(set) var cannotRun: String?

    public var allowsRunAnyway: Bool { style == .blocked }

    /// The chip and the Readiness row show a badge (a letter or a dash).
    public var showsGrade: Bool { cannotRun == nil }

    /// What to add before the setup can run or be checked, when a key is missing
    /// ("Add the key for gateway.example.com to check this setup."), nil when none is.
    /// The headline is then "Needs a key", the words the menu uses.
    public private(set) var needsKey: String?

    /// The state name of a setup that lacks its key, in the menu and the Readiness row.
    public static let needsKeyTitle = "Needs a key"

    /// The saved keys' names are still being read: until they are, the card says "Checking…"
    /// (the menu's word, `MenuSetupState.checkingLine`), never "Ready".
    public private(set) var keysUnknown = false

    public mutating func markKeysUnknown() {
        guard cannotRun == nil, needsKey == nil else { return }
        keysUnknown = true
    }

    /// A key is missing: the headline says so, and `line` says which one.
    public mutating func markNeedsKey(_ line: String) {
        guard cannotRun == nil else { return } // a setup that cannot run says that instead
        needsKey = line
    }

    /// The card follows the saved key source: a command typed and not saved, an empty
    /// command, a saved command whose latest test failed, or a key that is missing, each
    /// reads "Needs a key" with its own line (`KeyNeed`).
    public mutating func applyKeyState(missingKeys: [ProviderKind], draft: KeyCommandDraft, commandFailed: Bool, server: ServerBinding?) {
        if let line = KeyNeed.line(missingKeys: missingKeys, draft: draft, commandFailed: commandFailed, server: server) {
            markNeedsKey(line)
        }
    }

    /// "Check this setup" can run: the setup can run and has its key.
    public var allowsCheck: Bool { cannotRun == nil && needsKey == nil && !keysUnknown }

    /// The Readiness row's headline: "Cannot run", "Needs a key", "Not tested yet." or the grade's.
    public var headline: String {
        if cannotRun != nil { return title }
        if needsKey != nil { return Self.needsKeyTitle }
        if keysUnknown { return MenuSetupState.checkingLine }
        return notTested ? Self.notTestedShort : title
    }

    /// The headline while the readiness check runs: "Checking again" over an earlier result,
    /// "Checking" for a setup not tested yet. A state the check cannot change (cannot run,
    /// needs a key, keys still being read) keeps its own headline.
    public func headline(checking: Bool) -> String {
        guard checking, cannotRun == nil, needsKey == nil, !keysUnknown else { return headline }
        return notTested ? Self.checkingTitle : Self.checkingAgainTitle
    }

    public static let checkingAgainTitle = "Checking again"
    public static let checkingTitle = "Checking"

    /// The setup cannot run now: it cannot run at all, or it lacks its key. Its grade is
    /// then drawn in the neutral style, never green beside "Needs a key".
    public var blocksRunNow: Bool { cannotRun != nil || needsKey != nil }

    /// The line under the headline, nil for none.
    public var subline: String? {
        if cannotRun != nil { return basis }
        if let needsKey { return needsKey }
        if keysUnknown { return nil }
        if notTested { return Self.notTestedAction }
        return basis.isEmpty ? nil : basis
    }

    /// Under "Check this setup" while the setup cannot run.
    public static let cannotCheckLine = "Change the address to check this setup."

    /// The setup cannot run: no grade, no "Ready", no grader notes; the reason instead.
    /// `shown`: the card's line when the reason is said elsewhere on the screen (the
    /// address field says it in full: the card says "Fix the address above.").
    public mutating func markCannotRun(_ reason: String, shown: String? = nil) {
        cannotRun = reason
        title = "Cannot run"
        basis = shown ?? reason
        messages = []
        allNotes = []
    }

    /// The card's line when the address field above it says why the setup cannot run.
    public static let fixAddressLine = "Fix the address above."

    /// Nothing measured or tested stands behind the grade: its C is a cap, not a result.
    /// The chip shows a dash and the headline says so ("Not tested yet"). A setup that
    /// cannot run says that instead.
    public var notTested: Bool { untested && grade != .F && cannotRun == nil }

    /// The chip's letter, nil for a dash (or no badge at all: `showsGrade`).
    public var chipGrade: ReadinessGrade? { notTested || cannotRun != nil ? nil : grade }

    /// The headline of an untested setup, and what the hint and banner say for it.
    public static let notTestedTitle = "Not tested yet. Check this setup to see its speed and accuracy."
    /// The same in two parts, where the headline and the line under it are apart.
    public static let notTestedShort = "Not tested yet."
    public static let notTestedAction = "Check this setup to see its speed and accuracy."

    /// `taskResults`: the preset's real test tasks, when the setup is the preset's own.
    public init(_ r: SetupReadiness, catalog: ModelCatalog, measuredAt: Date? = nil, taskResults: TaskResults? = nil) {
        grade = r.grade
        untested = r.untested
        let notTested = r.untested && r.grade != .F
        switch r.grade {
        case .A, .B:
            style = .none
            title = r.grade == .A ? "Ready" : "Ready, a little slower"
        case .C:
            style = .caution
            title = notTested ? Self.notTestedTitle : "This setup may be slow or miss clicks."
        case .F:
            style = .blocked
            title = "This setup cannot drive the screen well."
        }
        let worthShowing = r.warnings.filter { $0.severity != .info }.map(\.message)
        messages = worthShowing.isEmpty && style != .none ? r.warnings.map(\.message) : worthShowing
        if notTested { messages.removeAll(where: Self.saysUntested) } // the headline says it
        messages = messages.map(Self.sentence)
        allNotes = r.warnings.map(\.message).filter { !notTested || !Self.saysUntested($0) }.map(Self.sentence)
        // Only a setup graded better, with a letter behind it, is worth switching to.
        let rec = r.recommendedPresetID.flatMap { catalog.preset(id: $0) }.flatMap { p -> (CatalogPreset, SetupReadiness)? in
            let g = SetupGrader.grade(preset: p, catalog: catalog)
            return g.grade < r.grade && !(g.untested && g.grade != .F) ? (p, g) : nil
        }
        recommendation = rec?.0
        recommendationLine = rec.map { p, g in
            p.taskResults != nil ? "\(p.name) is tested and graded \(g.grade.rawValue)." : "\(p.name) is graded \(g.grade.rawValue)."
        }
        // The measured or tested fact first, saying plainly which it is.
        switch r.basis {
        case .catalog:
            if let t = taskResults {
                let repeated = "Passed \(t.passed) of \(t.total) test tasks"
                messages.removeAll { $0.hasPrefix(repeated) }
                if style == .caution, t.total > 0, Double(t.passed) / Double(t.total) < SetupGrader.taskPassB {
                    // The test result is the reason: the headline says it, once.
                    title = "Passed \(t.passed) of \(t.total) test tasks (\(HumanDate.format(t.date))). It often fails."
                    basis = ""
                } else {
                    basis = "Tested: passed \(t.passed) of \(t.total) real test tasks (\(HumanDate.format(t.date)))"
                }
            } else {
                basis = notTested ? "" : "Estimated from the model catalog"
            }
        case .measured:
            if let d = measuredAt {
                basis = "Measured on this Mac on \(HumanDate.format(d))" // "14 Dec 2026", as the test dates read
            } else {
                basis = "Measured on this Mac by the readiness check"
            }
        }
    }

    /// A grader note that says a model is untested ("... is untested: ...; run the readiness check").
    static func saysUntested(_ message: String) -> Bool { message.contains(" is untested") }

    /// Ends `text` with a full stop unless it ends a sentence already.
    public static func sentence(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last, !".!?".contains(last) else { return t }
        return t + "."
    }

    /// Whether Run is allowed: grade F only with the user's explicit "Run anyway".
    public func mayRun(runAnyway: Bool) -> Bool { style != .blocked || runAnyway }

    /// What leads the Readiness row. `checking`: the readiness check is running.
    public func lead(checking: Bool) -> ReadinessLead {
        if cannotRun != nil { return .cannotRun }
        if needsKey != nil { return .needsKey }
        if checking || keysUnknown { return .checking }
        return .grade(chipGrade)
    }
}

/// What leads the Readiness row (and the welcome guide's readiness line): the grade badge
/// while the setup is ready (its letter, or a dash before it is tested), else a status
/// symbol in the state's colour. The grade already sits beside the setup's name above, so
/// a green letter never sits beside a state that keeps the setup from running.
public enum ReadinessLead: Hashable, Sendable {
    /// Ready: the badge (`ReadinessBanner.chipGrade`; nil draws the dash).
    case grade(ReadinessGrade?)
    /// Cannot run: its address, or a setup the catalog does not have (choose a setup).
    case cannotRun
    /// A key is missing, or its command is not saved or failed.
    case needsKey
    /// The readiness check is running: the grade may change.
    case checking

    /// The SF Symbol of a state; nil for the grade badge.
    public var symbol: String? {
        switch self {
        case .grade: nil
        case .cannotRun: "xmark.octagon.fill"
        case .needsKey: "key.fill"
        case .checking: "stopwatch"
        }
    }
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
    /// Graded on nothing measured or tested: the chip shows a dash, not the C cap.
    public var notTested: Bool { untested && grade != .F }

    /// The chip's letter, nil for a dash.
    public var chipGrade: ReadinessGrade? { notTested ? nil : grade }

    /// An item of the Settings setup pop-up: "Anthropic Fast (A)", "My Gateway (not tested yet)".
    public var menuTitle: String {
        notTested ? "\(name) (not tested yet)" : "\(name) (\(grade.rawValue))"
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
    /// The setup names a planner (`AgentSettings.planFirst` can wait for its plan).
    public var hasPlanner: Bool

    public var notTested: Bool { untested && grade != .F }
    public var chipGrade: ReadinessGrade? { notTested || cannotRun ? nil : grade }
    /// The setup cannot run (its server address): the card shows no badge.
    public var cannotRun = false

    /// `resultsApply`: false when the setup talks to another server than the one the
    /// preset's test results were run on; the card is then graded without them.
    /// `readiness`: the grade to show (`AppSettings.readiness(of:)`), so the card, the
    /// Readiness row and the pickers say the same; nil grades the preset alone.
    public init?(presetID: String?, catalog: ModelCatalog, resultsApply: Bool = true, readiness: SetupReadiness? = nil) {
        guard let id = presetID, var p = catalog.preset(id: id) else { return nil }
        // The warning never restates the results: the readiness headline says them, or
        // (another server) they do not apply.
        warning = p.warning.flatMap { Self.withoutTaskResults($0, p.taskResults) }.map(ReadinessBanner.sentence)
        if !resultsApply { p.taskResults = nil }
        let graded = readiness ?? SetupGrader.grade(preset: p, catalog: catalog)
        name = p.name
        summary = p.summary
        hasPlanner = p.setup.planner != nil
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

extension PresetDetail {
    /// Sentences of a local preset's summary that are false for a server elsewhere.
    public static let localClaims = ["Nothing leaves your network."]

    /// Drops `localClaims` from the summary (the setup talks to a server elsewhere).
    public mutating func dropLocalClaims() {
        var s = summary
        for claim in Self.localClaims { s = s.replacingOccurrences(of: claim, with: "") }
        summary = s.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// The preset's warning without a first sentence that restates its test results
    /// ("Experimental: passed 5 of 20 real test tasks."): the readiness headline says them.
    static func withoutTaskResults(_ warning: String, _ tasks: TaskResults?) -> String? {
        guard let t = tasks, let end = warning.firstIndex(of: "."),
              warning[..<end].contains("passed \(t.passed) of \(t.total)") else { return warning }
        let rest = warning[warning.index(after: end)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }
}

/// Dates for people: "14 Dec 2026", from the catalog's "2026-12-14".
public enum HumanDate {
    public static func format(_ iso: String) -> String {
        let parts = iso.split(separator: "-").compactMap { Int($0) }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard parts.count == 3, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return iso }
        return "\(parts[2]) \(months[parts[1] - 1]) \(parts[0])"
    }

    /// The same style for a moment, on its day in `calendar` (the person's own by default):
    /// "11 Dec 2026". One date style everywhere, whatever the system's date format.
    public static func format(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { return "" }
        return format("\(y)-\(m)-\(d)")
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
    /// Catalog presets in catalog order; unrunnable ones last. With `settings`, each is
    /// graded as Settings would grade it once chosen (`AppSettings.readiness(of:)`: its own
    /// address, its measured check), so a list never shows another grade than Settings.
    public static func presets(_ catalog: ModelCatalog, settings: AppSettings? = nil) -> [PresetOption] {
        let all = catalog.presets.map { p -> PresetOption in
            let graded = settings?.readiness(of: p, catalog: catalog) ?? SetupGrader.grade(preset: p, catalog: catalog)
            return PresetOption(id: p.id, name: p.name, summary: p.summary, warning: p.warning.map(ReadinessBanner.sentence),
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
    public static func hint(banner: ReadinessBanner, runAnyway: Bool, missingKeys: [ProviderKind], server: ServerBinding? = nil) -> String? {
        if let p = missingKeys.first {
            return p == .openAICompatible && server != nil ? "Add \(KeyName.the(p, server: server)) in Settings." : "Add your \(p.shortName) API key in Settings."
        }
        switch banner.style {
        case .blocked: return runAnyway ? "Running anyway: \(banner.messages.first ?? banner.title)" : banner.messages.first ?? banner.title
        case .caution: return banner.notTested ? ReadinessBanner.notTestedTitle : banner.messages.first ?? banner.title
        case .none: return nil
        }
    }
}

// MARK: - Keys and onboarding

extension ProviderKind {
    /// The name in a sentence ("Add the OpenAI-compatible key"): the display name without
    /// its examples.
    public var shortName: String { self == .openAICompatible ? "OpenAI-compatible" : displayName }
}

/// How a key is named to the person. "OpenAI-compatible" means nothing to most people (a
/// local setup, a team gateway), and that key belongs to one server: it is named by its
/// server, as the key field is ("Key for gateway.example.com").
public enum KeyName {
    /// "the Anthropic key", or "the key for gateway.example.com".
    public static func the(_ p: ProviderKind, server: ServerBinding?) -> String {
        if p == .openAICompatible, let server { return "the key for \(server.displayHost)" }
        return "the \(p.shortName) key"
    }

    /// "Add the key for gateway.example.com to check this setup."
    public static func addToCheck(_ p: ProviderKind, server: ServerBinding?) -> String {
        "Add \(the(p, server: server)) to check this setup."
    }

    /// "an" before a name that starts with a vowel ("an Anthropic key", "an OpenAI key"),
    /// else "a" ("a Gemini key").
    public static func article(_ name: String) -> String {
        "AEIOU".contains(name.prefix(1).uppercased()) ? "an" : "a"
    }

    /// The API Keys tab's link: "Get an Anthropic key", "Get a Gemini key".
    public static func getKey(_ p: ProviderKind) -> String {
        "Get \(article(p.displayName)) \(p.displayName) key"
    }
}

/// How a provider's key row reads, the same in the welcome guide's step 3, its step 4
/// and the API Keys tab (all read `AppModel.storedKeys` and the active key command).
public enum KeyRowStatus: Hashable, Sendable {
    /// A key command is in force for the setup's server.
    case fromCommand
    /// "Key saved in the Keychain", with Replace.
    case saved
    /// From the environment variable.
    case environment
    /// None: the paste field.
    case none
}

public enum KeyStatus {
    public static func row(_ p: ProviderKind, stored: Set<ProviderKind>, environment: Set<ProviderKind>,
                           fromCommand: Set<ProviderKind> = []) -> KeyRowStatus {
        if fromCommand.contains(p) { return .fromCommand }
        if stored.contains(p) { return .saved }
        if environment.contains(p) { return .environment }
        return .none
    }

    /// "Needs an Anthropic key.", "Needs Anthropic and OpenAI keys.", nil for none.
    public static func needsLine(_ providers: [ProviderKind]) -> String? {
        guard let first = providers.first else { return nil }
        if providers.count == 1 {
            return "Needs \(KeyName.article(first.shortName)) \(first.shortName) key."
        }
        return "Needs \(Phrase.list(providers.map(\.shortName))) keys."
    }

    /// Providers the setup needs a key for (`AppSettings.providersNeedingKeys`: a
    /// loopback server needs none) that have no key: none saved in the Keychain, none in
    /// the environment, and no active key command.
    public static func missing(needed: [ProviderKind], stored: Set<ProviderKind>, environment: Set<ProviderKind>,
                               fromCommand: Set<ProviderKind> = []) -> [ProviderKind] {
        needed.filter { !stored.contains($0) && !environment.contains($0) && !fromCommand.contains($0) }
    }
}

/// The line under "Needs a key", by what is wrong with the key source.
public enum KeyNeed {
    public static let commandFailed = "The key command failed. Change it and press Test command."
    /// The command's own notice says "Press Save" (`KeyCommandText.unsavedNotice`).
    public static let commandUnsaved = "The key command is not saved yet."
    public static let commandEmpty = "Enter the command that prints the key, then press Save."

    /// Nil when the key is in place.
    public static func line(missingKeys: [ProviderKind], draft: KeyCommandDraft, commandFailed failed: Bool, server: ServerBinding?) -> String? {
        switch draft {
        case .unsaved: return commandUnsaved
        case .empty: return commandEmpty
        case .none: break
        }
        if failed { return commandFailed }
        return missingKeys.first.map { KeyName.addToCheck($0, server: server) }
    }

    /// The key `line` asks for is added on the API Keys tab ("Open API Keys" beside it): a
    /// provider's own key. The OpenAI-compatible key belongs to the server, and its field is
    /// on the Setup tab with the address; a key command is fixed there too.
    public static func addedOnKeysTab(missingKeys: [ProviderKind], draft: KeyCommandDraft, commandFailed: Bool) -> Bool {
        guard draft == .none, !commandFailed, let first = missingKeys.first else { return false }
        return first != .openAICompatible
    }

    /// The button beside that line.
    public static let openKeysTitle = "Open API Keys"
}

/// The key command editor's own words.
public enum KeyCommandText {
    public static let caption = "Second Hand runs this command on your Mac and uses what it prints as the key."
    /// Under the field while its text is not saved: the one line that says to press Save.
    public static let unsavedNotice = "Not saved yet. Press Save to use this command."
}

/// The key command field's text as against the saved command, for the buttons and lines
/// elsewhere that depend on it.
public enum KeyCommandDraft: Hashable, Sendable {
    /// The field matches the saved command, or "Saved key" is chosen.
    case none
    /// "Key from a command" chosen, nothing typed, nothing saved.
    case empty
    /// Text typed that differs from the saved command.
    case unsaved

    /// The Readiness line under "Check this setup", nil when the usual line stands.
    public var checkLine: String? {
        switch self {
        case .none: nil
        case .empty: "Enter a command and press Save to check this setup."
        case .unsaved: "Save the command to check this setup."
        }
    }
}

/// The Blocked apps list in Settings: what the person adds is blocked on top of the apps
/// the policy always protects (`LiveConfiguration.safetyPolicy`), never instead of them.
public enum BlockedAppsCopy {
    /// The footer under the list. It names what `DefaultSafetyPolicy.defaultBlockedBundleIDs`,
    /// the settings rule and the system-prompt rule protect (tested).
    public static let footer = "The agent never opens, clicks or types in these apps. Password managers, Keychain Access, Script Editor, Automator, the installer, the login window, every terminal and the privacy panes of System Settings are always blocked, with their helpers. The agent never answers a macOS permission or password prompt either: you do."

    /// The list with `id` added, unless it is there already (ignoring case, as the policy matches).
    public static func adding(_ id: String, to list: [String]) -> [String] {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return list }
        return list + [trimmed]
    }
}

/// The switch above Blocked apps: the request's own words may approve what it asked for
/// (`AppSettings.requestCanApprove`).
public enum RequestApprovalCopy {
    public static let header = "Asking first"
    public static let title = "Skip the OK when I asked for it"
    public static let caption = "If your request says to send, post or delete something, Second Hand does it without asking. It still asks before a payment, and before anything you did not ask for."
}

/// Words of the welcome guide that depend on the setup and the app's state.
public enum OnboardingCopy {
    /// Why step 3's Continue is off, said as how to go on; nil when it is on. The address
    /// cannot run, the key command field is empty or holds text that is not saved, or the
    /// saved command failed its test. The key command's own notice says "Press Save to use
    /// this command" already: this line does not repeat it.
    /// `missingKey`: the setup needs a key and none is saved ("Saved key" chosen);
    /// `commandOffered`: "Key from a command" is there to choose instead.
    public static func continueHold(serverProblem: String?, draft: KeyCommandDraft, commandFailed: Bool = false,
                                    missingKey: Bool = false, commandOffered: Bool = false) -> String? {
        if let p = serverProblem {
            return p == ServerKeyText.httpBlocked ? "Change the address to https, or choose another setup." : "Change the address, or choose another setup."
        }
        switch draft {
        case .empty: return "Enter a command and press Save to continue."
        case .unsaved: return "Save the command to continue."
        case .none: break
        }
        if commandFailed { return commandFailedHold }
        if missingKey { return commandOffered ? "Paste the key and press Save, or choose Key from a command." : "Paste the key and press Save." }
        return nil
    }

    /// Step 4's way back to step 1 while a permission the test needs is off.
    public static let backToPermissionsTitle = "Back to permissions"

    /// Step 3's first line: the model that sees the screen and acts.
    public static func modelLine(_ actorName: String) -> String { "Model: \(actorName)." }

    /// Step 3 after the saved key command failed its test.
    public static let commandFailedHold = "The command did not print a key. Change it and press Test command, or choose Saved key."

    /// Step 4's first line: how to run the test, or, when the setup cannot run or lacks its
    /// key, what the test does and what it needs first. With "Run the test" on screen its
    /// caption says what the test does (`testCaption`), so this line does not.
    public static func testIntro(actorName: String, cannotRun: Bool, needsKey: Bool = false, permissionsOff: Bool = false) -> String {
        if cannotRun { return "The short test opens TextEdit and types \u{201C}hello\u{201D}. It needs a setup that can run." }
        if needsKey { return "The short test opens TextEdit and types \u{201C}hello\u{201D}. It needs the key first." }
        if permissionsOff { return "The short test opens TextEdit and types \u{201C}hello\u{201D}. It needs the permissions below first." }
        return "Run a short test. It uses \(actorName). Move your mouse or press a key at any time to take over; press Esc twice to stop."
    }

    /// Step 3's "This setup needs no API key.", nil where the step asks for a key, where
    /// the setup cannot run (the address field says why), or where the address caption
    /// says it already ("A server on this Mac needs no key."): it is said once.
    public static func noKeyLine(asksForKey: Bool, serverProblem: String?, captionSaysNoKey: Bool) -> String? {
        asksForKey || serverProblem != nil || captionSaysNoKey ? nil : "This setup needs no API key."
    }

    /// Step 4's line for a setup whose speed and accuracy were never measured. The short
    /// test and the readiness check are two things: this line is about the check only, so
    /// it cannot be read as "the test did not run" after the test passed.
    public static let notMeasuredLine = "Speed and accuracy are not measured yet. Check this setup to measure them."

    /// The readiness banner as step 4 shows it: a setup not tested yet reads
    /// `notMeasuredLine`. Only here: the Readiness card, the setup lists and the menu keep
    /// "Not tested yet".
    public static func stepFourBanner(_ banner: ReadinessBanner) -> ReadinessBanner {
        var b = banner
        if b.notTested { b.title = notMeasuredLine }
        return b
    }

    /// The short test's newest run, as step 4 says it with "Run the test".
    public struct TestResult: Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case passed, failed, stopped }
        public var kind: Kind
        /// "The test passed.", "The test did not pass.", "The test was stopped."
        public var title: String
        /// What went wrong and what to do next; nil after a pass.
        public var detail: String?
    }

    public static let testPassedLine = "The test passed."
    public static let testFailedLine = "The test did not pass."
    public static let testStoppedLine = "The test was stopped."
    /// After a failure whose reason does not say what to do.
    public static let afterFailure = "Run the test again, or choose another setup in step 2."

    /// Step 4's line for the short test's newest run, nil before it ran.
    public static func testResult(_ recent: RecentRuns) -> TestResult? {
        guard let run = recent.latest(limit: RecentRuns.capacity).first(where: { $0.task == testTask }) else { return nil }
        let r = run.result
        switch r.kind {
        case .done:
            return TestResult(kind: .passed, title: testPassedLine)
        case .stopped:
            return TestResult(kind: .stopped, title: testStoppedLine, detail: "Run the test again to finish it.")
        case .failed:
            return TestResult(kind: .failed, title: testFailedLine, detail: failureDetail(r))
        }
    }

    /// The reason in plain words, then what to do, said once: a reason that says what to
    /// do already ("Try again.") is not followed by a second one. A refused key or a key
    /// command is fixed in step 3, where the guide asks for them.
    static func failureDetail(_ r: RunResult) -> String {
        if r.keyCommandFailure != nil {
            return [r.detail, "Change the command in step 3, then run the test again."].compactMap { $0 }.joined(separator: " ")
        }
        switch r.problem {
        case .keyRefused?:
            return "The server refused the key. Check the key in step 3, then run the test again."
        case .commandKeyRefused?, .rateLimited?, .providerTrouble?:
            return r.detail ?? afterFailure
        case .timedOut?, .noConnection?:
            // The short reason: the step's own next step follows (not "try again" twice).
            return [r.problem?.text, afterFailure].compactMap { $0 }.joined(separator: " ")
        case nil:
            // "Timed out" has no message of its own: its headline is the reason.
            let reason = r.detail ?? (r.headline == "Failed" ? nil : ReadinessBanner.sentence(r.headline))
            return [reason, afterFailure].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// Step 4's main button when the key is missing: back to step 3.
    public static let addKeyTitle = "Add the key"

    /// The task the test runs.
    public static let testTask = "open TextEdit and type hello"
    /// Under "Check this setup" and under "Run the test", so the two do not sound alike.
    public static let checkCaption = "Checks that the model answers. Does not touch your screen."
    public static let testCaption = "Opens TextEdit and types hello."

    /// The test's newest run finished: "Done" becomes the main button.
    public static func testPassed(_ recent: RecentRuns) -> Bool {
        testResult(recent)?.kind == .passed
    }

    /// Step 4's main button when the setup cannot run: back to step 3.
    public static let changeAddressTitle = "Change the address"
    /// Step 4: where to fix a setup that cannot run.
    public static let cannotRunWhere = "Change the address in step 3, or choose another setup in step 2."

    /// Step 4 when the setup cannot run (its address): said plainly, with the reason.
    public static func cannotRunLine(serverProblem: String?) -> String? {
        guard let p = serverProblem else { return nil }
        return p.hasPrefix("This setup cannot run") ? p : "This setup cannot run. \(p)"
    }

    /// Step 3's title, named by what the setup needs: its server ("Connect My Gateway"),
    /// else its key ("Add your Anthropic key").
    public static func connectStepTitle(setupName: String, needsServer: Bool, keysNeeded: [ProviderKind]) -> String {
        if needsServer || keysNeeded.isEmpty { return "Connect \(setupName)" }
        return keysNeeded.count == 1 ? "Add your \(keysNeeded[0].shortName) key" : "Add your keys"
    }

    /// The last line of the test step: the shortcut, or why it does not work.
    public static func shortcutLine(_ hotkey: HotkeySpec, available: Bool) -> String {
        available ? "Afterwards, press \(hotkey.display) anywhere to give Second Hand a task."
            : "\(hotkey.display) is not working: another app or macOS uses it. Choose another shortcut in Settings."
    }

    /// Step 4's line for a setup not tested yet whose key is still missing: the check
    /// cannot run either, so it says what to do first. Nil when a key is not missing.
    public static func notTestedLine(missingKeys: [ProviderKind], server: ServerBinding? = nil) -> String? {
        missingKeys.first.map { "\(ReadinessBanner.notTestedShort) Add \(KeyName.the($0, server: server)) first (step 3)." }
    }

    /// Why "Run the test" cannot start, once, and where to fix it. Nil when it can.
    public static func testNotice(missingKeys: [ProviderKind], runHint: String?, banner: ReadinessBanner, server: ServerBinding? = nil) -> String? {
        if let p = missingKeys.first { return "Add \(KeyName.the(p, server: server)) in step 3 first (Back)." }
        // The banner says why already when there is one.
        return banner.style == .none ? runHint : nil
    }
}

/// The "Plan before acting" switch (`AppSettings.planFirst`).
public enum PlanFirstSwitch {
    public static let title = "Plan before acting"
    public static let caption = "Starts slower. Can help on long tasks."
    public static let noPlannerReason = "This setup has no planner."

    /// Why the switch is off and disabled, nil when it can be used.
    public static func disabledReason(_ setup: ModelSetup) -> String? {
        setup.planner == nil ? noPlannerReason : nil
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
    /// The newest prompt the session asked, with the id that answers it. It stays until
    /// the next one replaces it: the loop's state and its prompts come on two streams,
    /// so a state change may arrive between a prompt and its request.
    public var promptRequest: PromptRequest?
    /// What the session waits on (planning, checking the result, recovering), nil when
    /// it waits on nothing.
    public var activity: SessionActivity?
    /// The model failed or went quiet and the turn is being sent again.
    public var modelRetrying = false
    /// Why the loop dropped what it had planned and looks again, until the model answers:
    /// the user used the Mac during or just after a prompt, or the screen or focus changed
    /// before an approved action.
    public var lookedAgain: LookAgainReason?
    /// The command line the setup's OpenAI-compatible key came from, when it failed with
    /// a refused key from that provider (the result then names the tool).
    public var keyCommand: String?
    /// The run's key command failed before anything was built: the result shows its own
    /// words, never the provider wording (`RunResult.Source.keyCommand`).
    public var keyCommandFailure: CommandKeyError?
    /// The loop has started the task: a failure from here on is a model's error. Before
    /// it, only a model that failed to start is ("Could not start the actor model ...").
    public private(set) var loopStarted = false
    /// An `open-app` step is running: the next receipt says how it went.
    private var openingApp = false
    /// A step failed and the run goes on: the pill reads as the "trying another way" wait
    /// ("Thinking", "Trying another way"), with the failure on the line under it, until the
    /// next step starts.
    public private(set) var stepFailed = false
    /// Answers the user gave in the pill, counted, and the count when the newest request
    /// arrived: a request that arrived before the last answer is not answerable.
    public private(set) var answersGiven = 0
    private var requestArrivedAfter = 0
    /// In a session that stays open after a task: it waits for the person's next request
    /// (`SessionEvent.waitingForNextRequest`). The result of the request before is on screen
    /// (`mode` is `.finished(.done)`) and the session goes on; only `requestStarted` or the
    /// end of the session leaves the wait.
    public private(set) var waitsForNextRequest = false
    /// The session ended while it waited for the next request (the end words, Stop or close,
    /// the silence limit): its result was on screen already.
    public private(set) var endedWhileWaiting = false
    /// The request the pill shows: 1 for the task, then 2, 3, ... in a session that stays open.
    public private(set) var requestNumber = 1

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
        case .promptRequest(let r):
            promptRequest = r
            requestArrivedAfter = answersGiven
            mode = .waiting(r.prompt)
            activity = nil
            modelRetrying = false
            lookedAgain = nil
            stepFailed = false
        case .preparing:
            mode = .preparing
            if startedAt == nil { startedAt = now }
            finishedAt = nil
        case .started(let t):
            task = t
            mode = .running
            loopStarted = true
        case .state(let s):
            agentState = s
            // A result is on screen. The loop's states and its updates come on two streams,
            // so a state sent before the `done` can arrive after `requestFinished`: only
            // `requestStarted` takes the pill back to running.
            if case .finished = mode { break }
            switch s {
            case .thinking, .acting:
                mode = .running
            case .waitingForUser(let w):
                switch w {
                case .question(let q): mode = .waiting(.question(q))
                case .confirmation(let r): mode = .waiting(.confirm(r))
                case .speech: mode = .running // listening; the task goes on
                case .nextRequest: break // `requestFinished` and `waitingForNextRequest` say it
                }
            case .idle, .paused:
                break
            }
        case .turnStarted(let n):
            turn = n
        case .command(let c):
            currentCommand = Self.describe(c)
            commandCount += 1
            if case .openApp = c.command { openingApp = true }
            modelRetrying = false
            lookedAgain = nil
            stepFailed = false
        case .say(let s):
            lastSay = s
            modelRetrying = false
        case .receipt(let r):
            if let why = LookAgainReason(r) { lookedAgain = why }
            // `open-app` that did not work says why, and the pill reads as trying another
            // way; a takeover pauses, and the pause says it.
            if openingApp, let text = LoopWording.openAppFailure(r) {
                warning = text
                stepFailed = true
            }
            openingApp = false
        case .stepDone(let line):
            currentCommand = line // a normal step line, such as "Opened Safari."
            openingApp = false
            modelRetrying = false
            stepFailed = false
        case .prompt(let p):
            mode = .waiting(p)
        case .paused(let p):
            mode = .paused(p)
            activity = nil
            modelRetrying = false
            stepFailed = false
            if case .error(let m) = p { pausedError = m }
        case .resumed:
            mode = .running
            warning = nil
            pausedError = nil
        case .warning(let w):
            // The loop's retry line is technical: the pill says it in plain words instead.
            if Self.isRetryWarning(w) { modelRetrying = true } else { warning = Self.plainWarning(w) }
        case .activity(let a):
            activity = a
            if a != nil {
                modelRetrying = false
                lookedAgain = nil
            }
        case .requestFinished(let summary, let verified):
            // A request of a session that stays open ended in `done`: its result, as a
            // finished task shows it, while the session goes on.
            mode = .finished(.done(summary: summary, verified: verified))
            finishedAt = now
            activity = nil
            modelRetrying = false
            lookedAgain = nil
            stepFailed = false
        case .waitingForNextRequest:
            if case .finished(.done) = mode { waitsForNextRequest = true }
        case .requestStarted(let n, let text, _):
            // The next request: the running look, its own text and its own clock.
            waitsForNextRequest = false
            requestNumber = n
            task = text
            mode = .running
            startedAt = now
            finishedAt = nil
            turn = 0
            commandCount = 0
            currentCommand = nil
            lastSay = nil
            warning = nil
            pausedError = nil
            activity = nil
            modelRetrying = false
            lookedAgain = nil
            stepFailed = false
            openingApp = false
            loopStarted = true
        case .finished(let o):
            endedWhileWaiting = waitsForNextRequest
            waitsForNextRequest = false
            if case .finished = mode {} else { finishedAt = now } // a request's result keeps its time
            mode = .finished(o)
            activity = nil
            modelRetrying = false
            lookedAgain = nil
            stepFailed = false
        case .voice(let e):
            voice.apply(e)
        default:
            // .thought, .plan, .watcher, .latency, .teardown, and any event added later:
            // nothing the pill shows.
            break
        }
    }

    /// A command the loop dropped before it ran, so it looks at the screen again.
    public static func isLookedAgain(_ r: Receipt) -> Bool { LookAgainReason(r) != nil }

    /// A role call that failed ("watcher check failed: HTTP 529 ..."), in plain words:
    /// what did not happen, and the provider problem when it is one. Other warnings stay.
    public static func plainWarning(_ w: String) -> String {
        guard let failure = LoopWording.roleCheckFailure(w) else { return ReadinessBanner.sentence(w) }
        let what = switch failure.role {
        case .watcher: "Could not check the result."
        case .safety: "Could not get the safety review."
        case .planner: "Could not get a plan."
        case .actor: "The model did not answer."
        }
        return ProviderProblem(message: failure.message).map { "\(what) \($0.text)" } ?? what
    }
    /// The id to answer the prompt on screen with: the newest request, if it is the
    /// prompt shown and it arrived after the last answer. The id comes only from
    /// `.promptRequest`, never from the words: a new prompt with the same words as the
    /// one just answered is not answerable until its own request arrives.
    public var answerablePromptID: PromptID? {
        guard case .waiting(let p) = mode, let r = promptRequest, r.prompt == p, requestArrivedAfter == answersGiven else { return nil }
        return r.id
    }

    /// The user answered a prompt in the pill.
    public mutating func noteAnswered() { answersGiven += 1 }

    /// The loop refused the answer as too soon after the last one (`AnswerResult.tooSoon`):
    /// the prompt stays up, answerable with its own id again.
    public mutating func reopenPrompt() { requestArrivedAfter = answersGiven }

    /// Where a failure message came from, for the run's result.
    public func failureSource(of message: String) -> RunResult.Source {
        if let keyCommandFailure { return .keyCommand(keyCommandFailure) }
        if loopStarted { return .model }
        return ModelRole.allCases.contains { message.hasPrefix("Could not start the \($0.rawValue) model") } ? .model : .other
    }

    /// The loop's line when it sends a failed or silent turn again
    /// ("Model error (network); retrying", `LoopWording`).
    public static func isRetryWarning(_ w: String) -> Bool { LoopWording.isRetryWarning(w) }

    /// The pill's line while the model is retried.
    public static let retryingLine = "The model is slow. Trying again."

    /// The error the run is paused on, in plain words when it is a provider failure.
    public var pausedErrorText: String? {
        pausedError.map { m in
            ProviderProblem(message: m).map { $0.forCommandKey(keyCommand != nil).text(message: m, commandTool: keyCommand.map(KeyCommandTool.name)) } ?? m
        }
    }

    /// False for events `apply` ignores, so a UI can drop them before they reach the
    /// main actor. A case not listed here is kept (it reaches `apply`, which decides).
    public static func shows(_ event: SessionEvent) -> Bool {
        switch event {
        case .receipt(let r): isLookedAgain(r) || LoopWording.openAppFailure(r) != nil
        case .readiness, .thought, .plan, .watcher, .latency, .teardown: false
        case .voice(.stableDraft), .voice(.audio): false
        default: true
        }
    }

    public var isVisible: Bool { mode != .hidden }

    /// The session ended while it waited for the next request, after a `done`: the pill goes
    /// away at once, since that result was on screen already. Any other end shows as today.
    public var hidesAtOnce: Bool { endedWhileWaiting && result?.kind == .done }

    /// What the pill shows while the session waits for the next request, nil otherwise.
    /// Microphone on: "Listening", the result's headline under it, and what to say (the last
    /// seconds counted out: `endsIn`). Off: the result as a finished task shows it, and how to
    /// go on in the command bar.
    public func nextRequestLook(listening: Bool, endsIn: Int?, hotkey: HotkeySpec, hotkeyAvailable: Bool) -> NextRequestLook? {
        guard waitsForNextRequest, let r = result else { return nil }
        if listening {
            return NextRequestLook(title: NextRequestCopy.listeningTitle, subtitle: r.headline,
                                   hint: endsIn.map(NextRequestCopy.endsIn) ?? NextRequestCopy.sayNext, endsSoon: endsIn != nil)
        }
        return NextRequestLook(title: r.headline, subtitle: task, hint: NextRequestCopy.typeNext(hotkey, available: hotkeyAvailable),
                               endsSoon: false)
    }

    /// The result's note as the pill shows it ("The agent says it finished. The check of the
    /// result did not run."): none while the session waits for the next request, with the
    /// microphone on or off, since the headline ("Done, not checked") says it and the pill
    /// shows after every request. A session that has ended shows it as before.
    public var resultNote: String? {
        waitsForNextRequest ? nil : result?.note
    }

    public var isActive: Bool {
        switch mode {
        case .preparing, .running, .waiting, .paused: true
        case .hidden, .finished: false
        }
    }

    /// How the run ended, once it has.
    public var result: RunResult? {
        guard case .finished(let o) = mode else { return nil }
        let source: RunResult.Source = if case .failed(let m) = o { failureSource(of: m) } else { .model } // a pause comes from the loop
        return RunResult(o, pausedError: pausedError, keyCommand: keyCommand, source: source)
    }

    /// Headline text.
    public var title: String {
        switch mode {
        case .hidden: ""
        case .preparing: "Getting ready"
        case .running where agentState == .waitingForUser(.speech): "Listening"
        case .running where stepFailed: "Thinking" // a step failed: it decides what to do instead
        case .running: agentState == .acting ? "Working" : "Thinking"
        case .waiting(.confirm): "Needs your OK"
        case .waiting(.question): "Has a question"
        case .paused(.userTookOver): "Paused, you took over"
        case .paused(.requested): "Paused"
        case .paused(.error): "Paused on an error"
        case .paused(.targetChanged): "Paused"
        case .finished: result?.headline ?? ""
        }
    }

    /// The line under the headline: what the agent is doing now, in plain words, else
    /// the task. While it waits on the user (a prompt, a pause) or has finished, the
    /// task: the last command would be stale. A retry or a wait (planning, checking the
    /// result) comes before the last command, which is stale then too.
    public var subtitle: String {
        switch mode {
        case .finished, .waiting, .paused: task
        default: doingLine ?? (task.isEmpty ? "Starting…" : task)
        }
    }

    /// What the agent is doing, in plain words, while it runs.
    private var doingLine: String? {
        if modelRetrying { return Self.retryingLine }
        if let lookedAgain { return lookedAgain.line }
        if stepFailed { return SessionActivity.recovering.label } // the failure is on the line under it
        if let activity { return activity.label }
        return currentCommand
    }

    /// True when `subtitle` is what the agent is doing (one line); false when it is the
    /// task, which wraps so it is never cut.
    public var subtitleIsCommand: Bool {
        switch mode {
        case .preparing, .running: doingLine != nil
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
        case .running where stepFailed: "sparkles"
        case .running: agentState == .acting ? "cursorarrow.motionlines" : "sparkles"
        case .waiting: "hand.raised"
        case .paused: "pause.circle"
        case .finished:
            switch result?.kind {
            case .done?: result?.unchecked == true ? "questionmark.circle" : "checkmark.circle"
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
        case .openApp(let name): return "Opening \(name)"
        default: return "Working"
        }
    }
}

/// Why the loop dropped a command before it ran and looks at the screen again.
public enum LookAgainReason: String, Hashable, Sendable {
    /// The user clicked, typed or scrolled while a prompt was open or after answering.
    case usedTheMac
    /// The last-moment check found the screen or the focus changed since the review.
    case screenChanged
    /// Keyboard focus moved somewhere the model has not seen before it typed.
    case focusMoved

    /// From a receipt, nil for any other (`LoopWording`).
    public init?(_ r: Receipt) {
        guard let why = LoopWording.lookAgain(r.outcome) else { return nil }
        self = why
    }

    /// The pill's line.
    public var line: String {
        switch self {
        case .usedTheMac: "You used the Mac, so I looked again."
        case .screenChanged: "The screen changed, so I looked again."
        case .focusMoved: "Focus moved, so I looked again."
        }
    }
}

extension SessionActivity {
    /// The pill's plain-word line for the wait.
    public var label: String {
        switch self {
        case .planning: "Planning"
        case .checkingResult: "Checking the result"
        case .recovering: "Trying another way"
        }
    }
}

/// The words beside a confirmation's Allow and Deny.
public enum ConfirmCopy {
    /// What Deny really does: the action and the rest of that turn do not run, the model is
    /// told the person declined and not to try it again unless asked, and the run goes on
    /// (`AgentLoop`: `t.declined`, `abortTurn(.declined)`, the turn ends `.continue`).
    /// Stop, in the pill's header, ends the whole task.
    public static let denyCaption = "Deny skips this action, and the agent goes on without it. Stop ends the task."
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
    /// A provider failure reads in plain words (`ProviderProblem`).
    public var detail: String?
    /// The provider's own message behind a plain-word `detail`, for Copy.
    public var technical: String?
    /// The plain-word problem, when the failure is one.
    public var problem: ProviderProblem?
    /// A line about how far to trust the result, above the detail: "The agent says it
    /// finished. The check of the result did not run."
    public var note: String?
    /// Done, but the watcher's check of the result did not run (the pill's symbol is neutral).
    public var unchecked: Bool { kind == .done && note != nil }

    /// Where a failure's message came from. Only a model's error is read for a provider
    /// problem ("HTTP 401", "timed out"): Second Hand's own failures and a key command's
    /// words are shown as they are, whatever words they hold.
    public enum Source: Hashable, Sendable {
        /// A model provider's error: a model failed to start, or a turn failed.
        case model
        /// Second Hand's own: the setup, input, screen capture.
        case other
        /// The run's key command failed (typed from where it was thrown).
        case keyCommand(CommandKeyError)
    }

    /// The run's key command failed: its own error.
    public var keyCommandFailure: CommandKeyError?

    /// The result's main button: Try again, or Open Settings where the fix is in Settings.
    /// A refused key from a command, or a command that failed or timed out, is fixed
    /// outside the app (sign in with the tool), so Try again stays the main button there;
    /// a command that is not found or prints no key is fixed on the Setup tab.
    public var mainActionIsSettings: Bool {
        if let e = keyCommandFailure {
            switch e {
            case .failed, .timedOut: return false
            case .couldNotStart, .notFound, .empty, .notAKey, .tooLong: return true
            }
        }
        return problem == .keyRefused || (problem == nil && fixInSettings == .apiKeys)
    }

    /// Where in Settings the user fixes this failure, when there is such a place: the
    /// API Keys tab for a refused or missing key, the Setup tab for a key command.
    public var fixInSettings: SettingsPlace? {
        if keyCommandFailure != nil { return .setup }
        switch problem {
        case .keyRefused?: return .apiKeys
        case .commandKeyRefused?: return .setup
        default: return kind == .failed && (detail?.hasPrefix("No API key for") ?? false) ? .apiKeys : nil
        }
    }

    /// How long a result that does not stay is shown. The countdown stops while the
    /// pointer is over the pill.
    public static let hideAfterSeconds: TimeInterval = 15

    /// `pausedError` is the error the run was paused on when it stopped: that stop
    /// reads as a failure. `keyCommand`: the command the refused key came from, so the
    /// result names the tool to sign in with again. `source`: where a failure's message
    /// came from (only a model's error is read for a provider problem).
    public init(_ outcome: SessionOutcome, pausedError: String? = nil, keyCommand: String? = nil, source: Source = .model) {
        func text(_ s: String) -> String? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        technical = nil
        problem = nil
        note = nil
        keyCommandFailure = nil
        switch outcome {
        case .done(let summary, let verified):
            kind = .done
            // nil: the result was not checked (no watcher verdict); false: the watcher said no.
            headline = verified == true ? "Done" : verified == nil ? "Done, not checked" : "Done, not confirmed"
            detail = text(summary)
            if verified == nil { note = Self.uncheckedNote }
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
        if kind == .failed, case .keyCommand(let e) = source {
            // The command's own words; the exit status stays for Copy details.
            keyCommandFailure = e
            detail = e.message
            if e.details != e.message { technical = e.details }
            return
        }
        // A provider failure says what happened and what to do; the message stays for Copy.
        if kind == .failed, source == .model, let m = detail, let p = ProviderProblem(message: m) {
            let named = p.forCommandKey(keyCommand != nil)
            problem = named
            technical = m
            detail = named.text(message: m, commandTool: keyCommand.map(KeyCommandTool.name))
        }
    }

    public static let uncheckedNote = "The agent says it finished. The check of the result did not run."

    /// A failure stays on screen until the user closes it or starts another task.
    public var staysUntilClosed: Bool { kind == .failed }

    /// Headline and message, for Copy. A plain-word failure keeps the provider's own
    /// message on the lines after it.
    public var fullText: String {
        let body = [note, detail].compactMap { $0 }.joined(separator: " ")
        let head = body.isEmpty ? headline : "\(headline): \(body)"
        return technical.map { "\(head)\n\nDetails: \($0)" } ?? head
    }

    /// The first line of `fullText`, at most 100 characters, for lists and menus.
    public var oneLine: String {
        let first = fullText.split(whereSeparator: \.isNewline).first.map(String.init) ?? fullText
        return first.count > 100 ? String(first.prefix(99)) + "…" : first
    }
}

/// A place in Settings a result can send the user to.
public enum SettingsPlace: String, Hashable, Sendable {
    case setup, apiKeys
}

/// The pill while a session that stays open waits for the next request
/// (`HUDState.nextRequestLook`).
public struct NextRequestLook: Hashable, Sendable {
    public var title: String
    public var subtitle: String
    /// What to do next, or "Ends in N s" in the last seconds.
    public var hint: String
    /// The hint counts out the last seconds.
    public var endsSoon: Bool

    public init(title: String, subtitle: String, hint: String, endsSoon: Bool) {
        self.title = title
        self.subtitle = subtitle
        self.hint = hint
        self.endsSoon = endsSoon
    }
}

/// The words of the pill while a session waits for the next request.
public enum NextRequestCopy {
    public static let listeningTitle = "Listening"
    public static let sayNext = "Say what's next, or say stop."
    /// The last seconds before the session ends (`NextRequestClock.countdownSeconds`).
    public static func endsIn(_ seconds: Int) -> String { "Ends in \(seconds) s" }
    /// With the microphone off: the command bar goes on with the same session.
    public static func typeNext(_ hotkey: HotkeySpec, available: Bool) -> String {
        available ? "Press \(hotkey.display) to type what's next." : "Choose New Task in the menu bar to type what's next."
    }
    /// The pill's buttons while it waits.
    public static let listenHelp = "Listen, so you can say what's next"
    public static let stopListeningHelp = "Stop listening"
    public static let closeHelp = "Close and end the session"
}

/// "Keep the session open after a task" in Settings (`AppSettings.keepsSessionOpen`).
public enum SessionSettingCopy {
    public static let header = "After a task"
    public static let title = "Keep the session open after a task"
    public static let caption = "The next thing you say or type continues the same session. While the pill shows Listening, the microphone is on: it can also hear other people, or a video playing on this Mac. The session ends when you say \"stop\", close the result, or after the silence below. With the microphone off, it ends when the result goes away."
    public static let silenceTitle = "End after silence of"

    /// "30 seconds", "1 minute", "2 minutes".
    public static func choice(_ seconds: Int) -> String {
        guard seconds % 60 == 0 else { return "\(seconds) seconds" }
        let m = seconds / 60
        return m == 1 ? "1 minute" : "\(m) minutes"
    }
}

/// The app's clock for a session that waits for the next request: the one source of truth
/// for when the wait ends. The app ends the conversation (`Session.endConversation()`) when
/// `isOver`, and restarts the loop's own limit (`Session.restartIdleClock()`) when the wait
/// starts and every `heartbeat` seconds; that limit (`loopIdleMs`) lies past anything this
/// clock can show, so the loop never ends the session while the pill shows time left.
///
/// The limit is the silence limit while the microphone is on, else the time a result shows;
/// turning the microphone on or off starts the new one. The pointer resting on the pill and
/// the command bar being open hold the count (a few seconds are left when it goes on: the
/// result countdown's grace). Speech holds it too, at most `speechHoldLimit` (as the loop
/// waits for an utterance), and an utterance with nothing to act on starts the limit again,
/// as the loop does. Whatever holds it, a wait lasts at most `longestWait`.
public struct NextRequestClock: Hashable, Sendable {
    public enum Hold: Hashable, Sendable { case pointer, commandBar, speech }

    /// What the app sees now.
    public struct Facts: Hashable, Sendable {
        public var listening: Bool
        public var pointerOver: Bool
        public var commandBarOpen: Bool
        public var speaking: Bool

        public init(listening: Bool, pointerOver: Bool = false, commandBarOpen: Bool = false, speaking: Bool = false) {
            self.listening = listening
            self.pointerOver = pointerOver
            self.commandBarOpen = commandBarOpen
            self.speaking = speaking
        }
    }

    /// The last seconds the pill counts out ("Ends in 8 s").
    public static let countdownSeconds = 10
    /// The longest an utterance holds the count: as long as the loop waits for one to end.
    public static let speechHoldLimit = TimeInterval(AgentSettings().maxSpeechWaitMs) / 1000
    /// Left at least when a hold ends near the end.
    public static let graceAfterHold: TimeInterval = 3
    /// How often the app restarts the loop's own limit while the session waits.
    public static let heartbeat: TimeInterval = 5
    /// How far the loop's own limit lies past the longest count.
    public static let loopMarginSeconds = 10

    /// The loop's idle limit for a silence limit of `listeningSeconds`
    /// (`AgentSettings.nextRequestIdleMs`): past the longest count this clock shows.
    public static func loopIdleMs(listeningSeconds: Int) -> Int {
        (max(listeningSeconds, Int(RunResult.hideAfterSeconds)) + loopMarginSeconds) * 1000
    }

    public let listeningLimit: TimeInterval
    public let resultLimit: TimeInterval
    public private(set) var listening: Bool
    /// What holds the count now, and since when.
    public private(set) var holds: [Hold: Date] = [:]
    /// An utterance that held the count for `speechHoldLimit`: it holds it no more until it ends.
    private var speechLapsed = false
    /// The count left at `since` (frozen while held).
    private var left: TimeInterval
    private var since: Date
    private let startedAt: Date

    public init(listeningLimit: TimeInterval, listening: Bool, now: Date, resultLimit: TimeInterval = RunResult.hideAfterSeconds) {
        self.listeningLimit = listeningLimit
        self.resultLimit = resultLimit
        self.listening = listening
        startedAt = now
        since = now
        left = listening ? listeningLimit : resultLimit
    }

    /// The limit in force: the silence limit while listening, else the result's time.
    public var limit: TimeInterval { listening ? listeningLimit : resultLimit }
    /// The longest a wait lasts, whatever holds it.
    public var longestWait: TimeInterval { 2 * max(listeningLimit, resultLimit) }
    public var isHeld: Bool { !holds.isEmpty }

    private func counted(_ now: Date) -> TimeInterval {
        isHeld ? left : max(0, left - now.timeIntervalSince(since))
    }

    /// Seconds until the session ends if nothing changes: the count, or while it is held,
    /// the end of the longest wait.
    public func remaining(now: Date) -> TimeInterval {
        let cap = max(0, longestWait - now.timeIntervalSince(startedAt))
        return isHeld ? cap : min(counted(now), cap)
    }

    public func isOver(now: Date) -> Bool { remaining(now: now) <= 0 }

    /// "Ends in N s": the whole seconds left in the last `countdownSeconds`, while listening.
    public func endsIn(now: Date) -> Int? {
        guard listening else { return nil }
        let r = remaining(now: now)
        guard r > 0, r <= TimeInterval(Self.countdownSeconds) else { return nil }
        return Int(r.rounded(.up))
    }

    /// Moves the clock to `now` with what the app sees.
    public mutating func update(_ facts: Facts, now: Date) {
        if facts.listening != listening {
            listening = facts.listening
            left = limit
            since = now
        }
        if let s = holds[.speech], now.timeIntervalSince(s) >= Self.speechHoldLimit {
            release(.speech, now: now)
            speechLapsed = true
        }
        if !facts.speaking { speechLapsed = false }
        set(.pointer, facts.pointerOver, now: now)
        set(.commandBar, facts.commandBarOpen, now: now)
        set(.speech, facts.speaking && !speechLapsed, now: now)
    }

    private mutating func set(_ hold: Hold, _ on: Bool, now: Date) {
        if on, holds[hold] == nil {
            if !isHeld { left = counted(now) }
            holds[hold] = now
        } else if !on, holds[hold] != nil {
            release(hold, now: now)
        }
    }

    private mutating func release(_ hold: Hold, now: Date) {
        guard holds.removeValue(forKey: hold) != nil else { return }
        // An utterance with nothing to act on: the full limit again, as the loop does.
        if hold == .speech { left = limit }
        guard !isHeld else { return }
        since = now
        if hold != .speech { left = max(left, min(limit, Self.graceAfterHold)) }
    }
}

/// Which results of a session go into recent runs: in a session that stays open, each
/// request's own when it ends in `done` (`requestFinished`); at the end of the session, its
/// result unless that request was recorded already (a failure, a stop, a task without the
/// option). Fold the event into the HUD first.
public struct RunRecorder: Hashable, Sendable {
    public struct Entry: Hashable, Sendable {
        public var task: String
        public var result: RunResult
        public var duration: TimeInterval
        public var finishedAt: Date
    }

    private var recordedRequest = false

    public init() {}

    public mutating func entry(after event: SessionEvent, hud: HUDState, now: Date = Date()) -> Entry? {
        switch event {
        case .requestFinished:
            recordedRequest = true
            return Self.entry(hud, now: now)
        case .requestStarted:
            recordedRequest = false
            return nil
        case .finished:
            defer { recordedRequest = false }
            return recordedRequest ? nil : Self.entry(hud, now: now)
        default:
            return nil
        }
    }

    private static func entry(_ hud: HUDState, now: Date) -> Entry? {
        hud.result.map { Entry(task: hud.task, result: $0, duration: hud.elapsed(now: now), finishedAt: hud.finishedAt ?? now) }
    }
}

/// The microphone is never on with nothing on screen: the pill or the command bar shows
/// that it listens. The app checks it after every change to either and to the microphone.
public enum MicrophoneRule {
    public static func mayListen(pillShown: Bool, commandBarOpen: Bool) -> Bool { pillShown || commandBarOpen }

    /// The microphone is on and nothing on screen says so: turn it off.
    public static func mustStop(listening: Bool, pillShown: Bool, commandBarOpen: Bool) -> Bool {
        listening && !mayListen(pillShown: pillShown, commandBarOpen: commandBarOpen)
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
