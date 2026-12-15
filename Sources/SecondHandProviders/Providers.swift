import SecondHandCore
import SecondHandProtocol

// Phase 4 adds turn-based providers; Phase 5 adds realtime ones.

/// The model providers a user can bring a key for. Defined in SecondHandProtocol
/// (so `ModelChoice` can name it); re-exported here for existing callers.
public typealias ProviderKind = SecondHandProtocol.ProviderKind
