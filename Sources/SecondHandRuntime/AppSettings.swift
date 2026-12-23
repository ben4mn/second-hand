import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandVoice

/// A global shortcut: a virtual key code plus modifiers. Default ⌥Space.
public struct HotkeySpec: Codable, Hashable, Sendable {
    /// macOS virtual key code (`kVK_*`).
    public var keyCode: UInt32
    public var modifiers: KeyModifiers
    /// What the key is called on screen ("Space", "K", "F5").
    public var keyLabel: String

    public init(keyCode: UInt32, modifiers: KeyModifiers, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    public static let space: UInt32 = 49
    public static let `default` = HotkeySpec(keyCode: space, modifiers: [.opt], keyLabel: "Space")

    /// Menu-style text in Apple's order: ⌃⌥⇧⌘ then the key.
    public var display: String {
        var s = ""
        if modifiers.contains(.ctrl) { s += "⌃" }
        if modifiers.contains(.opt) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.cmd) { s += "⌘" }
        return s + keyLabel
    }

    /// A global shortcut needs ⌘, ⌃ or ⌥ (shift alone would steal plain typing).
    /// Function keys may stand alone.
    public var isValid: Bool {
        if keyLabel.count >= 2, keyLabel.hasPrefix("F"), Int(keyLabel.dropFirst()) != nil { return true }
        return !modifiers.intersection([.cmd, .ctrl, .opt]).isEmpty
    }
}

/// What the app says when the system refused to register the shortcut (another app
/// or macOS owns the combination).
public enum HotkeyNotice {
    /// Next to the shortcut recorder in Settings.
    public static func settingsMessage(_ spec: HotkeySpec) -> String {
        "\(spec.display) is not working: another app or macOS already uses it. Choose a different shortcut."
    }

    /// One line in the menu bar menu.
    public static func menuLine(_ spec: HotkeySpec) -> String {
        "Shortcut \(spec.display) is not available"
    }
}

/// Everything the app remembers. API keys are never here: they live in the Keychain.
public struct AppSettings: Codable, Hashable, Sendable {
    public var presetID: String
    /// Per-role model overrides, keyed by `ModelRole.rawValue`.
    public var roleOverrides: [String: ModelChoice]
    /// The OpenAI-compatible server address the person saved for each setup, by preset
    /// id. A setup's address is its saved one, else its catalog `baseURL`, else the
    /// built-in default on this Mac: one setup's address never feeds another.
    public var serverAddresses: [String: String]
    /// The server the one key an earlier version saved for every server belongs to
    /// (`ServerBinding.description`): the address that version's settings held when this
    /// build first loaded them, if the person had set one other than the built-in
    /// default. Recorded once, by `migrateLegacyAddress`, with no Keychain access.
    public var oldKeyServer: String?
    /// 2 since per-setup addresses. Settings saved without it come from an earlier version.
    public var settingsVersion: Int
    /// That earlier version's one global address, until `migrateLegacyAddress` reads it.
    public var legacyAddress: String?
    public var hotkey: HotkeySpec
    public var cursorSpeed: MoveSpeed
    /// Extra bundle ids the agent must never operate.
    public var blockedApps: [String]
    /// Audit log directory; nil uses `~/Library/Application Support/SecondHand/Audit`.
    public var auditDirectory: String?
    public var showOverlay: Bool
    /// Readiness checks the user ran, newest per setup.
    public var measuredChecks: [ReadinessCheckResult]
    public var onboardingDone: Bool
    public var voice: VoiceSettings
    /// "Plan before acting": the planner writes a plan before the first action and the
    /// actor waits for it (`AgentSettings.planFirst`). Setups without a planner ignore it.
    public var planFirst: Bool
    /// "Key from a command": a command line per server (`ServerBinding.description`:
    /// scheme, host and port) whose output is the OpenAI-compatible key for that server.
    /// Only the app's own UI sets these: never a catalog file, a preset, a model, the
    /// screen or the environment. A command is only ever run for its own server, and
    /// never for plain http elsewhere than this Mac.
    public var keyCommands: [String: String]
    /// Hidden (no UI): each actor turn carries the element list and the model clicks listed
    /// elements by label or id (`AgentSettings.elementList`). On by default.
    public var elementList: Bool
    /// Hidden (no UI): the element list may ask a Chromium-based app to build its web tree
    /// (`LiveConfiguration.askAppsForAccessibility`). On by default.
    public var askAppsForAccessibility: Bool
    /// Hidden (no UI): `done` is taken at once after keys and clicks on listed elements
    /// (`AgentSettings.doneUnseen`, and the actor's prompt says so). Faster by one model call,
    /// but a wrong result can be reported as done. Off by default.
    public var doneUnseen: Bool
    /// Hidden (no UI): a request that is only opening an app, pressing a key or scrolling runs
    /// with no model call (`AgentSettings.quickRequests`). On by default.
    public var quickRequests: Bool
    /// "Keep the session open after a task": a `done` does not end the session, and the next
    /// thing the person says or types is its next request (`AgentSettings.staysOpenAfterDone`,
    /// and the actor's prompt says so: `LiveConfiguration.staysOpenAfterDone`). On by default.
    public var keepsSessionOpen: Bool
    /// "End after silence of": how long the session waits for the next request while the
    /// microphone is on, in seconds, one of `silenceChoices` (with it off, the time a result
    /// shows: `RunResult.hideAfterSeconds`). The app's own clock ends the wait
    /// (`NextRequestClock`); the loop's limit is a later backstop.
    public var silenceLimitSeconds: Int
    /// "Skip the OK when I asked for it": the request's own words may approve a send, a post
    /// or a delete the safety rules would ask about (`AgentSettings.requestCanApprove`, and the
    /// actor's prompt says so: `LiveConfiguration.requestCanApprove`). Never a payment. On by
    /// default.
    public var requestCanApprove: Bool

