import SecondHandCore

/// The model providers a user can bring a key for.
public enum ProviderKind: String, CaseIterable, Sendable, Codable, Identifiable {
    case anthropic
    case openAI
    case gemini
    case openAICompatible

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .gemini: "Gemini"
        case .openAICompatible: "OpenAI-compatible (OpenRouter, etc.)"
        }
    }
}

/// The jobs a model can do in the agent. See docs/model-setups.md.
public enum ModelRole: String, Hashable, Sendable, Codable, CaseIterable {
    /// Sees frames and writes action-language commands. Must be fast and click accurately.
    case actor
    /// Optional stronger model for multi-step plans and recovery after failures.
    case planner
    /// Cheap, fast classifier: task done? action worked? speech is interrupt or new
    /// instruction? dialog important?
    case watcher
    /// Cheap, fast classifier that reviews risky commands (send, delete, pay, post).
    case safety
}

/// One provider + model id. Ids are data (catalog, settings), never hard-coded in logic.
public struct ModelChoice: Hashable, Sendable, Codable, CustomStringConvertible {
    public var provider: ProviderKind
    public var modelID: String

    public init(provider: ProviderKind, modelID: String) {
        self.provider = provider
        self.modelID = modelID
    }

    public var description: String { "\(provider.rawValue)/\(modelID)" }
}

/// Which model plays which role. Unset roles fall back to the actor.
public struct ModelSetup: Hashable, Sendable, Codable {
    public var actor: ModelChoice
    public var planner: ModelChoice?
    public var watcher: ModelChoice?
    public var safety: ModelChoice?

    public init(actor: ModelChoice, planner: ModelChoice? = nil, watcher: ModelChoice? = nil, safety: ModelChoice? = nil) {
        self.actor = actor
        self.planner = planner
        self.watcher = watcher
        self.safety = safety
    }

    /// The model for `role`, falling back to the actor when the role is unset.
    public func choice(for role: ModelRole) -> ModelChoice {
        explicitChoice(for: role) ?? actor
    }

    /// The model set for `role`, or nil if the role falls back to the actor.
    public func explicitChoice(for role: ModelRole) -> ModelChoice? {
        switch role {
        case .actor: actor
        case .planner: planner
        case .watcher: watcher
        case .safety: safety
        }
    }

    /// Every distinct model used by this setup, actor first.
    public var distinctChoices: [ModelChoice] {
        var seen: [ModelChoice] = []
        for r in ModelRole.allCases where !seen.contains(choice(for: r)) { seen.append(choice(for: r)) }
        return seen
    }
}
