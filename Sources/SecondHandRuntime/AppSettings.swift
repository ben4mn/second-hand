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
    /// Base URL of the OpenAI-compatible server (Ollama by default).
    public var compatibleBaseURL: String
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

    public init(presetID: String = "anthropic-fast", roleOverrides: [String: ModelChoice] = [:],
                compatibleBaseURL: String = RuntimeCatalog.localBaseURL.absoluteString, hotkey: HotkeySpec = .default,
                cursorSpeed: MoveSpeed = .fast, blockedApps: [String] = [], auditDirectory: String? = nil,
                showOverlay: Bool = true, measuredChecks: [ReadinessCheckResult] = [], onboardingDone: Bool = false,
                voice: VoiceSettings = VoiceSettings(), planFirst: Bool = false, keyCommands: [String: String] = [:]) {
        self.presetID = presetID
        self.roleOverrides = roleOverrides
        self.compatibleBaseURL = compatibleBaseURL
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
    }

    private enum CodingKeys: String, CodingKey {
        case presetID, roleOverrides, compatibleBaseURL, hotkey, cursorSpeed, blockedApps, auditDirectory, showOverlay, measuredChecks, onboardingDone
        case voice, planFirst, keyCommands
    }

    /// Missing fields take their defaults, so older settings keep loading.
    public init(from decoder: any Decoder) throws {
        let d = AppSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        presetID = try c.decodeIfPresent(String.self, forKey: .presetID) ?? d.presetID
        roleOverrides = try c.decodeIfPresent([String: ModelChoice].self, forKey: .roleOverrides) ?? d.roleOverrides
        compatibleBaseURL = try c.decodeIfPresent(String.self, forKey: .compatibleBaseURL) ?? d.compatibleBaseURL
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
    }

    /// Commands saved by a host alone (before the scheme was part of the binding) were
    /// only ever run over https: they keep that server. Anything else unreadable is dropped.
    static func boundKeyCommands(_ saved: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in saved {
            guard let b = ServerBinding(string: k) ?? ServerBinding.legacy(hostKey: k) else { continue }
            if out[b.description] == nil || ServerBinding(string: k) != nil { out[b.description] = v }
        }
        return out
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

    /// The measured check for exactly this setup, if any.
    public func measured(for setup: ModelSetup) -> ReadinessCheckResult? {
        measuredChecks.last { $0.setup == setup }
    }

    public mutating func record(_ result: ReadinessCheckResult) {
        measuredChecks.removeAll { $0.setup == result.setup }
        measuredChecks.append(result)
        if measuredChecks.count > 20 { measuredChecks.removeFirst(measuredChecks.count - 20) }
    }

    public func readiness(catalog: ModelCatalog) -> SetupReadiness {
        let s = setup(catalog: catalog)
        if var p = catalog.presets.first(where: { $0.setup == s }) ?? preset(catalog: catalog).flatMap({ $0.setup == s ? $0 : nil }) {
            // Test results run on another server say nothing about this one.
            if !presetResultsApply(p, catalog: catalog) { p.taskResults = nil }
            return SetupGrader.grade(preset: p, catalog: catalog, measured: measured(for: s))
        }
        return SetupGrader.grade(s, catalog: catalog, measured: measured(for: s))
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

    /// The OpenAI-compatible server this setup talks to: its own address (a preset's
    /// `baseURL`), else the address in Settings, else the local default.
    public func compatibleServer(catalog: ModelCatalog) -> Result<ServerAddress, ServerAddressError> {
        ServerAddress.resolve(setup: preset(catalog: catalog)?.baseURL, settings: compatibleBaseURL)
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
    /// setup has a planner to wait for.
    public func agentSettings(for setup: ModelSetup) -> AgentSettings {
        var a = AgentSettings()
        a.planFirst = planFirst && setup.planner != nil
        return a
    }

    // MARK: Paths and wiring

    public var auditURL: URL {
        auditDirectory.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? AuditLogLocation.defaultDirectory
    }

    public func liveConfiguration(catalog: ModelCatalog, keys: any APIKeyResolver = KeychainKeyResolver()) -> LiveConfiguration {
        // The address the setup really uses (a run with an invalid one is refused before it starts).
        let server = try? compatibleServer(catalog: catalog).get()
        return LiveConfiguration(catalog: catalog, keys: keys, compatibleBaseURL: server?.url,
                          cursorSpeed: cursorSpeed,
                          blockedBundleIDs: Set(blockedApps.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }),
                          auditLocation: auditURL, showOverlay: showOverlay)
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
    /// Plan while the user is still talking (setups with a planner): on a pause, a session
    /// starts screen capture and a planner call before the task is committed. Off: a
    /// stable draft does nothing.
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

    /// The utterance tracker's settings for this pause.
    public var tracker: UtteranceTracker.Settings {
        UtteranceTracker.Settings(endSilenceMs: endPauseMs)
    }

    public var options: VoiceOptions {
        VoiceOptions(runWhenUserStopsTalking: runWhenUserStopsTalking, planAhead: planWhileTalking)
    }
}

/// Where the audit log goes by default.
public enum AuditLogLocation {
    public static var defaultDirectory: URL { URL.applicationSupportDirectory.appending(path: "SecondHand/Audit") }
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