    /// The limits "End after silence of" offers.
    public static let silenceChoices = [30, 60, 120, 300]

    public init(presetID: String = "anthropic-fast", roleOverrides: [String: ModelChoice] = [:],
                serverAddresses: [String: String] = [:], hotkey: HotkeySpec = .default,
                cursorSpeed: MoveSpeed = .fast, blockedApps: [String] = [], auditDirectory: String? = nil,
                showOverlay: Bool = true, measuredChecks: [ReadinessCheckResult] = [], onboardingDone: Bool = false,
                voice: VoiceSettings = VoiceSettings(), planFirst: Bool = false, keyCommands: [String: String] = [:],
                elementList: Bool = true, askAppsForAccessibility: Bool = true, doneUnseen: Bool = false,
                keepsSessionOpen: Bool = true, silenceLimitSeconds: Int = 120, quickRequests: Bool = true,
                requestCanApprove: Bool = true) {
        self.presetID = presetID
        self.roleOverrides = roleOverrides
        self.serverAddresses = serverAddresses
        oldKeyServer = nil
        settingsVersion = Self.currentVersion
        legacyAddress = nil
        self.hotkey = hotkey
        self.cursorSpeed = cursorSpeed
        self.blockedApps = blockedApps
        self.auditDirectory = auditDirectory
        self.showOverlay = showOverlay
        self.measuredChecks = measuredChecks
        self.onboardingDone = onboardingDone
        self.voice = voice
        self.planFirst = planFirst
        self.keyCommands = keyCommands
        self.elementList = elementList
        self.askAppsForAccessibility = askAppsForAccessibility
        self.doneUnseen = doneUnseen
        self.keepsSessionOpen = keepsSessionOpen
        self.silenceLimitSeconds = silenceLimitSeconds
        self.quickRequests = quickRequests
        self.requestCanApprove = requestCanApprove
    }

    public static let currentVersion = 2

