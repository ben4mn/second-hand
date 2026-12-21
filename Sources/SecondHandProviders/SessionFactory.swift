import Foundation
import SecondHandCore
import SecondHandProtocol

/// Where each provider lives and how it is called.
public struct ProviderEndpoints: Hashable, Sendable {
    public var anthropic: AnthropicOptions
    public var openAI: OpenAIResponsesOptions
    /// Gemini goes through its OpenAI compatibility endpoint in this phase.
    public var gemini: OpenAICompatibleOptions
    /// The user's own OpenAI-compatible server (OpenRouter, Ollama, LM Studio, vLLM).
    public var openAICompatible: OpenAICompatibleOptions?

    public init(anthropic: AnthropicOptions = AnthropicOptions(), openAI: OpenAIResponsesOptions = OpenAIResponsesOptions(),
                gemini: OpenAICompatibleOptions = .gemini, openAICompatible: OpenAICompatibleOptions? = nil) {
        self.anthropic = anthropic
        self.openAI = openAI
        self.gemini = gemini
        self.openAICompatible = openAICompatible
    }
}

/// Builds `ModelSession`s for catalog choices. Coordinate space and picture size come
/// from the catalog entry when it sets them, otherwise from the provider default.
public struct ProviderSessionFactory: Sendable {
    public var catalog: ModelCatalog
    public var keys: any APIKeyResolver
    public var environment: ProviderEnvironment
    public var endpoints: ProviderEndpoints
    public var sessionOptions: SessionOptions
    /// Shared HTTP clients (one per host) for the sessions this factory makes; nil: every
    /// session gets its own `URLSession`.
    public var connections: ProviderConnections?

    public init(catalog: ModelCatalog, keys: any APIKeyResolver = KeychainKeyResolver(), environment: ProviderEnvironment = ProviderEnvironment(),
                endpoints: ProviderEndpoints = ProviderEndpoints(), sessionOptions: SessionOptions = SessionOptions(),
                connections: ProviderConnections? = nil) {
        self.catalog = catalog
        self.keys = keys
        self.environment = environment
        self.endpoints = endpoints
        self.sessionOptions = sessionOptions
        self.connections = connections
    }

    /// This factory with a fresh set of shared connections: the sessions it makes for one
    /// task use one HTTP client per provider host, prewarmed once.
    public func sharingConnections() -> ProviderSessionFactory {
        var f = self
        f.connections = ProviderConnections()
        return f
    }

    /// Provider defaults: Anthropic and OpenAI click in picture pixels; Gemini models
    /// are trained on a 0...1000 grid.
    public static func defaultCapabilities(_ provider: ProviderKind) -> ProviderCapabilities {
        switch provider {
        case .anthropic: AnthropicSession.defaultCapabilities
        case .openAI: OpenAIResponsesSession.defaultCapabilities
        case .gemini: ProviderCapabilities(preferredCoordinates: .norm1000, maxImageLongSide: 1536, supportsPromptCaching: true)
        case .openAICompatible: OpenAICompatibleSession.defaultCapabilities
        }
    }

    /// The base URL sessions for `provider` talk to.
    public func baseURL(for provider: ProviderKind) -> URL? {
        switch provider {
        case .anthropic: endpoints.anthropic.baseURL
        case .openAI: endpoints.openAI.baseURL
        case .gemini: endpoints.gemini.baseURL
        case .openAICompatible: endpoints.openAICompatible?.baseURL
        }
    }

    /// True for a loopback host (this machine): `localhost`, `127.x.x.x`, `::1`.
    public static func isLoopback(_ url: URL?) -> Bool {
        guard var host = url?.host()?.lowercased() else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    public func capabilities(for choice: ModelChoice) -> ProviderCapabilities {
        var caps = Self.defaultCapabilities(choice.provider)
        caps.isLocal = Self.isLoopback(baseURL(for: choice.provider))
        if let m = catalog.model(choice) {
            switch m.coordinateSpace {
            case .pixels: caps.preferredCoordinates = .pixels
            case .norm1000: caps.preferredCoordinates = .norm1000
            case .resizedPixels:
                caps.preferredCoordinates = .pixels
                caps.modelImageResize = m.imageResize ?? .qwen25VL
            case nil: break
            }
            if let s = m.maxImageLongSide { caps.maxImageLongSide = s }
        }
        return caps
    }

    /// A new, unstarted session for `choice`.
    public func makeSession(for choice: ModelChoice) throws -> any ModelSession {
        if catalog.model(choice)?.liveOnly == true {
            throw ModelError(kind: .invalidRequest, message: "\(choice) needs a live session, which is not available yet")
        }
        let caps = capabilities(for: choice)
        var sessionOptions = sessionOptions
        if let m = catalog.model(choice) {
            sessionOptions.extraBody.merge(m.extraParams ?? [:]) { _, model in model }
            sessionOptions.turnReminder = m.turnReminder ?? sessionOptions.turnReminder
        }
        sessionOptions.imageResize = caps.modelImageResize
        switch choice.provider {
        case .anthropic:
            return AnthropicSession(options: endpoints.anthropic, capabilities: caps, keys: keys, environment: environment, sessionOptions: sessionOptions,
                                    connections: connections)
        case .openAI:
            return OpenAIResponsesSession(options: endpoints.openAI, capabilities: caps, keys: keys, environment: environment, sessionOptions: sessionOptions,
                                          connections: connections)
        case .gemini:
            return OpenAICompatibleSession(options: endpoints.gemini, capabilities: caps, keys: keys, environment: environment, sessionOptions: sessionOptions,
                                           connections: connections)
        case .openAICompatible:
            guard let opts = endpoints.openAICompatible else {
                throw ModelError(kind: .invalidRequest, message: "Set a base URL for the OpenAI-compatible provider first")
            }
            return OpenAICompatibleSession(options: opts, capabilities: caps, keys: keys, environment: environment, sessionOptions: sessionOptions,
                                           connections: connections)
        }
    }

    /// One session per role. A role the setup leaves unset gets its own session on the
    /// actor's model (the fallback), so classifier calls never share the actor's history.
    public func makeRoleSessions(for setup: ModelSetup) throws -> [ModelRole: any ModelSession] {
        var out: [ModelRole: any ModelSession] = [:]
        for role in ModelRole.allCases { out[role] = try makeSession(for: setup.choice(for: role)) }
        return out
    }

    /// The `SessionConfig` for a role: key account from the provider, coordinate space
    /// from the capabilities.
    public func config(for choice: ModelChoice, role: ModelRole, systemPrompt: String, maxOutputTokens: Int? = nil) -> SessionConfig {
        SessionConfig(systemPrompt: systemPrompt, modelID: choice.modelID,
                      apiKey: APIKeyReference(keychainAccount: choice.provider.keychainAccount), role: role,
                      coordinateSpace: capabilities(for: choice).preferredCoordinates, maxOutputTokens: maxOutputTokens)
    }
}
