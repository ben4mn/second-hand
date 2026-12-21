import Foundation
import SecondHandProtocol

/// The current setup and everything graded from it. Grading walks the catalog, so the
/// app builds this once per change to the setup instead of on every view read.
public struct SetupSnapshot: Hashable, Sendable {
    public let setup: ModelSetup
    public let preset: CatalogPreset?
    public let readiness: SetupReadiness
    public let banner: ReadinessBanner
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

    public init(settings: AppSettings, catalog: ModelCatalog) {
        let setup = settings.setup(catalog: catalog)
        let preset = settings.preset(catalog: catalog)
        let readiness = settings.readiness(catalog: catalog)
        self.setup = setup
        self.preset = preset
        self.readiness = readiness
        banner = ReadinessBanner(readiness, catalog: catalog, measuredAt: settings.measured(for: setup)?.measuredAt,
                                 taskResults: preset.flatMap { $0.setup == setup ? $0.taskResults : nil })
        providersNeedingKeys = settings.providersNeedingKeys(catalog: catalog)
        let presetName = preset?.name ?? "Custom"
        name = settings.roleOverrides.isEmpty ? presetName : "\(presetName) (custom)"
        screenLine = ScreenDestination.line(for: setup, compatibleBaseURL: settings.compatibleBaseURL,
                                            planWhileTalking: settings.voice.planWhileTalking)
        usesCompatibleProvider = setup.distinctChoices.contains { $0.provider == .openAICompatible }
        presetDetail = PresetDetail(presetID: preset?.id, catalog: catalog)
        actorName = catalog.model(setup.actor)?.displayName ?? setup.actor.modelID
    }

    /// The setup talks to an OpenAI-compatible server: its URL is needed.
    public var needsServerURL: Bool { usesCompatibleProvider }

    /// True if going from `old` to `new` changes anything the snapshot reads: the preset,
    /// role overrides, the OpenAI-compatible server, the measured checks, or "Plan while
    /// I talk" (the screen line).
    public static func isAffected(from old: AppSettings, to new: AppSettings) -> Bool {
        old.presetID != new.presetID || old.roleOverrides != new.roleOverrides
            || old.compatibleBaseURL != new.compatibleBaseURL || old.measuredChecks != new.measuredChecks
            || old.voice.planWhileTalking != new.voice.planWhileTalking
    }
}
