import Foundation
import SecondHandCore

/// How well a model turns "click the Save button" into the right pixel.
/// A is best. Comparable: `A < B < C` (lower is better).
public enum GroundingTier: String, Hashable, Sendable, Codable, Comparable, CaseIterable {
    case A, B, C

    public static func < (l: GroundingTier, r: GroundingTier) -> Bool {
        allCases.firstIndex(of: l)! < allCases.firstIndex(of: r)!
    }
}

/// Rough price class.
public enum CostHint: String, Hashable, Sendable, Codable, CaseIterable {
    case low, medium, high
}

/// Catalog facts about one model. Numbers are unverified until the bench measures them.
public struct CatalogModel: Hashable, Sendable, Codable {
    public var provider: ProviderKind
    public var modelID: String
    public var displayName: String
    /// Accepts images.
    public var vision: Bool
    /// Accepts continuous video in a live session.
    public var liveVideo: Bool
    /// Accepts streamed audio in a live session.
    public var liveAudio: Bool
    /// Streams output tokens. Without it nothing runs until the whole turn is done.
    public var streaming: Bool
    /// Typical time to first token, in ms (nil: unknown).
    public var firstTokenMs: Int?
    /// Grounding (click accuracy) tier (nil: unknown).
    public var grounding: GroundingTier?
    public var recommendedRoles: [ModelRole]
    public var cost: CostHint
    public var notes: String
    /// False until our bench measured `firstTokenMs` and `grounding`.
    public var verified: Bool
    /// The coordinates this model answers in (nil: the provider default). Measured:
    /// several local models answer in 0...1000 even when asked for pixels.
    public var coordinateSpace: ModelCoordinateSpace?
    /// For `resizedPixels`: how the server resizes pictures (nil: `ImageResizeRule.qwen25VL`).
    public var imageResize: ImageResizeRule?
    /// Largest picture side worth sending (nil: the provider default).
    public var maxImageLongSide: Int?
    /// Only reachable through a realtime (live) session, not turn by turn.
    public var liveOnly: Bool?
    /// Extra top-level request parameters for this model, merged into every request
    /// (e.g. `{"reasoning_effort": "none"}` for Gemma 4 on Ollama).
    public var extraParams: [String: JSONValue]?
    /// Text added to the end of the newest actor turn only, never kept in history. For
    /// small models that drift from the system prompt's reply format.
    public var turnReminder: String?
    /// Earlier pictures kept in actor and planner requests, 0 to 4 (nil: 0, the current
    /// picture only). For a model that works better seeing a few earlier screens.
    public var historyImages: Int?
    /// Milliseconds without output before an identical copy of a request goes out (a third
    /// at 2.5 times as long); 0 switches copies off for this model (nil: 1200). Never on a
    /// local server.
    public var hedgeAfterMs: Int?

    public var choice: ModelChoice { ModelChoice(provider: provider, modelID: modelID) }

    public init(provider: ProviderKind, modelID: String, displayName: String, vision: Bool, liveVideo: Bool = false,
                liveAudio: Bool = false, streaming: Bool = true, firstTokenMs: Int? = nil, grounding: GroundingTier? = nil,
                recommendedRoles: [ModelRole] = [], cost: CostHint = .medium, notes: String = "", verified: Bool = false,
                coordinateSpace: ModelCoordinateSpace? = nil, imageResize: ImageResizeRule? = nil, maxImageLongSide: Int? = nil,
                liveOnly: Bool? = nil, extraParams: [String: JSONValue]? = nil, turnReminder: String? = nil,
                historyImages: Int? = nil, hedgeAfterMs: Int? = nil) {
        self.historyImages = historyImages
        self.hedgeAfterMs = hedgeAfterMs
        self.provider = provider
        self.modelID = modelID
        self.displayName = displayName
        self.vision = vision
        self.liveVideo = liveVideo
        self.liveAudio = liveAudio
        self.streaming = streaming
        self.firstTokenMs = firstTokenMs
        self.grounding = grounding
        self.recommendedRoles = recommendedRoles
        self.cost = cost
        self.notes = notes
        self.verified = verified
        self.coordinateSpace = coordinateSpace
        self.imageResize = imageResize
        self.maxImageLongSide = maxImageLongSide
        self.liveOnly = liveOnly
        self.extraParams = extraParams
        self.turnReminder = turnReminder
    }
}

