import SecondHandCore
import SecondHandProtocol

// Placeholder. Phase 4 adds turn-based providers; Phase 5 adds realtime ones.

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