    private enum CodingKeys: String, CodingKey {
        case presetID, roleOverrides, compatibleBaseURL, hotkey, cursorSpeed, blockedApps, auditDirectory, showOverlay, measuredChecks, onboardingDone
        case voice, planFirst, keyCommands, serverAddresses, oldKeyServer, settingsVersion
        case elementList, askAppsForAccessibility, doneUnseen
        case keepsSessionOpen, silenceLimitSeconds
        case quickRequests
        case requestCanApprove
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(presetID, forKey: .presetID)
        try c.encode(roleOverrides, forKey: .roleOverrides)
        try c.encode(serverAddresses, forKey: .serverAddresses)
        try c.encodeIfPresent(oldKeyServer, forKey: .oldKeyServer)
        try c.encode(settingsVersion, forKey: .settingsVersion)
        // An address not read yet stays for the next load (the migration runs once it is).
        if settingsVersion < Self.currentVersion { try c.encodeIfPresent(legacyAddress, forKey: .compatibleBaseURL) }
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(cursorSpeed, forKey: .cursorSpeed)
        try c.encode(blockedApps, forKey: .blockedApps)
        try c.encodeIfPresent(auditDirectory, forKey: .auditDirectory)
        try c.encode(showOverlay, forKey: .showOverlay)
        try c.encode(measuredChecks, forKey: .measuredChecks)
        try c.encode(onboardingDone, forKey: .onboardingDone)
        try c.encode(voice, forKey: .voice)
        try c.encode(planFirst, forKey: .planFirst)
        try c.encode(keyCommands, forKey: .keyCommands)
        try c.encode(elementList, forKey: .elementList)
        try c.encode(askAppsForAccessibility, forKey: .askAppsForAccessibility)
        try c.encode(doneUnseen, forKey: .doneUnseen)
        try c.encode(keepsSessionOpen, forKey: .keepsSessionOpen)
        try c.encode(silenceLimitSeconds, forKey: .silenceLimitSeconds)
        try c.encode(quickRequests, forKey: .quickRequests)
        try c.encode(requestCanApprove, forKey: .requestCanApprove)
    }

    /// Missing fields take their defaults, so older settings keep loading.
    public init(from decoder: any Decoder) throws {
        let d = AppSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        presetID = try c.decodeIfPresent(String.self, forKey: .presetID) ?? d.presetID
        roleOverrides = try c.decodeIfPresent([String: ModelChoice].self, forKey: .roleOverrides) ?? d.roleOverrides
        serverAddresses = (try? c.decodeIfPresent([String: String].self, forKey: .serverAddresses)) ?? d.serverAddresses
        oldKeyServer = try? c.decodeIfPresent(String.self, forKey: .oldKeyServer)
        // Settings without a version come from an earlier version: its global address waits
        // for `migrateLegacyAddress`, which needs the catalog.
        settingsVersion = (try? c.decodeIfPresent(Int.self, forKey: .settingsVersion)) ?? 1
        legacyAddress = settingsVersion < Self.currentVersion ? try? c.decodeIfPresent(String.self, forKey: .compatibleBaseURL) : nil
        hotkey = try c.decodeIfPresent(HotkeySpec.self, forKey: .hotkey) ?? d.hotkey
        cursorSpeed = try c.decodeIfPresent(MoveSpeed.self, forKey: .cursorSpeed) ?? d.cursorSpeed
        blockedApps = try c.decodeIfPresent([String].self, forKey: .blockedApps) ?? d.blockedApps
        auditDirectory = try c.decodeIfPresent(String.self, forKey: .auditDirectory)
        showOverlay = try c.decodeIfPresent(Bool.self, forKey: .showOverlay) ?? d.showOverlay
        measuredChecks = (try? c.decodeIfPresent([ReadinessCheckResult].self, forKey: .measuredChecks)) ?? d.measuredChecks
        onboardingDone = try c.decodeIfPresent(Bool.self, forKey: .onboardingDone) ?? d.onboardingDone
        voice = (try? c.decodeIfPresent(VoiceSettings.self, forKey: .voice)) ?? d.voice
        planFirst = (try? c.decodeIfPresent(Bool.self, forKey: .planFirst)) ?? d.planFirst
        keyCommands = Self.boundKeyCommands((try? c.decodeIfPresent([String: String].self, forKey: .keyCommands)) ?? d.keyCommands)
        elementList = (try? c.decodeIfPresent(Bool.self, forKey: .elementList)) ?? d.elementList
        askAppsForAccessibility = (try? c.decodeIfPresent(Bool.self, forKey: .askAppsForAccessibility)) ?? d.askAppsForAccessibility
        doneUnseen = (try? c.decodeIfPresent(Bool.self, forKey: .doneUnseen)) ?? d.doneUnseen
        keepsSessionOpen = (try? c.decodeIfPresent(Bool.self, forKey: .keepsSessionOpen)) ?? d.keepsSessionOpen
        // A limit the picker does not offer (an edited file) loads as the default.
        let limit = (try? c.decodeIfPresent(Int.self, forKey: .silenceLimitSeconds)) ?? d.silenceLimitSeconds
        silenceLimitSeconds = Self.silenceChoices.contains(limit) ? limit : d.silenceLimitSeconds
        quickRequests = (try? c.decodeIfPresent(Bool.self, forKey: .quickRequests)) ?? d.quickRequests
        requestCanApprove = (try? c.decodeIfPresent(Bool.self, forKey: .requestCanApprove)) ?? d.requestCanApprove
    }