/// End-to-end evidence for a whole preset: how many real test tasks it passed.
/// It belongs to the preset because it depends on every role together. Update it
/// whenever the suite is rerun.
public struct TaskResults: Hashable, Sendable, Codable {
    /// Which suite, e.g. "proving-ground".
    public var suite: String
    public var passed: Int
    public var total: Int
    /// ISO date of the run, e.g. "2026-12-14".
    public var date: String
    /// Frame -> first command p50 over those runs, ms (nil: not measured).
    public var firstCommandP50Ms: Int?

    public init(suite: String, passed: Int, total: Int, date: String, firstCommandP50Ms: Int? = nil) {
        self.suite = suite
        self.passed = passed
        self.total = total
        self.date = date
        self.firstCommandP50Ms = firstCommandP50Ms
    }
}

/// A named, recommended setup.
public struct CatalogPreset: Hashable, Sendable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    public var setup: ModelSetup
    /// Shown next to the preset, e.g. "may be slow or inaccurate".
    public var warning: String?
    /// Flagged as weak: graded at most C until a measurement replaces the catalog estimate.
    public var weak: Bool?
    /// Optional end-to-end evidence; see `TaskResults`.
    public var taskResults: TaskResults?
    /// The server this preset's OpenAI-compatible models talk to (`http` or `https`, with
    /// a host), e.g. `https://gateway.example.com/v1`. Bundled presets leave it unset; a
    /// preset in the user's override file may set it. When set it is used instead of the
    /// app's global server address (a `--base-url` flag or the environment variable still
    /// win in the CLI). A preset never carries a key or a key command.
    public var baseURL: String?

    public init(id: String, name: String, summary: String, setup: ModelSetup, warning: String? = nil, weak: Bool? = nil,
                taskResults: TaskResults? = nil, baseURL: String? = nil) {
        self.id = id
        self.name = name
        self.summary = summary
        self.setup = setup
        self.warning = warning
        self.weak = weak
        self.taskResults = taskResults
        self.baseURL = baseURL
    }
}

/// Known models and presets. Bundled as `Resources/model-catalog.json`; a user
/// override file (same format, partial is fine) is merged on top so the catalog
/// can change without a new build.
public struct ModelCatalog: Hashable, Sendable, Codable {
    public var version: Int
    public var models: [CatalogModel]
    public var presets: [CatalogPreset]

    public init(version: Int = 1, models: [CatalogModel] = [], presets: [CatalogPreset] = []) {
        self.version = version
        self.models = models
        self.presets = presets
    }

    public enum LoadError: Error, Hashable, Sendable { case missingResource }

    /// The catalog shipped in the app.
    public static func bundled() throws -> ModelCatalog {
        guard let url = Bundle.module.url(forResource: "model-catalog", withExtension: "json") else {
            throw LoadError.missingResource
        }
        return try decode(Data(contentsOf: url))
    }

    public static func decode(_ data: Data) throws -> ModelCatalog {
        try JSONDecoder().decode(ModelCatalog.self, from: data)
    }

    /// `~/Library/Application Support/SecondHand/model-catalog.json`.
    public static var defaultOverrideURL: URL {
        URL.applicationSupportDirectory.appending(path: "SecondHand/model-catalog.json")
    }

    /// The bundled catalog merged with the override file, if it exists.
    /// A malformed override throws, so the UI can say so instead of silently ignoring it.
    public static func load(overrideURL: URL? = defaultOverrideURL) throws -> ModelCatalog {
        let base = try bundled()
        guard let url = overrideURL, FileManager.default.fileExists(atPath: url.path) else { return base }
        return base.merging(try decode(Data(contentsOf: url)))
    }

    /// Entries in `override` replace entries with the same provider+modelID (models)
    /// or id (presets); new entries are appended. Order of the base is kept.
    public func merging(_ override: ModelCatalog) -> ModelCatalog {
        var merged = self
        merged.version = max(version, override.version)
        for m in override.models {
            if let i = merged.models.firstIndex(where: { $0.choice == m.choice }) { merged.models[i] = m } else { merged.models.append(m) }
        }
        for p in override.presets {
            if let i = merged.presets.firstIndex(where: { $0.id == p.id }) { merged.presets[i] = p } else { merged.presets.append(p) }
        }
        return merged
    }

    public func model(_ choice: ModelChoice) -> CatalogModel? {
        models.first { $0.choice == choice }
    }

    public func preset(id: String) -> CatalogPreset? {
        presets.first { $0.id == id }
    }
}
