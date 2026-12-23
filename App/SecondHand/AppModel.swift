import AppKit
import Observation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandRuntime
import SecondHandVoice

/// The Keychain service the app keeps its keys under. A Debug build takes another one
/// from `--keychain-service <name>`, so a walk-through never touches the owner's saved
/// keys. Release builds have no such argument.
enum AppKeychain {
    static let service: String = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--keychain-service"), i + 1 < args.count,
           !args[i + 1].trimmingCharacters(in: .whitespaces).isEmpty {
            return args[i + 1]
        }
        #endif
        // The bundle id's own service: a QA copy never reads the real app's saved keys.
        return AppIdentity.keychainService(bundleID: Bundle.main.bundleIdentifier)
    }()
}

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

    /// The key command's Test button. Never holds the key: only its length. Each result
    /// carries the command text it ran, so a result never shows under an edited command.
    enum KeyTestStatus: Equatable {
        case idle
        case running(command: String)
        case passed(command: String, characters: Int)
        /// The plain words, and what Copy details puts on the clipboard (with the exit status).
        case failed(command: String, message: String, details: String)

        /// The command text the test ran, nil when none ran.
        var command: String? {
            switch self {
            case .idle: nil
            case .running(let c), .passed(let c, _), .failed(let c, _, _): c
            }
        }

        var isRunning: Bool { if case .running = self { true } else { false } }
    }

    private(set) var settings: AppSettings
    let catalog: ModelCatalog
    /// Set when the user's catalog override file is malformed (the bundled one is used).
    let catalogError: String?
    /// The setup graded once per change to it, not on every view read.
    private(set) var snapshot: SetupSnapshot
    /// The preset picker's rows, each graded as Settings grades it once chosen (its own
    /// address, its measured check: `AppSettings.readiness(of:)`).
    private(set) var presetOptions: [PresetOption]
    /// Providers with a saved key this setup can use: the OpenAI-compatible one only when a
    /// key is saved for exactly its server (`ServerBinding`) and may be sent there.
    private(set) var storedKeys: Set<ProviderKind> = []
    /// Which keys are saved, by name only (`SavedKeyIndex`): read off the main thread
    /// when a screen that shows keys first opens, never at launch, never a secret.
    private(set) var keyIndex = SavedKeyIndex.empty
    @ObservationIgnored private var keyIndexRequested = false
    /// The names-only list has been read once: until then the menu says "Checking…".
    private(set) var keysLoaded = false
    /// Providers this setup needs a key for that has none in the Keychain or the environment.
    private(set) var missingKeys: [ProviderKind] = []
    private(set) var hud = HUDState()
    private(set) var check: CheckStatus = .idle
    /// "Run anyway" for a grade F setup; reset after each run.
    var runAnyway = false
    let permissions: PermissionCenter
    /// The command bar's text. Voice fills it while the user talks.
    var commandText = ""
    /// The microphone and the live caption (command bar).
    private(set) var voice = VoiceCaption()
    /// Whether voice can run here (nil until checked).
    private(set) var voiceAvailability: VoiceAvailability?
    /// The last runs of this app session. In memory only: task text never goes to disk.
    private(set) var recent = RecentRuns()
    /// False when the system refused the shortcut (another app or macOS owns it).
    private(set) var hotkeyAvailable = true
    /// Bumped each time the command bar opens: the bar's view is built once, and resets
    /// its focus and popovers on this.
    private(set) var commandBarOpenCount = 0
    /// Allow works: half a second after a confirmation appears, and not again after an
    /// answer until the next prompt (`ConfirmationGate`). Deny always works.
    private(set) var allowArmed = false
    private(set) var keyTest: KeyTestStatus = .idle
    /// The key command field as against the saved command (`KeySourceEditor` reports it):
    /// while the text is not saved, "Check this setup" and the guide's Continue wait.
    private(set) var keyCommandDraft: KeyCommandDraft = .none

    @ObservationIgnored private let store: any SettingsStore
    /// Only `SavedKeyReader` (a run or a check) reads a secret from it, off the main thread.
    @ObservationIgnored private let keychain: any SecretStore = KeychainStore(service: AppKeychain.service)
    /// Providers with a key in the environment (read once: it does not change while the app runs).
    /// Never the OpenAI-compatible one: in the app that key belongs to one server.
    @ObservationIgnored private let environmentKeys: Set<ProviderKind>
    /// The environment the app reads keys from, without SH_OPENAI_COMPAT_API_KEY.
    @ObservationIgnored private let keyEnvironment: [String: String]
    @ObservationIgnored private var session: Session?
    /// Where the running session's key command records a failure.
    @ObservationIgnored private var sessionKeyFailure: KeyCommandFailureBox?
    /// A session built ahead while the user talks, so a plan can start early.
    @ObservationIgnored private var warmSession: Session?
    @ObservationIgnored private var warmKeyFailure: KeyCommandFailureBox?
    @ObservationIgnored private var voiceSource: LiveVoiceSource?
    @ObservationIgnored private var voiceController: VoiceController?
    @ObservationIgnored private var commandBarOpen = false
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    /// Up and Down in the command bar.
    @ObservationIgnored private var historyCursor = TaskHistoryCursor()
    @ObservationIgnored private var confirmationGate = ConfirmationGate()
    /// The key command's resolver, kept across tasks for its 5-minute cache.
    @ObservationIgnored private let keyCommandSlot = KeyCommandSlot()
    @ObservationIgnored private var armTask: Task<Void, Never>?
    /// Called when the hotkey setting changes (the app re-registers it).
    @ObservationIgnored var onHotkeyChange: ((HotkeySpec) -> Void)?
    /// Called when a run starts or ends (the app shows or hides the HUD).
    @ObservationIgnored var onHUDVisibility: ((Bool) -> Void)?
    /// Called after the user answers a HUD prompt or presses Pause or Resume, so the HUD
    /// gives keyboard focus back (the agent's typing must never land in our own panel).
    @ObservationIgnored var onPromptAnswered: (() -> Void)?
    /// Called when a prompt is answered: the pill keeps taking the mouse a moment, so the
    /// second click of a double-click never lands on the app under it.
    @ObservationIgnored var onAnswerHold: (() -> Void)?
    /// Called when a task starts (the app hides the command bar).
    @ObservationIgnored var onTaskStarted: (() -> Void)?
    /// Opens the Settings window (the app shows it).
    @ObservationIgnored var onOpenSettings: (() -> Void)?
    /// The tab Settings should show, set by a result's "Open Settings"; the window reads it.
    private(set) var settingsTabRequest: SettingsTab?
    private(set) var settingsTabRequestCount = 0
    /// True while the pointer is over the HUD pill (a shown result does not hide then).
    @ObservationIgnored var isPointerOverHUD: (() -> Bool)?
    /// Called when the HUD's mode changes (the pill decides whether it takes the mouse).
    @ObservationIgnored var onHUDModeChange: ((HUDState.Mode) -> Void)?

    // A session that stays open after a task (`AppSettings.keepsSessionOpen`).

    /// The clock that ends the wait for the next request (`NextRequestClock`), its tick, and
    /// when the loop's own limit was last restarted.
    @ObservationIgnored private var waitClock: NextRequestClock?
    @ObservationIgnored private var waitTask: Task<Void, Never>?
    @ObservationIgnored private var lastHeartbeat = Date.distantPast
    /// "Ends in N s" in the last seconds of the wait, nil otherwise.
    private(set) var nextRequestEndsIn: Int?
    /// The silence limit the running session started with.
    @ObservationIgnored private var sessionSilenceLimit = TimeInterval(AppSettings().silenceLimitSeconds)
    /// Which of the session's results go into recent runs: each request's own.
    @ObservationIgnored private var recorder = RunRecorder()
    /// The pill's panel is on screen (`onHUDVisibility`).
    @ObservationIgnored private var pillShown = false
    /// The conversation was ended from the wait and the pill hidden at once, before the
    /// session's end arrived.
    @ObservationIgnored private var pillHiddenEarly = false
    /// A task typed while the session was ending: it starts once the session has ended.
    @ObservationIgnored private var pendingTask: String?

    /// Fixed state for `--render-screens`: the model then touches no Keychain, starts no
    /// voice and makes no permission calls.
    struct Preview {
        var catalog: ModelCatalog
        /// `.openAICompatible`: a key saved for the setup's own server.
        var storedKeys: Set<ProviderKind> = []
        /// Other servers with an OpenAI-compatible key saved.
        var otherSavedServers: Set<ServerBinding> = []
        /// The one key an earlier version saved for every server is still there.
        var oldUnboundKey = false
        var voiceAvailability: VoiceAvailability? = .ready
        var permissions: PermissionCenter
        /// False: the saved keys' names are still being read (the menu says "Checking…").
        var keysLoaded = true
    }

    /// True in `--render-screens` mode.
    @ObservationIgnored let isPreview: Bool
    /// `--render-screens`: the time the pill's clock reads, so every render shows the same.
    @ObservationIgnored private(set) var previewNow: Date?
    /// `--render-screens`: "Key from a command" chosen with the field still empty.
    @ObservationIgnored private(set) var previewEmptyKeyCommand = false
    /// `--render-screens`: text typed in the command field and not saved yet.
    @ObservationIgnored private(set) var previewUnsavedKeyCommand: String?
    /// `--render-screens`: text committed in the server address field (refused if not valid).
    @ObservationIgnored private(set) var previewAddressDraft: String?

    init(store: any SettingsStore = UserDefaultsSettingsStore(), preview: Preview? = nil) {
        self.store = store
        isPreview = preview != nil
        var loaded = store.load()
        settings = loaded
        var loadError: String?
        let catalog: ModelCatalog
        if let preview {
            catalog = preview.catalog
        } else {
            do {
                // This copy's own folder (a QA copy reads its own override file, not the real app's).
                catalog = try RuntimeCatalog.load(overrideURL: AppIdentity.supportFolder(bundleID: Bundle.main.bundleIdentifier)
                    .appending(path: "model-catalog.json"))
            } catch {
                loadError = "Your model catalog file could not be read (\(error.localizedDescription)); using the built-in catalog."
                catalog = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
            }
        }
        self.catalog = catalog
        catalogError = loadError
        // An earlier version's one global address, once: it becomes the selected setup's
        // own and the old key's recorded server (settings only, no Keychain).
        if loaded.migrateLegacyAddress(catalog: catalog) {
            if preview == nil { store.save(loaded) }
            settings = loaded
        }
        snapshot = SetupSnapshot(settings: loaded, catalog: catalog)
        presetOptions = SetupPicker.presets(catalog, settings: loaded)
        permissions = preview?.permissions ?? PermissionCenter(system: SystemPermissions(), asked: UserDefaultsAskedStore(),
                                                               build: RunningBuildIdentity(), bundleID: Bundle.main.bundleIdentifier)
        if let preview {
            environmentKeys = []
            keyEnvironment = [:]
            var servers = preview.otherSavedServers
            if preview.storedKeys.contains(.openAICompatible), let b = snapshot.keyServer?.binding { servers.insert(b) }
            keyIndex = SavedKeyIndex(providers: preview.storedKeys.subtracting([.openAICompatible]), servers: servers,
                                     hasOldCompatibleKey: preview.oldUnboundKey)
            voiceAvailability = preview.voiceAvailability
            keysLoaded = preview.keysLoaded
            updateStoredKeys()
        } else {
            var env = ProcessInfo.processInfo.environment
            env[ProviderKind.openAICompatible.environmentVariable] = nil
            keyEnvironment = env
            environmentKeys = Set(ProviderKind.allCases.filter { !(env[$0.environmentVariable] ?? "").isEmpty })
            // No Keychain here: the first window never waits on it. Which keys are saved is
            // read (names only) when a screen that shows keys opens (`refreshKeys`); the
            // old OpenAI-compatible key moves when its server's key is first needed.
            setUpVoice()
        }
    }

    /// Sets what a screen shows, for `--render-screens` only.
    func loadPreview(hud: HUDState = HUDState(), recent: RecentRuns = RecentRuns(), commandText: String = "",
                     hotkeyAvailable: Bool = true, allowArmed: Bool = true, keyTest: KeyTestStatus = .idle,
                     emptyKeyCommand: Bool = false, unsavedKeyCommand: String? = nil, check: CheckStatus = .idle,
                     addressDraft: String? = nil, voice: VoiceCaption? = nil, nextRequestEndsIn: Int? = nil) {
        guard isPreview else { return }
        if let voice { self.voice = voice }
        self.nextRequestEndsIn = nextRequestEndsIn
        self.check = check
        previewAddressDraft = addressDraft
        self.hud = hud
        self.recent = recent
        self.commandText = commandText
        self.hotkeyAvailable = hotkeyAvailable
        self.allowArmed = allowArmed
        self.keyTest = keyTest
        previewEmptyKeyCommand = emptyKeyCommand
        previewUnsavedKeyCommand = unsavedKeyCommand
        if let started = hud.startedAt { previewNow = started.addingTimeInterval(14) }
    }

    // MARK: Settings

    func update(_ change: (inout AppSettings) -> Void) {
        var s = settings
        change(&s)
        guard s != settings else { return }
        let previous = settings
        let hotkeyChanged = s.hotkey != settings.hotkey
        let voiceChanged = s.voice != settings.voice
        var old = settings
        old.voice = s.voice
        settings = s
        if SetupSnapshot.isAffected(from: previous, to: s) {
            snapshot = SetupSnapshot(settings: s, catalog: catalog)
            presetOptions = SetupPicker.presets(catalog, settings: s) // an address or a check changes a grade
            updateStoredKeys() // another server has its own key, or none
        }
        if s != old { discardWarmSession() } // it was built with the old model, keys or blocked apps
        if s.presetID != previous.presetID { addressDraftProblem = nil } // that field text was another setup's
        store.save(s)
        if hotkeyChanged { onHotkeyChange?(s.hotkey) }
        if voiceChanged { applyVoiceSettings() }
        if case .done = check { check = .idle }
        // Turned off while a session waits for the next request: that session ends now.
        if previous.keepsSessionOpen, !s.keepsSessionOpen { endConversation() }
    }

    /// The result of registering the shortcut.
    func noteHotkeyRegistered(_ ok: Bool) {
        if hotkeyAvailable != ok { hotkeyAvailable = ok }
    }

    /// Registers the shortcut again (the recorder releases it while it listens).
    func reregisterHotkey() { onHotkeyChange?(settings.hotkey) }

    var setup: ModelSetup { snapshot.setup }
    var preset: CatalogPreset? { snapshot.preset }
    var readiness: SetupReadiness { snapshot.readiness }
    /// The setup's readiness. It follows the saved key source: a key that is missing, a
    /// command typed and not saved, an empty command, or a saved command whose latest
    /// test failed reads "Needs a key", as the menu does, with its own line.
    var banner: ReadinessBanner {
        var b = snapshot.banner
        b.applyKeyState(missingKeys: keysLoaded ? missingKeys : [], draft: keyCommandDraft, commandFailed: keyCommandFailed,
                        server: keyServer?.binding)
        // The field holds an address that was not saved: the card says so, not the saved one's state.
        if let problem = addressDraftProblem { b.markCannotRun(problem, shown: ReadinessBanner.fixAddressLine) }
        // The saved keys' names are still being read: "Checking…", as the menu says, not "Ready".
        if !keysLoaded { b.markKeysUnknown() }
        return b
    }

    /// The address caption says "A server on this Mac needs no key." (the default address
    /// on this Mac), so the key field does not say it again.
    var addressCaptionSaysNoKey: Bool {
        savedServerAddress == nil && preset?.baseURL == nil && keyServer?.kind == .thisMac
    }
    var providersNeedingKeys: [ProviderKind] { snapshot.providersNeedingKeys }
    var usesCompatibleProvider: Bool { snapshot.usesCompatibleProvider }
    var setupName: String { snapshot.name }
    /// The preset row shown as selected (the saved one, or the one really used).
    var selectedPresetID: String? { snapshot.preset?.id }
    /// The Settings card for the chosen preset.
    var presetDetail: PresetDetail? { snapshot.presetDetail }
    /// The model that sees the screen and acts, in the chosen setup.
    var actorName: String { snapshot.actorName }
    /// The chosen setup talks to an OpenAI-compatible server (its URL is needed).
    var needsServerURL: Bool { snapshot.needsServerURL }
    /// "Screen is sent to Anthropic while a task runs" or "Screen stays on this Mac".
    var screenLine: String { snapshot.screenLine }
    /// The OpenAI-compatible server the setup talks to, and where its address comes from.
    var server: ServerAddress? { snapshot.server }
    /// The setup's server address is not valid, or it is plain http elsewhere: no run starts.
    var serverProblem: String? { snapshot.setupProblem ?? snapshot.serverProblem }
    /// The saved setup is not in the catalog: the person chooses one (nothing falls back).
    var setupProblem: String? { snapshot.setupProblem }

    /// The menu's first line and where it leads (`MenuSetupState`).
    var menuState: MenuSetupState {
        MenuSetupState(missingPermissions: missingRunPermissions, restartNeeded: restartNeededForRun, missingKeys: missingKeys,
                       cannotRun: snapshot.serverProblem, unknownSetup: snapshot.unknownSetup, keysKnown: keysLoaded)
    }
    /// The OpenAI-compatible server keys are saved for and shown with, even when the setup
    /// does not use that provider (the API Keys tab).
    var keyServer: ServerAddress? { snapshot.keyServer }
    /// The key command in force for the setup's server, if the user chose one.
    var activeKeyCommand: (command: String, server: ServerBinding)? { settings.activeKeyCommand(catalog: catalog) }

    /// The selected setup's id (the preset the address map is keyed by).
    private var selectedSetupID: String { snapshot.preset?.id ?? settings.presetID }

    /// The address the person saved for the selected setup, nil when it uses its default.
    var savedServerAddress: String? { settings.savedAddress(for: selectedSetupID) }

    /// The address the selected setup uses when none is saved: its catalog address, else
    /// the built-in default on this Mac.
    var defaultServerAddress: String { snapshot.preset?.baseURL ?? RuntimeCatalog.localBaseURL.absoluteString }

    /// Saves the selected setup's server address (no other setup's). Nil when saved; the
    /// reason when it is not a valid address: nothing is saved then, and the field holds
    /// text that is not the setup's address (`addressDraftProblem`) until it is fixed.
    @discardableResult
    func setServerAddress(_ text: String) -> String? {
        switch ServerAddress.parse(text, source: .settings) {
        case .success(let s):
            let id = selectedSetupID
            let value = s.url.absoluteString == defaultServerAddress ? nil : s.url.absoluteString
            addressDraftProblem = nil
            update { $0.setSavedAddress(value, for: id) }
            return nil
        case .failure(let e):
            addressDraftProblem = e.notSavedMessage
            return e.notSavedMessage
        }
    }

    /// The address field holds text that was committed and is not a valid address (it was
    /// not saved). Until it is fixed, reset or the field reloads, the Readiness card says the
    /// setup cannot run and Check is off: the field does not show what the setup uses.
    private(set) var addressDraftProblem: String?

    /// The field's text is a valid address again, or the field reloaded (`ServerAddressField`).
    func clearAddressDraft() {
        if addressDraftProblem != nil { addressDraftProblem = nil }
    }

    /// "Reset to the default address": the selected setup goes back to its default.
    func resetServerAddress() {
        let id = selectedSetupID
        addressDraftProblem = nil
        update { $0.setSavedAddress(nil, for: id) }
    }

    /// Saves "Key from a command" for `server` (nil or blank: "Saved key"). Only the Save
    /// button and the "Saved key" choice call this: typing in the field saves nothing.
    func setKeyCommand(_ command: String?, for server: ServerBinding) {
        guard !isRunning else { return }
        update { $0.setKeyCommand(command, for: server) }
    }

    /// The saved key command failed its last test: the guide's Continue waits until it is
    /// changed and passes, or "Saved key" is chosen.
    var keyCommandFailed: Bool {
        guard case .failed(let c, _, _) = keyTest, let saved = activeKeyCommand?.command else { return false }
        return c.trimmingCharacters(in: .whitespacesAndNewlines) == saved
    }

    /// The key command field changed (`KeySourceEditor`).
    func noteKeyCommandDraft(_ d: KeyCommandDraft) {
        if keyCommandDraft != d { keyCommandDraft = d }
    }

    /// Test command: runs `command` (the text in the field, saved or not) now, off the
    /// main thread, and says whether it printed a key. The key itself is never shown or
    /// copied, and the server is not contacted. One test at a time.
    func testKeyCommand(_ command: String, for server: ServerBinding) {
        let c = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isPreview, !keyTest.isRunning, !c.isEmpty, server.mayCarryKey else { return }
        keyTest = .running(command: c)
        let resolver = CommandKeyResolver(command: c, server: server)
        Task { [weak self] in
            do throws(CommandKeyError) {
                let key = try await resolver.fetch(fresh: true)
                self?.keyTest = .passed(command: c, characters: key.count)
            } catch {
                self?.keyTest = .failed(command: c, message: error.message, details: error.details)
            }
            self?.keyTestFinishedAt = Date()
        }
    }

    /// The resolver for the active key command (none in `--render-screens`).
    private func commandResolver() -> CommandKeyResolver? {
        guard !isPreview else { return nil }
        let active = activeKeyCommand
        return keyCommandSlot.resolver(command: active?.command, server: active?.server)
    }

    /// Keys for a run or a check: the active command's for the OpenAI-compatible
    /// provider, the environment's or the Keychain's for the others. The run's
    /// configuration asks for the OpenAI-compatible key under its server's own account
    /// (`ServerBoundKeys`), so no other server's key is ever read.
    private func keyResolver() -> any APIKeyResolver {
        AppKeyResolver(command: commandResolver(),
                       others: ChainedKeyResolver([EnvironmentKeyResolver(environment: keyEnvironment), savedKeys()]))
    }

    /// The saved keys a run or a check may read: only those the index says are saved, so
    /// a setup that needs none never touches the Keychain (`SavedKeyReader`).
    private func savedKeys() -> SavedKeyReader {
        SavedKeyReader(store: keychain, index: keyIndex, recordedServer: settings.recordedOldKeyServer)
    }

    /// The display a run captures: the command bar and the HUD open there.
    var capturedDisplayID: CGDirectDisplayID {
        CapturedDisplay.id(for: settings.liveConfiguration(catalog: catalog))
    }

    // MARK: Keys (Keychain only)

    /// Reads which keys are saved, by name only, off the main thread (no secret, so
    /// macOS never asks). Called when a screen that shows keys opens: the command bar,
    /// Settings, the welcome guide.
    func refreshKeys() {
        guard !isPreview else { return }
        keyIndexRequested = true
        let store = keychain
        Task { [weak self] in
            let index = await Task.detached(priority: .userInitiated) { SavedKeyIndex.load(store) }.value
            guard let self else { return }
            if index != self.keyIndex { self.keyIndex = index }
            if !self.keysLoaded { self.keysLoaded = true }
            self.updateStoredKeys()
        }
    }

    /// `refreshKeys` the first time only.
    func loadKeysIfNeeded() {
        if !keyIndexRequested { refreshKeys() }
    }

    func hasEnvironmentKey(_ p: ProviderKind) -> Bool { environmentKeys.contains(p) }

    /// The server the one old OpenAI-compatible key belongs to: the one recorded at the
    /// settings migration (`AppSettings.oldKeyServer`), never the address set since.
    private var oldKeyServer: ServerBinding? { settings.recordedOldKeyServer }

    /// The old key is tied to no server: the API Keys tab asks which one, or removes it.
    var oldKeyNeedsServer: Bool { keyIndex.hasOldCompatibleKey && oldKeyServer == nil }
    /// Why the server chosen for the old key cannot take it.
    private(set) var oldKeyMoveProblem: String?

    /// Moves the old key to the server the person chose (off the main thread: reading it
    /// may make macOS ask, since an older build saved it).
    func moveOldKey(to address: String) {
        guard !isPreview else { return }
        let store = keychain
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { CompatibleKeyMigration.move(store: store, to: address) }.value
            guard let self else { return }
            switch result {
            case .success(.moved), .success(.nothingToMove): self.oldKeyMoveProblem = nil
            case .failure(let e): self.oldKeyMoveProblem = e.message
            }
            self.refreshKeys()
        }
    }

    /// Removes the old key without reading it.
    func removeOldKey() {
        guard !isPreview else { return }
        oldKeyMoveProblem = nil
        changeKeys { try $0.delete(account: CompatibleKeyMigration.oldAccount) }
    }

    /// Why a key cannot be saved for `p` here, nil when it can: an address whose host
    /// cannot be stored and found again (`ServerBinding.roundTrips`).
    func keySaveProblem(for p: ProviderKind) -> String? {
        guard p == .openAICompatible, let b = keyServer?.binding, !b.roundTrips else { return nil }
        return ServerKeyText.cannotHoldKey
    }

    /// The servers with an OpenAI-compatible key saved, the old key counted for its
    /// server (names only, never the keys).
    var savedCompatibleServers: Set<ServerBinding> { keyIndex.servers(oldKeyServer: oldKeyServer) }

    /// The Keychain account a key for `p` is saved under: the OpenAI-compatible one under
    /// its server's (nil when the address is not valid, or a key cannot go there).
    private func account(for p: ProviderKind) -> String? {
        guard p == .openAICompatible else { return p.keychainAccount }
        guard let b = keyServer?.binding, b.mayCarryKey else { return nil }
        return b.keychainAccount
    }

    /// Which saved keys `settings` can use: every provider's own, and the
    /// OpenAI-compatible one only for exactly its server.
    private func usableStoredKeys(for settings: AppSettings) -> Set<ProviderKind> {
        var s = keyIndex.providers
        if case .success(let server) = settings.compatibleServer(catalog: catalog), let b = server.binding, b.mayCarryKey,
           savedCompatibleServers.contains(b) {
            s.insert(.openAICompatible)
        }
        return s
    }

    /// Which saved keys the setup can use, then what is missing (no Keychain read).
    private func updateStoredKeys() {
        let usable = usableStoredKeys(for: settings)
        if usable != storedKeys { storedKeys = usable }
        let m = KeyStatus.missing(needed: snapshot.providersNeedingKeys, stored: storedKeys, environment: environmentKeys,
                                  fromCommand: activeKeyCommand == nil ? [] : [.openAICompatible])
        if m != missingKeys { missingKeys = m }
    }

    /// Writes or deletes off the main thread (macOS may ask about an item an older build
    /// saved), then reads the names again.
    private func changeKeys(_ change: @escaping @Sendable (any SecretStore) throws -> Void) {
        let store = keychain
        Task { [weak self] in
            let failed = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try change(store)
                    return nil
                } catch {
                    return String(describing: error)
                }
            }.value
            if let failed { Log.app.error("Keychain change failed: \(failed, privacy: .public)") }
            self?.refreshKeys()
        }
    }

    /// Saves a key (the write happens off the main thread). False when there is nothing
    /// to save or nowhere to save it. A key for the server the old key belonged to
    /// replaces that old key.
    @discardableResult
    func saveKey(_ key: String, for p: ProviderKind) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isPreview, keySaveProblem(for: p) == nil, let account = account(for: p) else { return false }
        let replacesOld = p == .openAICompatible && keyIndex.hasOldCompatibleKey && keyServer?.binding == oldKeyServer
        // Shown as saved at once; the names are read again after the write.
        if p == .openAICompatible, let b = keyServer?.binding { keyIndex.servers.insert(b) } else { keyIndex.providers.insert(p) }
        updateStoredKeys()
        changeKeys { store in
            try store.set(trimmed, account: account)
            if replacesOld { try store.delete(account: CompatibleKeyMigration.oldAccount) }
        }
        return true
    }

    func removeKey(for p: ProviderKind) {
        guard !isPreview, let account = account(for: p) else { return }
        let removesOld = p == .openAICompatible && keyIndex.hasOldCompatibleKey && keyServer?.binding == oldKeyServer
        changeKeys { store in
            try store.delete(account: account)
            if removesOld { try store.delete(account: CompatibleKeyMigration.oldAccount) }
        }
    }

    /// Removes an OpenAI-compatible key saved for another server, by its raw account name
    /// (the API Keys tab's list), so one whose name cannot be read is removable too.
    func removeSavedAccount(_ a: SavedCompatibleAccount) {
        guard !isPreview else { return }
        let removesOld = keyIndex.hasOldCompatibleKey && a.server != nil && a.server == oldKeyServer
        changeKeys { store in
            try store.delete(account: a.account)
            if removesOld { try store.delete(account: CompatibleKeyMigration.oldAccount) }
        }
    }

    /// OpenAI-compatible keys saved for servers other than the current one, by raw name.
    var otherSavedAccounts: [SavedCompatibleAccount] {
        var list = keyIndex.compatibleAccounts.filter { $0.server == nil || $0.server != keyServer?.binding }
        if let b = oldKeyServer, keyIndex.hasOldCompatibleKey, b != keyServer?.binding, !keyIndex.servers.contains(b) {
            list.append(SavedCompatibleAccount(account: b.keychainAccount)) // the old key, shown at its server
        }
        return list.sorted { $0.name < $1.name }
    }

    // MARK: Running

    var isRunning: Bool { hud.isActive }

    /// A session that stays open after a task waits for the next request: what is said or
    /// typed next goes on in it (`HUDState.waitsForNextRequest`).
    var waitsForNextRequest: Bool { hud.waitsForNextRequest }
    /// It waits with the microphone on: the pill and the menu say "Listening".
    var listensForNextRequest: Bool { hud.waitsForNextRequest && voice.isListening }

    func canRun(_ task: String) -> Bool {
        serverProblem == nil
            && CommandBarLogic.canRun(task: task, isRunning: isRunning, banner: banner, runAnyway: runAnyway, missingKeys: missingKeys)
    }

    var runHint: String? {
        if let e = catalogError { return e }
        if let p = serverProblem { return ServerKeyText.runRefusal(p, address: server?.url.absoluteString) } // the address and the fix
        return CommandBarLogic.hint(banner: banner, runAnyway: runAnyway, missingKeys: missingKeys, server: keyServer?.binding)
    }

    /// Permissions a run needs that are missing, as of the last check (the command bar
    /// or the menu opening, the app becoming active, a poll, or a press of Run).
    var missingRunPermissions: [RunPermission] { permissions.missingForRun }
    /// Missing ones that are on in System Settings but need a restart to work here.
    var restartNeededForRun: [RunPermission] { permissions.restartNeeded.compactMap(\.runPermission) }

    @ObservationIgnored private var settingsOpen = false
    @ObservationIgnored private var settingsTab: SettingsTab = .setup

    /// The Settings window opened or closed. Its Permissions tab says it updates live,
    /// so it polls while that tab shows.
    /// When the last Test command finished (nil in `--render-screens`, where results are set).
    private(set) var keyTestFinishedAt: Date?
    /// When the window showing the key command last opened.
    private(set) var keyEditorOpenedAt: Date?

    /// A window with the key command editor opened (Settings, the welcome guide): an
    /// earlier Test command's result is not shown again there.
    func noteKeyEditorOpened() { keyEditorOpenedAt = Date() }

    /// The Test command result was produced since the editor's window opened.
    var keyTestIsFresh: Bool {
        guard let finished = keyTestFinishedAt, let opened = keyEditorOpenedAt else { return true }
        return finished >= opened
    }

    func settingsWindowVisible(_ on: Bool) {
        if on { refreshKeys() } // names only, off the main thread
        if on { noteKeyEditorOpened() }
        settingsOpen = on
        permissions.setLive(settingsOpen && settingsTab == .permissions, for: "settings")
    }

    func settingsTabChanged(_ tab: SettingsTab) {
        settingsTab = tab
        permissions.setLive(settingsOpen && settingsTab == .permissions, for: "settings")
    }

    /// The command bar's notice when a run cannot start for lack of a permission.
    var permissionNotice: RunNotice? { RunPreflight.notice(missing: missingRunPermissions, restartNeeded: restartNeededForRun) }

    /// Starts a task on the real screen. Only the user starts runs (command bar, its
    /// microphone, onboarding test); nothing in the app starts one on its own. False if
    /// it did not start: the setup cannot run, or a permission is missing (checked now).
    /// While a session waits for the next request, the task is that request. `spoken`: the
    /// utterance it was said in, if it was (the timing log's speech fields).
    @discardableResult
    func start(_ task: String, spoken: Utterance? = nil) -> Bool {
        if let s = session {
            guard hud.waitsForNextRequest else { return false } // a task runs: as before
            return submitNext(task, to: s)
        }
        guard serverProblem == nil else { return false }
        permissions.refresh()
        switch RunStartCheck.decide(task: task, isRunning: isRunning, banner: banner, runAnyway: runAnyway,
                                    missingKeys: missingKeys, missingPermissions: missingRunPermissions) {
        case .start:
            break
        case .notReady:
            return false
        case .missingPermissions(let missing):
            Log.app.info("Run not started: missing \(missing.map(\.rawValue).joined(separator: ", "), privacy: .public)")
            return false
        }
        hideTask?.cancel()
        let (s, failure) = warmSession.map { ($0, warmKeyFailure ?? KeyCommandFailureBox()) } ?? makeSession()
        warmSession = nil
        warmKeyFailure = nil
        session = s
        sessionKeyFailure = failure
        sessionSilenceLimit = TimeInterval(settings.silenceLimitSeconds)
        recorder = RunRecorder()
        pillHiddenEarly = false
        setHUD(HUDState(task: task)) // the pill names the task at once
        confirmationGate = ConfirmationGate()
        updateAllowArming()
        setPill(true)
        onTaskStarted?()
        commandText = ""
        let anyway = runAnyway
        runAnyway = false
        // Off the main actor: ignored events (per-token thoughts) are dropped there, and
        // the rest arrive in batches, about 30 a second at most.
        SessionEventPump.start(s.events) { [weak self] batch in self?.apply(batch) }
        // Voice stays on during the run if it was on: the user can talk over the agent.
        Task { [voiceController] in
            await voiceController?.attach(s)
            _ = await s.run(task: task, runAnyway: anyway, spoken: spoken)
        }
        return true
    }

    private func makeSession() -> (Session, KeyCommandFailureBox) {
        let config = settings.liveConfiguration(catalog: catalog, keys: keyResolver())
        var environment: any SessionEnvironment = LiveEnvironment(configuration: config)
        let failure = KeyCommandFailureBox()
        // A key from a command is fetched (off the main thread) before anything is built,
        // so a failed command fails the run with its own words (typed, in `failure`).
        if let command = commandResolver() {
            environment = KeyCommandEnvironment(inner: environment, command: command, onFailure: { failure.record($0) })
        }
        let s = Session(setup: setup, catalog: catalog, environment: environment,
                        options: SessionOptions(agent: settings.agentSettings(for: setup), measured: settings.measured(for: setup, catalog: catalog)))
        return (s, failure)
    }

    /// A refused key in the run's events (`KeyRefusalSignal`): the command's cached key is
    /// dropped, the result names the tool, and a run paused on a refused command key ends.
    private func noteKeyRefusal(_ e: SessionEvent, in h: inout HUDState) {
        guard let a = KeyRefusalSignal.action(for: e, keyCommand: activeKeyCommand?.command, setup: setup) else { return }
        if a.clearCommandKey { keyCommandSlot.clearCachedKey() }
        if let c = a.keyCommand { h.keyCommand = c }
        if a.endRun { Task { [session] in await session?.stop() } }
    }

    /// Folds a batch of events into the HUD with one change, so it redraws once. Each
    /// request of a session that stays open goes into recent runs as it ends (`RunRecorder`).
    private func apply(_ batch: [SessionEvent]) {
        var h = hud
        var outcome: SessionOutcome?
        var nextStarted = false
        let gateBefore = confirmationGate
        let now = Date()
        for e in batch {
            if case .finished(.failed) = e, let f = sessionKeyFailure?.failure { h.keyCommandFailure = f } // its own words
            noteKeyRefusal(e, in: &h)
            h.apply(e, now: now)
            confirmationGate.observe(e, now: now)
            if let entry = recorder.entry(after: e, hud: h, now: now) {
                recent.record(task: entry.task, result: entry.result, duration: entry.duration, finishedAt: entry.finishedAt)
            }
            if case .requestFinished = e {
                // The kind only, as at the end of a run.
                Log.app.info("Request finished: \(h.result?.headline ?? "", privacy: .public)")
            }
            if case .requestStarted = e { nextStarted = true }
            if case .finished(let o) = e { outcome = o }
        }
        setHUD(h)
        if confirmationGate != gateBefore { updateAllowArming() }
        if nextStarted {
            // The agent acts again: the pill gives up the keyboard (a click on its result may
            // have made it key), and a spoken next request closes the bar, as a spoken task does.
            onPromptAnswered?()
            if commandBarOpen { onTaskStarted?() }
        }
        if pillHiddenEarly, h.isActive {
            // The session was ended from the wait, but a request had already started: show it.
            pillHiddenEarly = false
            setPill(true)
        }
        syncWait()
        if let outcome { finished(outcome) }
    }

    /// Turns Allow on when the gate says so (a timer covers the half second).
    private func updateAllowArming() {
        armTask?.cancel()
        armTask = nil
        guard let armsAt = confirmationGate.armsAt else {
            if allowArmed { allowArmed = false }
            return
        }
        let wait = armsAt.timeIntervalSinceNow
        let armed = wait <= 0
        if allowArmed != armed { allowArmed = armed }
        guard !armed else { return }
        armTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.allowArmed = self.confirmationGate.mayAllow(now: Date())
        }
    }

    private func setHUD(_ new: HUDState) {
        let modeChanged = new.mode != hud.mode
        hud = new
        if modeChanged { onHUDModeChange?(new.mode) }
    }

    private func finished(_ outcome: SessionOutcome) {
        session = nil
        sessionKeyFailure = nil
        endWait()
        Task { [voiceController] in await voiceController?.attach(nil) }
        if !commandBarOpen { stopListening() } // speech after a run never starts another one
        // The kind only: a summary can describe what was on screen, and the log is kept on disk.
        let headline = hud.result?.headline ?? ""
        Log.app.info("Run finished: \(headline, privacy: .public) (exit code \(outcome.exitCode))")
        // Ended while it waited for the next request: that result was on screen already, so
        // the pill goes away now. Any other end shows its result as before.
        if hud.hidesAtOnce || pillHiddenEarly { dismissHUD() } else { scheduleHide() }
        if let task = pendingTask {
            pendingTask = nil
            if !start(task) { commandText = task } // not ready: the bar shows why
        }
    }

    // MARK: A session that stays open

    /// The next request, typed in the command bar while the session waits for it.
    private func submitNext(_ task: String, to s: Session) -> Bool {
        let text = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        onTaskStarted?() // the bar closes, as when a task starts
        commandText = ""
        Task { [weak self] in
            guard await !s.submitRequest(text, source: .userInterface), let self else { return }
            // The session was ending (its limit, the end words): the task starts once it has ended.
            if self.session === s {
                self.pendingTask = text
            } else if !self.start(text) {
                self.commandText = text
            }
        }
        return true
    }

    /// Ends a session that waits for the next request: the pill's close button, Stop, the
    /// end of its clock. The pill goes away at once (its result was on screen), and the
    /// microphone with it unless the command bar is open. Nothing in any other state.
    func endConversation() {
        guard hud.waitsForNextRequest, let s = session else { return }
        endWait()
        pillHiddenEarly = true
        setPill(false)
        Task { await s.endConversation() }
    }

    /// Starts or stops the wait's clock as the HUD says the session waits.
    private func syncWait() {
        if hud.waitsForNextRequest, session != nil {
            if waitClock == nil { beginWait() }
        } else if waitClock != nil {
            endWait()
        }
    }

    private func beginWait() {
        let now = Date()
        hideTask?.cancel()
        waitClock = NextRequestClock(listeningLimit: sessionSilenceLimit, listening: voice.isListening, now: now)
        heartbeat(now)
        waitTask?.cancel()
        waitTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                self.tickWait()
            }
        }
    }

    private func endWait() {
        waitTask?.cancel()
        waitTask = nil
        waitClock = nil
        if nextRequestEndsIn != nil { nextRequestEndsIn = nil }
    }

    /// Moves the wait's clock on: the pointer over the pill, the open command bar and speech
    /// hold it; the microphone picks its limit. At the end the conversation ends; until then
    /// the loop's own limit is restarted every `NextRequestClock.heartbeat` seconds.
    private func tickWait() {
        guard var c = waitClock else { return }
        let now = Date()
        c.update(NextRequestClock.Facts(listening: voice.isListening, pointerOver: isPointerOverHUD?() ?? false,
                                        commandBarOpen: commandBarOpen, speaking: voice.isListening && voice.isSpeaking), now: now)
        waitClock = c
        let endsIn = c.endsIn(now: now)
        if endsIn != nextRequestEndsIn { nextRequestEndsIn = endsIn }
        if c.isOver(now: now) {
            Log.app.info("Session ended: no next request within its limit")
            endConversation()
            return
        }
        if now.timeIntervalSince(lastHeartbeat) >= NextRequestClock.heartbeat { heartbeat(now) }
    }

    /// Restarts the loop's own limit (`Session.restartIdleClock`), a backstop past the app's.
    private func heartbeat(_ now: Date) {
        lastHeartbeat = now
        Task { [session] in await session?.restartIdleClock() }
    }

    /// Shows or hides the pill's panel.
    private func setPill(_ visible: Bool) {
        pillShown = visible
        onHUDVisibility?(visible)
        if !visible { enforceMicrophoneRule() }
    }

    /// The microphone is never on with nothing on screen (`MicrophoneRule`): checked when
    /// the pill hides, the command bar closes and the microphone turns on.
    private func enforceMicrophoneRule() {
        guard !isPreview, MicrophoneRule.mustStop(listening: voice.isListening, pillShown: pillShown, commandBarOpen: commandBarOpen) else { return }
        Log.app.info("Microphone turned off: nothing on screen showed it")
        stopListening()
    }

    /// A finished result hides after `RunResult.hideAfterSeconds`, counted only while the
    /// pointer is not over the pill. A failure stays until it is closed or a task starts.
    private func scheduleHide() {
        hideTask?.cancel()
        guard var countdown = ResultCountdown.forResult(hud.result, start: Date()) else { return } // a failure stays
        hideTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                if countdown.tick(now: Date(), hovering: self.isPointerOverHUD?() ?? false) {
                    self.dismissHUD()
                    return
                }
            }
        }
    }

    func dismissHUD() {
        if hud.waitsForNextRequest { // closing the result ends the session that waits
            endConversation()
            return
        }
        guard !hud.isActive else { return }
        hideTask?.cancel()
        pillHiddenEarly = false
        setHUD(HUDState())
        setPill(false)
        if !commandBarOpen { stopListening() } // the microphone is never on with nothing on screen
    }

    /// "Open Settings" on a result: Settings at the place where its key or key command is set.
    func openSettings(_ place: SettingsPlace) {
        showSettingsTab(place == .setup ? .setup : .keys)
        onOpenSettings?()
    }

    /// Switches the open Settings window to `tab`.
    func showSettingsTab(_ tab: SettingsTab) {
        settingsTabRequest = tab
        settingsTabRequestCount += 1
    }

    /// Puts the Test result's details (with the exit status) on the clipboard.
    func copyKeyTestDetails() {
        guard case .failed(_, _, let details) = keyTest else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(details, forType: .string)
    }

    /// The keys a preset would still need here, for the "Switch to ..." suggestion.
    func missingKeys(forPreset id: String) -> [ProviderKind] {
        var s = settings
        s.selectPreset(id)
        // That preset may talk to another server: only a key saved for that one counts.
        return KeyStatus.missing(needed: s.providersNeedingKeys(catalog: catalog), stored: usableStoredKeys(for: s), environment: environmentKeys,
                                 fromCommand: s.activeKeyCommand(catalog: catalog) == nil ? [] : [.openAICompatible])
    }

    /// How a provider's key row reads: the same in onboarding and the API Keys tab.
    func keyRow(_ p: ProviderKind) -> KeyRowStatus {
        KeyStatus.row(p, stored: storedKeys, environment: environmentKeys,
                      fromCommand: activeKeyCommand == nil ? [] : [.openAICompatible])
    }

    /// Puts the finished result's full text on the clipboard.
    func copyResult() {
        guard let text = hud.result?.fullText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Stop: ends the task, or a session that waits for the next request.
    func stop() {
        if hud.waitsForNextRequest {
            endConversation()
            return
        }
        Task { await session?.stop() }
    }
    /// A pill button was pressed: the ones after which the agent goes on typing give the
    /// keyboard back (`HUDAction.givesFocusBack`).
    func pillPressed(_ action: HUDAction) {
        if action.givesFocusBack { onPromptAnswered?() }
    }

    func pause() {
        pillPressed(.pause) // a click on the pill made it key; the agent types again after Resume
        Task { await session?.pause() }
    }

    func resume() {
        pillPressed(.resume)
        Task { await session?.resume() }
    }

    /// Runs the failed task again (the failure pill's Try again).
    func tryAgain() {
        let task = hud.task
        guard !task.isEmpty, !hud.isActive else { return }
        if !start(task) { commandText = task } // not ready: the bar shows why
    }
    /// Answers the confirmation `id`: the id the pill captured when it drew that prompt.
    /// Nothing happens unless it is still the prompt on screen, so a button of an old
    /// prompt never answers a newer one. Allow is ignored until the gate arms it; Deny is
    /// never delayed. The answer is the user's, given in the app's own UI.
    func confirm(_ approved: Bool, id: PromptID?) {
        perform(PromptAnswering.confirm(approved, id: id, hud: hud, gate: confirmationGate, now: Date()))
    }

    /// Answers the question `id`, under the same rule as `confirm`.
    func answer(_ text: String, id: PromptID?) {
        perform(PromptAnswering.answer(text, id: id, hud: hud))
    }

    /// Runs a prompt button's steps in order: the pill keeps the mouse a moment and gives
    /// up the keyboard before the answer lets the run go on.
    private func perform(_ steps: [PromptAnswerStep]) {
        guard !steps.isEmpty else { return }
        // The request answered now is spent: until the next one arrives nothing answers,
        // even a new prompt with the same words.
        var h = hud
        h.noteAnswered()
        setHUD(h)
        confirmationGate.noteAnswered()
        updateAllowArming()
        for step in steps {
            switch step {
            case .holdMouse: onAnswerHold?()
            case .relinquishFocus: onPromptAnswered?()
            case .confirm(let id, let approved):
                Task { [weak self, session] in
                    let result = await session?.confirm(id: id, approved: approved, source: .userInterface)
                    if result == .tooSoon { self?.reopenPrompt() }
                }
            case .answer(let id, let text):
                Task { [weak self, session] in
                    let result = await session?.answer(id: id, text: text, source: .userInterface)
                    if result == .tooSoon { self?.reopenPrompt() }
                }
            }
        }
    }

    /// The loop refused an answer as too soon after the previous one (the second click of
    /// a double-click): the prompt stays open, and nothing else happens.
    private func reopenPrompt() {
        var h = hud
        h.reopenPrompt()
        setHUD(h)
        confirmationGate.reopen()
        updateAllowArming()
    }

    // MARK: Voice

    var isListening: Bool { voice.isListening }

    /// The reason voice cannot run, or nil if it can (or has not been checked yet).
    var voiceUnavailableReason: String? {
        guard let a = voiceAvailability, !a.canListen, !voice.isListening else { return nil }
        if case .preparing = a { return nil }
        return a.summary
    }

    /// True if the microphone button can be used (a missing speech model downloads first).
    var canUseVoice: Bool {
        if voice.isListening { return true }
        switch voiceAvailability {
        case .ready?, .needsDownload?, .preparing?: return true
        default: return false
        }
    }

    func toggleListening() {
        voice.isListening ? stopListening() : startListening()
    }

    func startListening() {
        guard let voiceController else { return }
        refreshInstalledAppNames()
        Task { await voiceController.startListening() }
    }

    /// The installed apps' names the speech shape and the early `open-app` read
    /// (`InstalledAppNames`), kept fresh off the main thread (its cache reads the folders once a
    /// minute at most).
    private func refreshInstalledAppNames() {
        Task.detached(priority: .utility) { InstalledAppNames.shared.refresh() }
    }

    func stopListening() {
        guard let voiceController else { return }
        Task { await voiceController.stopListening() }
    }

    func refreshVoiceAvailability() {
        guard let voiceController else { return }
        Task { [weak self] in
            let a = await voiceController.checkAvailability()
            self?.voiceAvailability = a
        }
    }

    // MARK: Recent tasks

    /// Puts an earlier task back in the command bar.
    func useRecent(_ run: RecentRun) {
        commandText = run.task
        historyCursor = TaskHistoryCursor()
    }

    /// Up in the command bar: the next older task. False if there is none.
    func recallOlderTask() -> Bool {
        guard let t = historyCursor.older(current: commandText, history: recent.taskHistory) else { return false }
        commandText = t
        return true
    }

    /// Down in the command bar: the next newer task, then the user's own text.
    func recallNewerTask() -> Bool {
        guard let t = historyCursor.newer(current: commandText, history: recent.taskHistory) else { return false }
        commandText = t
        return true
    }

    func commandBarOpened() {
        loadKeysIfNeeded() // names only, off the main thread
        commandBarOpen = true
        commandBarOpenCount += 1
        historyCursor = TaskHistoryCursor()
        permissions.refresh() // the bar names a missing permission before Run is pressed
        refreshVoiceAvailability()
        refreshInstalledAppNames()
        // While a session waits for the next request, the bar goes on with it: what is said
        // there is that request.
        if settings.voice.listenOnOpen, session == nil || hud.waitsForNextRequest { startListening() }
    }

    /// The bar closed without a run: the microphone goes off and a warm session is dropped.
    /// A session that waits for the next request keeps it (the pill shows it).
    func commandBarClosed() {
        commandBarOpen = false
        enforceMicrophoneRule()
        guard session == nil else { return }
        stopListening()
        discardWarmSession()
    }

    private func setUpVoice() {
        let source = LiveVoiceSource(configuration: .init(tracker: settings.voice.tracker))
        let controller = VoiceController(source: source, options: settings.voice.options, hooks: VoiceHooks(
            commit: { [weak self] text in await self?.voiceCommitted(text) },
            commitSpoken: { [weak self] text, spoken in await self?.voiceCommitted(text, spoken: spoken) },
            warm: { [weak self] in await self?.warmForVoice() },
            cancelDraft: { [weak self] in await self?.voiceCancelled() }))
        voiceSource = source
        voiceController = controller
        Task { [weak self] in
            for await e in controller.updates { self?.applyVoice(e) }
        }
        refreshVoiceAvailability()
    }

    private func applyVoiceSettings() {
        let v = settings.voice
        Task { [voiceSource, voiceController] in
            await voiceSource?.setTrackerSettings(v.tracker)
            await voiceController?.setOptions(v.options)
        }
    }

    private func applyVoice(_ e: VoiceEvent) {
        voice.apply(e)
        if case .availability(let a) = e { voiceAvailability = a }
        if case .listening = e {
            enforceMicrophoneRule()
            tickWait() // the wait's limit follows the microphone at once
        }
        if case .utteranceEnded(let u) = e, session == nil, commandBarOpen, !u.isEmpty, !u.isStopCommand {
            commandText = u.text // stays in the bar when "Run when I stop talking" is off
        }
    }

    /// Voice starts a task only while the command bar is open. Turning the microphone off
    /// ends the utterance in progress, so without this, closing the bar mid-sentence
    /// would run the half-spoken task.
    /// `spoken`: the utterance, for the timing log's speech fields (numbers only).
    private func voiceCommitted(_ text: String, spoken: Utterance? = nil) {
        guard session == nil, commandBarOpen else { return }
        commandText = text
        start(text, spoken: spoken) // does nothing if the setup cannot run; the text stays in the bar
    }

    private func voiceCancelled() {
        commandText = ""
        warmSession = nil // the controller already discarded it
    }

    /// A session to start in while the user talks (open the app they name, send the first
    /// model turn on a pause, or plan ahead with a planner): only with "Start while I'm still
    /// talking" on, for a setup that may run now. Nil otherwise.
    private func warmForVoice() async -> Session? {
        if let warmSession { return warmSession }
        guard settings.voice.planWhileTalking, session == nil, commandBarOpen, banner.mayRun(runAnyway: runAnyway),
              missingKeys.isEmpty, missingRunPermissions.isEmpty, serverProblem == nil else { return nil }
        let (s, failure) = makeSession()
        warmSession = s
        warmKeyFailure = failure
        guard await s.warmUp(runAnyway: runAnyway) else {
            if warmSession === s {
                warmSession = nil
                warmKeyFailure = nil
            }
            await s.discard()
            return nil
        }
        return warmSession === s ? s : nil
    }

    private func discardWarmSession() {
        guard let w = warmSession else { return }
        warmSession = nil
        warmKeyFailure = nil
        Task { [voiceController] in
            await voiceController?.attach(nil)
            await w.discard()
        }
    }

    // MARK: Readiness check

    /// Runs the synthetic readiness probes against the actor model (one short call per
    /// probe, drawn offscreen; the real screen is never touched).
    func runCheck() {
        guard check != .running, serverProblem == nil, addressDraftProblem == nil, keyCommandDraft != .unsaved else { return }
        let setup = self.setup
        let command = commandResolver()
        let cfg = settings.liveConfiguration(catalog: catalog, keys: keyResolver())
        let checker = SetupChecker(catalog: catalog, factory: cfg.sessionFactory)
        let actorKeyFromCommand = command != nil && setup.actor.provider == .openAICompatible
        check = .running
        Task {
            if let command {
                // The same key a run uses, from the same command (off the main thread).
                do throws(CommandKeyError) { _ = try await command.fetch() } catch {
                    check = .failed(error.message)
                    return
                }
            }
            do {
                let report = try await checker.run(setup)
                update { $0.record(report.result) }
                let r = report.result
                let summary = String(format: "First action after %.1f s, %d of %d clicks on target",
                                     r.frameToFirstCommandP50Ms / 1000, r.groundingHits, r.groundingTargets)
                    + (r.basicFailures.isEmpty ? "" : ". Problems: \(r.basicFailures.joined(separator: ", "))")
                check = .done(grade: report.readiness.grade, summary: summary)
            } catch let e as ModelError {
                let problem = ProviderProblem(e)?.forCommandKey(actorKeyFromCommand)
                if problem == .keyRefused || problem == .commandKeyRefused { keyCommandSlot.clearCachedKey() }
                check = .failed(problem?.text(message: e.message, commandTool: command.map { KeyCommandTool.name($0.command) }) ?? e.message)
            } catch {
                check = .failed(String(describing: error))
            }
        }
    }
}