    /// Only commands saved for a server (scheme, host and port) with this build's Save are
    /// kept. One saved by a host alone (an earlier test build saved on every keystroke) is
    /// dropped, so nothing runs that the person did not Save here.
    static func boundKeyCommands(_ saved: [String: String]) -> [String: String] {
        saved.filter { ServerBinding(string: $0.key) != nil }
    }

    // MARK: Setup

    /// The preset (falling back to the first runnable one) with role overrides applied.
    public func setup(catalog: ModelCatalog) -> ModelSetup {
        var s = preset(catalog: catalog)?.setup
            ?? ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5"))
        for role in ModelRole.allCases {
            guard let o = roleOverrides[role.rawValue] else { continue }
            switch role {
            case .actor: s.actor = o
            case .planner: s.planner = o
            case .watcher: s.watcher = o
            case .safety: s.safety = o
            }
        }
        return s
    }

    public func preset(catalog: ModelCatalog) -> CatalogPreset? {
        catalog.preset(id: presetID) ?? catalog.presets.first { RuntimeCatalog.isRunnable($0, catalog: catalog) }
    }

    public func override(for role: ModelRole) -> ModelChoice? { roleOverrides[role.rawValue] }

    public mutating func setOverride(_ choice: ModelChoice?, for role: ModelRole) {
        roleOverrides[role.rawValue] = choice
    }

    /// Picking a preset clears the overrides (they belonged to the old one).
    public mutating func selectPreset(_ id: String) {
        guard id != presetID else { return }
        presetID = id
        roleOverrides = [:]
    }

    /// The measured check for exactly this setup on `server` (`ReadinessCheckResult.server`:
    /// nil for an actor on no OpenAI-compatible server), if any.
    public func measured(for setup: ModelSetup, server: String? = nil) -> ReadinessCheckResult? {
        measuredChecks.last { $0.setup == setup && $0.server == server }
    }

    /// The measured check for this setup on the server it talks to now. A check of an actor
    /// on an OpenAI-compatible server counts only for the server it ran on; one recorded
    /// before checks named their server is not used (it may have run elsewhere), and an
    /// address that is not valid has none.
    public func measured(for setup: ModelSetup, catalog: ModelCatalog) -> ReadinessCheckResult? {
        guard setup.actor.provider == .openAICompatible else { return measured(for: setup) }
        guard let server = measuredServer(catalog: catalog) else { return nil }
        return measured(for: setup, server: server)
    }

    /// The server a check of the selected setup's OpenAI-compatible actor runs on now, as
    /// `ReadinessCheckResult.server` names it. Nil when the address is not valid.
    public func measuredServer(catalog: ModelCatalog) -> String? {
        guard case .success(let a) = compatibleServer(catalog: catalog) else { return nil }
        return a.binding?.description
    }

    /// Keeps one check per setup and server (the newest), at most 20 in all.
    public mutating func record(_ result: ReadinessCheckResult) {
        measuredChecks.removeAll { $0.setup == result.setup && $0.server == result.server }
        measuredChecks.append(result)
        if measuredChecks.count > 20 { measuredChecks.removeFirst(measuredChecks.count - 20) }
    }

