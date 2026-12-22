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

    /// True for a server on this machine or the local network, where a cold model load
    /// can take long: loopback (`localhost`, 127/8, `::1`), private IPv4 (10/8,
    /// 172.16/12, 192.168/16), link-local (169.254/16, `fe80::/10`), unique local IPv6
    /// (`fc00::/7`), and `.local` names.
    public static func isLocalNetwork(_ url: URL?) -> Bool {
        guard var host = url?.host()?.lowercased() else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") { return true }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, host.split(separator: ".").count == 4 {
            switch (octets[0], octets[1]) {
            case (127, _), (10, _), (192, 168), (169, 254): return true
            case (172, let b) where (16...31).contains(b): return true
            default: return false
            }
        }
        if host.contains(":") {
            if host == "::1" { return true }
            let first = host.split(separator: ":", omittingEmptySubsequences: false).first.flatMap { UInt16($0, radix: 16) } ?? 0
            return (first & 0xFE00) == 0xFC00 || (first & 0xFFC0) == 0xFE80
        }
        return false
    }

    public func capabilities(for choice: ModelChoice) -> ProviderCapabilities {
        var caps = Self.defaultCapabilities(choice.provider)
        caps.isLocal = Self.isLocalNetwork(baseURL(for: choice.provider))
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
            if let n = m.historyImages { sessionOptions.maxHistoryImages = min(4, max(0, n)) }
            if let ms = m.hedgeAfterMs { sessionOptions.hedgeAfterMs = max(0, ms) }
            // A model that does not stream says nothing until its whole reply is ready, so it
            // would always look stalled: no copies.
            if !m.streaming { sessionOptions.hedgeAfterMs = 0 }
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
