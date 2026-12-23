import Foundation
import SecondHandProtocol

/// The current setup and everything graded from it. Grading walks the catalog, so the
/// app builds this once per change to the setup instead of on every view read.
public struct SetupSnapshot: Hashable, Sendable {
    public let setup: ModelSetup
    public let preset: CatalogPreset?
    public let readiness: SetupReadiness
    public private(set) var banner: ReadinessBanner
    public let providersNeedingKeys: [ProviderKind]
    /// The setup chip's name: the preset, "(custom)" with role overrides.
    public let name: String
    /// Where the screen goes while a task runs (`ScreenDestination`).
    public let screenLine: String
    public let usesCompatibleProvider: Bool
    /// The Settings card for the chosen preset.
    public let presetDetail: PresetDetail?
    /// The model that sees the screen and acts.
    public let actorName: String
    /// The OpenAI-compatible server the setup talks to, nil when it uses none or its
    /// address is not valid (`serverProblem`).
    public let server: ServerAddress?
    /// Why a run cannot start: the server address is not valid, it is plain http to a
    /// server elsewhere than this Mac (no key goes there), or it needs a key and its host
    /// cannot be stored with one (`ServerBinding.roundTrips`).
    public let serverProblem: String?
    /// The saved setup id when the catalog has no such setup (an override file that is
    /// gone, say). Nothing falls back to another setup in its place: the person chooses.
    public let unknownSetup: String?
    /// Why no run starts because of that, nil when the setup is known.
    public var setupProblem: String? {
        unknownSetup.map { "The setup \"\($0)\" is not in the model catalog. Choose a setup." }
    }
    /// The OpenAI-compatible server a key is saved for and shown with ("Key for ..."),
    /// whether or not this setup uses that provider. Nil when the address is not valid.
    public let keyServer: ServerAddress?

    public init(settings: AppSettings, catalog: ModelCatalog) {
        let setup = settings.setup(catalog: catalog)
        let preset = settings.preset(catalog: catalog)
        let readiness = settings.readiness(catalog: catalog)
        self.setup = setup
        self.preset = preset
        self.readiness = readiness
        // A preset's test results belong to the server they were run on: shown only while
        // the setup talks to that server (`AppSettings.presetResultsApply`).
        let resultsApply = preset.map { settings.presetResultsApply($0, catalog: catalog) } ?? false
        banner = ReadinessBanner(readiness, catalog: catalog, measuredAt: settings.measured(for: setup, catalog: catalog)?.measuredAt,
                                 taskResults: preset.flatMap { $0.setup == setup && resultsApply ? $0.taskResults : nil })
        providersNeedingKeys = settings.providersNeedingKeys(catalog: catalog)
        let unknown = catalog.preset(id: settings.presetID) == nil ? settings.presetID : nil
        unknownSetup = unknown
        let presetName = unknown ?? preset?.name ?? "Custom"
        name = settings.roleOverrides.isEmpty || unknown != nil ? presetName : "\(presetName) (custom)"
        let usesCompatible = setup.distinctChoices.contains { $0.provider == .openAICompatible }
        usesCompatibleProvider = usesCompatible
        switch settings.compatibleServer(catalog: catalog) {
        case .success(let s):
            server = usesCompatible ? s : nil
            keyServer = s
            if usesCompatible, s.keyUse == .notOverHTTP(blocksRun: true) {
                serverProblem = ServerKeyText.httpBlocked
            } else if usesCompatible, s.keyUse == .required, let b = s.binding, !b.roundTrips {
                // It needs a key, and no key can be saved or bound to a command for this host.
                serverProblem = ServerKeyText.cannotHoldKey
            } else {
                serverProblem = nil
            }
        case .failure(let e):
            server = nil
            keyServer = nil
            serverProblem = usesCompatible ? e.message : nil
        }
        // Every session the app builds for a model can take a turn back; one only a live
        // session serves cannot run here yet.
        screenLine = ScreenDestination.line(for: setup, compatibleBaseURL: server?.url.absoluteString ?? RuntimeCatalog.localBaseURL.absoluteString,
                                            planWhileTalking: settings.voice.planWhileTalking,
                                            actorCanRetract: catalog.model(setup.actor)?.liveOnly != true,
                                            runWhenUserStopsTalking: settings.voice.runWhenUserStopsTalking,
                                            keepsSessionOpen: settings.keepsSessionOpen)
        var detail = PresetDetail(presetID: preset?.id, catalog: catalog, resultsApply: resultsApply,
                                  readiness: preset.map { settings.readiness(of: $0, catalog: catalog) })
        // A setup that cannot run has no grade anywhere, and never "Ready".
        if let unknown {
            banner.markCannotRun("The setup \"\(unknown)\" is not in the model catalog. Choose a setup.")
            detail = nil // never another setup's card in its place
        } else if let reason = serverProblem {
            // The address field says the reason in full, right above the card.
            banner.markCannotRun(reason, shown: ReadinessBanner.fixAddressLine)
            detail?.cannotRun = true
        }
        // A summary that says nothing leaves the network is not true for a server elsewhere.
        if usesCompatible, server?.kind == .elsewhere { detail?.dropLocalClaims() }
        presetDetail = detail
        actorName = catalog.model(setup.actor)?.displayName ?? setup.actor.modelID
    }

    /// The setup talks to an OpenAI-compatible server: its URL is needed.
    public var needsServerURL: Bool { usesCompatibleProvider }

    /// True if going from `old` to `new` changes anything the snapshot reads: the preset,
    /// role overrides, the OpenAI-compatible server, the measured checks, "Start while I'm
    /// still talking", "Run when I stop talking" or "Keep the session open after a task" (the
    /// screen line), or a key command (which keys are missing).
    public static func isAffected(from old: AppSettings, to new: AppSettings) -> Bool {
        old.presetID != new.presetID || old.roleOverrides != new.roleOverrides
            || old.serverAddresses != new.serverAddresses || old.measuredChecks != new.measuredChecks
            || old.voice.planWhileTalking != new.voice.planWhileTalking || old.keyCommands != new.keyCommands
            || old.voice.runWhenUserStopsTalking != new.voice.runWhenUserStopsTalking || old.keepsSessionOpen != new.keepsSessionOpen
    }
}