    public func readiness(catalog: ModelCatalog) -> SetupReadiness {
        let s = setup(catalog: catalog)
        // The chosen preset first: another preset with the same models has other results.
        if let p = preset(catalog: catalog).flatMap({ $0.setup == s ? $0 : nil }) ?? catalog.presets.first(where: { $0.setup == s }) {
            return readiness(of: p, catalog: catalog)
        }
        return SetupGrader.grade(s, catalog: catalog, measured: measured(for: s, catalog: catalog))
    }

    /// `preset` graded as it would be once chosen: its test results only while it talks to
    /// the server they were run on (its own saved address), and its measured check. The
    /// one grade the card, the Readiness row, the command bar and the pickers show.
    public func readiness(of preset: CatalogPreset, catalog: ModelCatalog) -> SetupReadiness {
        var chosen = self
        chosen.presetID = preset.id
        var p = preset
        // Test results run on another server say nothing about this one.
        if !chosen.presetResultsApply(p, catalog: catalog) { p.taskResults = nil }
        return SetupGrader.grade(preset: p, catalog: catalog, measured: chosen.measured(for: p.setup, catalog: catalog))
    }

    /// A preset's test results were run on its own server (`baseURL`), else on the local
    /// default: they apply only while this setup's OpenAI-compatible models talk to that
    /// same server. A setup without that provider always keeps them.
    public func presetResultsApply(_ preset: CatalogPreset, catalog: ModelCatalog) -> Bool {
        guard preset.setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }) else { return true }
        guard case .success(let ranOn) = ServerAddress.resolve(setup: preset.baseURL), let ran = ranOn.binding,
              case .success(let now) = compatibleServer(catalog: catalog) else { return false }
        return now.binding == ran
    }

    /// Providers the current setup needs keys for. The OpenAI-compatible server needs one
    /// only when it is elsewhere, over https (`ServerKeyUse.required`): on this Mac or the
    /// local network a key is optional, and over plain http elsewhere none can go (the
    /// setup cannot run: `SetupSnapshot.serverProblem`). The rule reads the address the
    /// setup really uses (`compatibleServer`).
    public func providersNeedingKeys(catalog: ModelCatalog) -> [ProviderKind] {
        var out: [ProviderKind] = []
        for c in setup(catalog: catalog).distinctChoices where !out.contains(c.provider) {
            if c.provider == .openAICompatible {
                guard case .success(let server) = compatibleServer(catalog: catalog), server.keyUse == .required else { continue }
            }
            out.append(c.provider)
        }
        return out
    }

    /// The OpenAI-compatible server this setup talks to: the address the person saved for
    /// it, else its catalog `baseURL`, else the built-in default on this Mac.
    public func compatibleServer(catalog: ModelCatalog) -> Result<ServerAddress, ServerAddressError> {
        let id = preset(catalog: catalog)?.id ?? presetID
        return ServerAddress.resolve(settings: savedAddress(for: id), setup: preset(catalog: catalog)?.baseURL)
    }

    /// The address the person saved for the setup `presetID`, nil when none.
    public func savedAddress(for presetID: String) -> String? {
        let a = serverAddresses[presetID]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return a.isEmpty ? nil : a
    }

    /// Saves (or, with nil or blank text, removes: "Reset to the default address") the
    /// address of the setup `presetID`.
    public mutating func setSavedAddress(_ address: String?, for presetID: String) {
        let a = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        serverAddresses[presetID] = a.isEmpty ? nil : a
    }

    /// The address saved for the selected setup.
    public var savedAddress: String? {
        get { savedAddress(for: presetID) }
        set { setSavedAddress(newValue, for: presetID) }
    }

    /// `oldKeyServer` read back.
    public var recordedOldKeyServer: ServerBinding? { oldKeyServer.flatMap(ServerBinding.init(string:)) }

    /// Reads an earlier version's one global address, once: when the person had set it to
    /// something other than the built-in default, it becomes the saved address of the
    /// setup selected now (if that setup is OpenAI-compatible and has no catalog address;
    /// no other setup inherits it), and its server is recorded as the old key's. True when
    /// the settings changed (save them).
    public mutating func migrateLegacyAddress(catalog: ModelCatalog) -> Bool {
        guard settingsVersion < Self.currentVersion else { return false }
        settingsVersion = Self.currentVersion
        defer { legacyAddress = nil }
        guard let text = legacyAddress, let server = CompatibleKeyMigration.target(settingsAddress: text),
              case .success(let address) = ServerAddress.parse(text, source: .settings) else { return true }
        oldKeyServer = server.description
        if let p = preset(catalog: catalog), p.baseURL == nil,
           setup(catalog: catalog).distinctChoices.contains(where: { $0.provider == .openAICompatible }), savedAddress(for: p.id) == nil {
            serverAddresses[p.id] = address.url.absoluteString
        }
        return true
    }

    /// The command saved for `server`, if any.
    public func keyCommand(for server: ServerBinding) -> String? {
        let c = keyCommands[server.description]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return c.isEmpty ? nil : c
    }

    /// Saves (or, with nil or blank text, removes) the command for `server`.
    public mutating func setKeyCommand(_ command: String?, for server: ServerBinding) {
        let c = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if c.isEmpty { keyCommands[server.description] = nil } else { keyCommands[server.description] = c }
    }

    /// The key command in force for this setup: one saved for exactly the server (scheme,
    /// host and port) its OpenAI-compatible models talk to, when a key may go there
    /// (`ServerBinding.mayCarryKey`). Nil otherwise: a command saved for another server
    /// is never run here, and none runs for plain http elsewhere than this Mac.
    public func activeKeyCommand(catalog: ModelCatalog) -> (command: String, server: ServerBinding)? {
        guard setup(catalog: catalog).distinctChoices.contains(where: { $0.provider == .openAICompatible }),
              case .success(let address) = compatibleServer(catalog: catalog), let server = address.binding, server.mayCarryKey,
              let command = keyCommand(for: server) else { return nil }
        return (command, server)
    }

    /// The agent's settings for a run of `setup`: "Plan before acting" only when the
    /// setup has a planner to wait for, a timing line per turn in `TimingLogLocation`, the
    /// element list, the `done` rule and quick requests as `elementList`, `doneUnseen` and
    /// `quickRequests` say, a session that stays open after `done` as `keepsSessionOpen`
    /// says, and a request that may approve what it asked for as `requestCanApprove` says. Its
    /// idle limit is the app clock's backstop (`NextRequestClock.loopIdleMs`), past the end the
    /// pill shows.
    public func agentSettings(for setup: ModelSetup) -> AgentSettings {
        var a = AgentSettings()
        a.planFirst = planFirst && setup.planner != nil
        a.timingLogDirectory = TimingLogLocation.defaultDirectory
        a.elementList = elementList
        a.doneUnseen = doneUnseen
        a.staysOpenAfterDone = keepsSessionOpen
        a.quickRequests = quickRequests
        a.requestCanApprove = requestCanApprove
        if keepsSessionOpen { a.nextRequestIdleMs = NextRequestClock.loopIdleMs(listeningSeconds: silenceLimitSeconds) }
        return a
    }

    // MARK: Paths and wiring

    public var auditURL: URL {
        auditDirectory.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? AuditLogLocation.defaultDirectory
    }

    public func liveConfiguration(catalog: ModelCatalog, keys: any APIKeyResolver = KeychainKeyResolver()) -> LiveConfiguration {
        // The address the setup really uses (a run with an invalid one is refused before it starts).
        let server = try? compatibleServer(catalog: catalog).get()
        var c = LiveConfiguration(catalog: catalog, keys: keys, compatibleBaseURL: server?.url,
                                  cursorSpeed: cursorSpeed,
                                  blockedBundleIDs: Set(blockedApps.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }),
                                  auditLocation: auditURL, showOverlay: showOverlay)
        c.askAppsForAccessibility = askAppsForAccessibility
        c.doneUnseen = doneUnseen
        c.staysOpenAfterDone = keepsSessionOpen
        c.requestCanApprove = requestCanApprove
        return c
    }
}

