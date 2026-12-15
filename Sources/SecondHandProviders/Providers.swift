import SecondHandCore
import SecondHandProtocol

// Turn-based providers: `AnthropicSession`, `OpenAIResponsesSession`,
// `OpenAICompatibleSession` (OpenRouter, Gemini, local servers), built by
// `ProviderSessionFactory`. Realtime (live) sessions arrive in Phase 5.

/// The model providers a user can bring a key for. Defined in SecondHandProtocol
/// (so `ModelChoice` can name it); re-exported here for existing callers.
public typealias ProviderKind = SecondHandProtocol.ProviderKind
