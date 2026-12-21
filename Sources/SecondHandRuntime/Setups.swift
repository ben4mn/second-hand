import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders

/// The catalog the app and CLI use: the bundled catalog (plus the user's override
/// file) with the runtime's extra presets added where the catalog has none.
public enum RuntimeCatalog {
    /// Default base URL for an OpenAI-compatible server (Ollama).
    public static let localBaseURL = URL(string: "http://localhost:11434/v1")!

    /// Presets added on top of the catalog: a turn-based Gemini setup (the catalog's
    /// Gemini preset needs a live session, which does not exist yet).
    public static let extraPresets: [CatalogPreset] = [
        CatalogPreset(id: "gemini", name: "Gemini",
                      summary: "Gemini 4 Hydrogen drives turn by turn; Flash-Lite checks and reviews.",
                      setup: ModelSetup(actor: ModelChoice(provider: .gemini, modelID: "gemini-4-hydrogen"),
                                        watcher: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite"),
                                        safety: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite"))),
    ]

    public static func load(overrideURL: URL? = ModelCatalog.defaultOverrideURL) throws -> ModelCatalog {
        withExtras(try ModelCatalog.load(overrideURL: overrideURL))
    }

    public static func withExtras(_ catalog: ModelCatalog) -> ModelCatalog {
        let missing = extraPresets.filter { catalog.preset(id: $0.id) == nil }
        return catalog.merging(ModelCatalog(version: catalog.version, presets: missing))
    }

    /// True if the preset can run with this build (its actor is not live-only).
    public static func isRunnable(_ preset: CatalogPreset, catalog: ModelCatalog) -> Bool {
        isRunnable(preset.setup, catalog: catalog)
    }

    public static func isRunnable(_ setup: ModelSetup, catalog: ModelCatalog) -> Bool {
        !ModelRole.allCases.contains { catalog.model(setup.choice(for: $0))?.liveOnly == true }
    }
}

/// Turns `--setup` values (a preset id or name, or a JSON file) into a `ModelSetup`.
public enum SetupResolver {
    public static func resolve(_ value: String, catalog: ModelCatalog, fileManager: FileManager = .default) throws -> (setup: ModelSetup, name: String) {
        let key = slug(value)
        if let p = catalog.presets.first(where: { slug($0.id) == key || slug($0.name) == key }) {
            return (p.setup, p.id)
        }
        let path = (value as NSString).expandingTildeInPath
        if path.hasSuffix(".json") || fileManager.fileExists(atPath: path) {
            guard let data = fileManager.contents(atPath: path) else {
                throw RuntimeError("Setup file not found: \(value)")
            }
            return (try decode(data), (path as NSString).lastPathComponent)
        }
        let ids = catalog.presets.map(\.id).joined(separator: ", ")
        throw RuntimeError("Unknown setup \"\(value)\". Use a preset (\(ids)) or a path to a setup .json file.")
    }

    /// The server address the `--setup` value carries: a catalog preset's `baseURL`, or
    /// that of a preset in a setup file. Nil for a bare `ModelSetup` or none set.
    public static func serverAddress(for value: String, catalog: ModelCatalog, fileManager: FileManager = .default) -> String? {
        let key = slug(value)
        if let p = catalog.presets.first(where: { slug($0.id) == key || slug($0.name) == key }) { return p.baseURL }
        let path = (value as NSString).expandingTildeInPath
        guard let data = fileManager.contents(atPath: path) else { return nil }
        if (try? JSONDecoder().decode(ModelSetup.self, from: data)) != nil { return nil }
        return (try? JSONDecoder().decode(CatalogPreset.self, from: data))?.baseURL
    }

    /// A setup file is a `ModelSetup` (`{"actor": {...}, "watcher": {...}}`) or a
    /// preset (`{"id": ..., "setup": {...}}`).
    public static func decode(_ data: Data) throws -> ModelSetup {
        let decoder = JSONDecoder()
        if let s = try? decoder.decode(ModelSetup.self, from: data) { return s }
        if let p = try? decoder.decode(CatalogPreset.self, from: data) { return p.setup }
        struct Wrapped: Decodable { var setup: ModelSetup }
        if let w = try? decoder.decode(Wrapped.self, from: data) { return w.setup }
        throw RuntimeError("Setup file is not a model setup: expected {\"actor\": {\"provider\": ..., \"modelID\": ...}}")
    }

    static func slug(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

// MARK: - Keys

extension ProviderKind {
    /// Environment variable the CLI reads this provider's key from.
    public var environmentVariable: String {
        switch self {
        case .anthropic: "ANTHROPIC_API_KEY"
        case .openAI: "OPENAI_API_KEY"
        case .gemini: "GEMINI_API_KEY"
        case .openAICompatible: "SH_OPENAI_COMPAT_API_KEY"
        }
    }

    /// Where the user gets a key (shown in onboarding and settings).
    public var keyHelpURL: URL? {
        switch self {
        case .anthropic: URL(string: "https://console.anthropic.com/settings/keys")
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .gemini: URL(string: "https://aistudio.google.com/apikey")
        case .openAICompatible: nil
        }
    }
}

/// Reads keys from environment variables (`ANTHROPIC_API_KEY`, ...).
public struct EnvironmentKeyResolver: APIKeyResolver {
    public let environment: [String: String]
    /// The one server `SH_OPENAI_COMPAT_API_KEY` belongs to: the server the same person
    /// named with `--base-url` or `SH_OPENAI_COMPAT_BASE_URL`, else the default address.
    /// Nil: that key is never given.
    public let compatibleServer: ServerBinding?

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, compatibleServer: ServerBinding? = nil) {
        self.environment = environment
        self.compatibleServer = compatibleServer
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        // The OpenAI-compatible key is asked for under its server's account
        // (`ServerBoundKeys`): only the server the key was named for gets it.
        if ProviderKind.owning(account: reference.keychainAccount) == .openAICompatible,
           reference != compatibleServer?.keyReference {
            return nil
        }
        guard let kind = ProviderKind.owning(account: reference.keychainAccount),
              let v = environment[kind.environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty
        else { return nil }
        return v
    }
}

/// Tries each resolver in order; the first non-empty key wins. A resolver that throws
/// (for example a locked Keychain) is skipped.
public struct ChainedKeyResolver: APIKeyResolver {
    public let resolvers: [any APIKeyResolver]
    public init(_ resolvers: [any APIKeyResolver]) { self.resolvers = resolvers }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        for r in resolvers {
            if let k = try? r.apiKey(for: reference), !k.isEmpty { return k }
        }
        return nil
    }

}

extension OpenAICompatibleOptions {
    /// Options for a user-given base URL. Only a server elsewhere needs a key: one on this
    /// Mac or on the local network may go without (`ServerKind`).
    public static func custom(_ url: URL) -> OpenAICompatibleOptions {
        OpenAICompatibleOptions(baseURL: url, requiresKey: ServerKind.of(url) == .elsewhere)
    }
}