/// Voice preferences. Voice itself needs macOS 26 (on-device speech).
public struct VoiceSettings: Codable, Hashable, Sendable {
    /// Turn the microphone on when the command bar opens.
    public var listenOnOpen: Bool
    /// Run the task as soon as the user stops talking.
    public var runWhenUserStopsTalking: Bool
    /// The pause that ends an utterance, in milliseconds.
    public var endPauseMs: Int
    /// "Start while I'm still talking" (the key keeps its old name, so a saved choice carries
    /// over): while the user speaks a request, a session gets ready, opens the app the words
    /// begin with, and on a pause sends the request's first model turn (or, with a planner,
    /// a planner call) before the request is committed (`AgentLoop.hearDraft`). Off: the words
    /// in progress do nothing.
    public var planWhileTalking: Bool

    /// The pauses the settings offer.
    public static let pauseChoices = [500, 800, 1200, 2000]

    public init(listenOnOpen: Bool = false, runWhenUserStopsTalking: Bool = true, endPauseMs: Int = 800, planWhileTalking: Bool = true) {
        self.listenOnOpen = listenOnOpen
        self.runWhenUserStopsTalking = runWhenUserStopsTalking
        self.endPauseMs = endPauseMs
        self.planWhileTalking = planWhileTalking
    }

