import AppKit
import Observation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandRuntime

/// The app's state: settings, keys, the current session and what the HUD shows.
/// Logic lives in SecondHandRuntime (`AppSettings`, `ReadinessBanner`, `HUDState`,
/// `CommandBarLogic`); this class wires it to AppKit and the Keychain.
@MainActor
@Observable
final class AppModel {
    enum CheckStatus: Equatable {
        case idle
        case running
        case done(grade: ReadinessGrade, summary: String)
        case failed(String)
    }

    private(set) var settings: AppSettings
    let catalog: ModelCatalog
    /// Set when the user's catalog override file is malformed (the bundled one is used).
    let catalogError: String?
    private(set) var storedKeys: Set<ProviderKind> = []
    private(set) var hud = HUDState()
    private(set) var check: CheckStatus = .idle
    /// "Run anyway" for a grade F setup; reset after each run.
    var runAnyway = false
    let permissions = PermissionsModel()

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let keychain = KeychainStore()
    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    /// Called when the hotkey setting changes (the app re-registers it).
    @ObservationIgnored var onHotkeyChange: ((HotkeySpec) -> Void)?
    /// Called when a run starts or ends (the app shows or hides the HUD).
    @ObservationIgnored var onHUDVisibility: ((Bool) -> Void)?
    /// Called after the user answers a HUD prompt, so the HUD gives keyboard focus back
    /// (the agent's typing must never land in our own panel).
    @ObservationIgnored var onPromptAnswered: (() -> Void)?

    init(store: any SettingsStore = UserDefaultsSettingsStore()) {
        self.store = store
        settings = store.load()
        var loadError: String?
        do {
            catalog = try RuntimeCatalog.load()
        } catch {
            loadError = "Your model catalog file could not be read (\(error.localizedDescription)); using the built-in catalog."
            catalog = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
        }
        catalogError = loadError
        refreshKeys()
    }

    // MARK: Settings

    func update(_ change: (inout AppSettings) -> Void) {
        var s = settings
        change(&s)
        guard s != settings else { return }
        let hotkeyChanged = s.hotkey != settings.hotkey
        settings = s
        store.save(s)
        if hotkeyChanged { onHotkeyChange?(s.hotkey) }
        if case .done = check { check = .idle }
    }

    var setup: ModelSetup { settings.setup(catalog: catalog) }
    var preset: CatalogPreset? { settings.preset(catalog: catalog) }
    var readiness: SetupReadiness { settings.readiness(catalog: catalog) }
    var banner: ReadinessBanner {
        let s = setup
        return ReadinessBanner(readiness, catalog: catalog, measuredAt: settings.measured(for: s)?.measuredAt)
    }
    var missingKeys: [ProviderKind] {
        settings.providersNeedingKeys(catalog: catalog).filter { !storedKeys.contains($0) && !hasEnvironmentKey($0) }
    }
    var usesCompatibleProvider: Bool { setup.distinctChoices.contains { $0.provider == .openAICompatible } }

    var setupName: String {
        let name = preset?.name ?? "Custom"
        return settings.roleOverrides.isEmpty ? name : "\(name) (custom)"
    }

    // MARK: Keys (Keychain only)

    func refreshKeys() {
        var s: Set<ProviderKind> = []
        for p in ProviderKind.allCases where ((try? keychain.get(account: p.keychainAccount)) ?? nil)?.isEmpty == false {
            s.insert(p)
        }
        storedKeys = s
    }

    func hasEnvironmentKey(_ p: ProviderKind) -> Bool {
        !(ProcessInfo.processInfo.environment[p.environmentVariable] ?? "").isEmpty
    }

    @discardableResult
    func saveKey(_ key: String, for p: ProviderKind) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try keychain.set(trimmed, account: p.keychainAccount)
            refreshKeys()
            return true
        } catch {
            Log.app.error("Keychain save failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func removeKey(for p: ProviderKind) {
        try? keychain.delete(account: p.keychainAccount)
        refreshKeys()
    }

    // MARK: Running

    var isRunning: Bool { hud.isActive }

    func canRun(_ task: String) -> Bool {
        CommandBarLogic.canRun(task: task, isRunning: isRunning, banner: banner, runAnyway: runAnyway, missingKeys: missingKeys)
    }

    var runHint: String? {
        if let e = catalogError { return e }
        return CommandBarLogic.hint(banner: banner, runAnyway: runAnyway, missingKeys: missingKeys)
    }

    /// Starts a task on the real screen. Only the user starts runs (command bar,
    /// onboarding test); nothing in the app starts one on its own.
    func start(_ task: String) {
        guard canRun(task) else { return }
        hideTask?.cancel()
        let config = settings.liveConfiguration(catalog: catalog,
                                                keys: ChainedKeyResolver([EnvironmentKeyResolver(), KeychainKeyResolver()]))
        let s = Session(setup: setup, catalog: catalog, environment: LiveEnvironment(configuration: config),
                        options: SessionOptions(measured: settings.measured(for: setup)))
        session = s
        hud = HUDState()
        onHUDVisibility?(true)
        let anyway = runAnyway
        runAnyway = false
        Task { [weak self] in
            for await e in s.events {
                self?.apply(e)
            }
        }
        Task { _ = await s.run(task: task, runAnyway: anyway) }
    }

    private func apply(_ e: SessionEvent) {
        hud.apply(e)
        if case .finished(let outcome) = e {
            session = nil
            Log.app.info("Run finished: \(outcome.summary, privacy: .public)")
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                self?.dismissHUD()
            }
        }
    }

    func dismissHUD() {
        guard !hud.isActive else { return }
        hideTask?.cancel()
        hud = HUDState()
        onHUDVisibility?(false)
    }

    func stop() { Task { await session?.stop() } }
    func pause() { Task { await session?.pause() } }
    func resume() { Task { await session?.resume() } }
    func confirm(_ approved: Bool) {
        onPromptAnswered?()
        Task { await session?.confirm(approved) }
    }

    func answer(_ text: String) {
        onPromptAnswered?()
        Task { await session?.answer(text) }
    }

    // MARK: Readiness check

    /// Runs the synthetic readiness probes against the actor model (one short call per
    /// probe, drawn offscreen; the real screen is never touched).
    func runCheck() {
        guard check != .running else { return }
        let setup = self.setup
        let cfg = settings.liveConfiguration(catalog: catalog,
                                             keys: ChainedKeyResolver([EnvironmentKeyResolver(), KeychainKeyResolver()]))
        let checker = SetupChecker(catalog: catalog, factory: cfg.sessionFactory)
        check = .running
        Task {
            do {
                let report = try await checker.run(setup)
                update { $0.record(report.result) }
                let r = report.result
                let summary = String(format: "First action after %.1f s, %d of %d clicks on target",
                                     r.frameToFirstCommandP50Ms / 1000, r.groundingHits, r.groundingTargets)
                    + (r.basicFailures.isEmpty ? "" : ". Problems: \(r.basicFailures.joined(separator: ", "))")
                check = .done(grade: report.readiness.grade, summary: summary)
            } catch {
                check = .failed(String(describing: error))
            }
        }
    }
}