    private enum CodingKeys: String, CodingKey { case listenOnOpen, runWhenUserStopsTalking, endPauseMs, planWhileTalking }

    public init(from decoder: any Decoder) throws {
        let d = VoiceSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listenOnOpen = try c.decodeIfPresent(Bool.self, forKey: .listenOnOpen) ?? d.listenOnOpen
        runWhenUserStopsTalking = try c.decodeIfPresent(Bool.self, forKey: .runWhenUserStopsTalking) ?? d.runWhenUserStopsTalking
        endPauseMs = min(5000, max(200, try c.decodeIfPresent(Int.self, forKey: .endPauseMs) ?? d.endPauseMs))
        planWhileTalking = try c.decodeIfPresent(Bool.self, forKey: .planWhileTalking) ?? d.planWhileTalking
    }

    /// The utterance tracker's settings for this pause, with the app's rule for words that
    /// look finished (`QuickSpeechShape`, over the shared installed names): every voice source
    /// the app builds from these settings gets it.
    public var tracker: UtteranceTracker.Settings {
        tracker(shape: QuickSpeechShape.make { InstalledAppNames.shared.current })
    }

    /// The tracker's settings for this pause with `shape` deciding how finished the words look.
    public func tracker(shape: @escaping @Sendable (String) -> SpeechShape) -> UtteranceTracker.Settings {
        UtteranceTracker.Settings(endSilenceMs: endPauseMs, shape: shape)
    }

    public var options: VoiceOptions {
        VoiceOptions(runWhenUserStopsTalking: runWhenUserStopsTalking, planAhead: planWhileTalking)
    }
}

/// Where the audit log goes by default.
public enum AuditLogLocation {
    /// In this copy's own Application Support folder (`AppIdentity`): a QA copy never writes
    /// to the real app's.
    public static var defaultDirectory: URL {
        AppIdentity.supportFolder(bundleID: Bundle.main.bundleIdentifier).appending(path: "Audit")
    }
}

/// Where the app's timing log goes (`TimingLog`: `latency-YYYY-MM-DD.jsonl`, one line per turn,
/// a week kept). Beside the audit log, under the same rules: this copy's own Application
/// Support folder, which follows the home folder the process was started with.
public enum TimingLogLocation {
    public static var defaultDirectory: URL {
        AppIdentity.supportFolder(bundleID: Bundle.main.bundleIdentifier).appending(path: "Latency")
    }
}

/// Loads and saves `AppSettings`.
public protocol SettingsStore: Sendable {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}

/// JSON in `UserDefaults` under one key.
public struct UserDefaultsSettingsStore: SettingsStore, @unchecked Sendable {
    public let defaults: UserDefaults
    public let key: String

    public init(defaults: UserDefaults = .standard, key: String = "settings.v1") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> AppSettings {
        guard let data = defaults.data(forKey: key), let s = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return s
    }

    public func save(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: key) }
    }
}

/// In memory, for tests and previews.
public final class MemorySettingsStore: SettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppSettings
    public private(set) var saveCount = 0

    public init(_ value: AppSettings = AppSettings()) { self.value = value }
    public func load() -> AppSettings { lock.withLock { value } }
    public func save(_ settings: AppSettings) { lock.withLock { value = settings; saveCount += 1 } }
}
