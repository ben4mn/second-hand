import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

private let catalog = ModelCatalog(models: [
    CatalogModel(provider: .anthropic, modelID: "claude-sonnet-5-5", displayName: "Sonnet", vision: true),
    CatalogModel(provider: .gemini, modelID: "gemini-4-live", displayName: "Live", vision: true, liveVideo: true, liveOnly: true),
    CatalogModel(provider: .gemini, modelID: "gemini-3.5-flash-lite", displayName: "Lite", vision: true, coordinates: .pixels, maxImageLongSide: 1024),
])

@Test func factoryBuildsTheRightClientPerProvider() throws {
    let f = ProviderSessionFactory(catalog: catalog, keys: StaticKeyResolver([:]),
                                   endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: URL(string: "http://localhost:11434/v1")!)))
    #expect(try f.makeSession(for: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5")) is AnthropicSession)
    #expect(try f.makeSession(for: ModelChoice(provider: .openAI, modelID: "gpt-6.1-terra")) is OpenAIResponsesSession)
    #expect(try f.makeSession(for: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite")) is OpenAICompatibleSession)
    #expect(try f.makeSession(for: ModelChoice(provider: .openAICompatible, modelID: "llava")) is OpenAICompatibleSession)
    #expect(throws: ModelError.self) { try f.makeSession(for: ModelChoice(provider: .gemini, modelID: "gemini-4-live")) }
    let noCompat = ProviderSessionFactory(catalog: catalog, keys: StaticKeyResolver([:]))
    #expect(throws: ModelError(kind: .invalidRequest, message: "Set a base URL for the OpenAI-compatible provider first")) {
        try noCompat.makeSession(for: ModelChoice(provider: .openAICompatible, modelID: "x"))
    }
}

@Test func capabilitiesComeFromCatalogThenProvider() {
    let f = ProviderSessionFactory(catalog: catalog, keys: StaticKeyResolver([:]))
    let lite = f.capabilities(for: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite"))
    #expect(lite.preferredCoordinates == .pixels && lite.maxImageLongSide == 1024)
    let unknownGemini = f.capabilities(for: ModelChoice(provider: .gemini, modelID: "other"))
    #expect(unknownGemini.preferredCoordinates == .norm1000 && unknownGemini.maxImageLongSide == 1536)
    #expect(ProviderSessionFactory.defaultCapabilities(.anthropic).supportsPromptCaching)
    #expect(!ProviderSessionFactory.defaultCapabilities(.openAICompatible).supportsPromptCaching)
    #expect(ProviderSessionFactory.defaultCapabilities(.openAI).preferredCoordinates == .pixels)
    let session = try? f.makeSession(for: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite"))
    #expect(session?.capabilities.maxImageLongSide == 1024)
}

@Test func roleSessionsAndConfig() throws {
    let f = ProviderSessionFactory(catalog: catalog, keys: StaticKeyResolver([:]))
    let actor = ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5")
    let setup = ModelSetup(actor: actor, watcher: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite"))
    let sessions = try f.makeRoleSessions(for: setup)
    #expect(sessions.count == ModelRole.allCases.count)
    #expect(sessions[.watcher] is OpenAICompatibleSession)
    #expect(sessions[.safety] is AnthropicSession, "unset roles fall back to the actor's model in their own session")
    #expect(sessions[.safety] as AnyObject !== sessions[.actor] as AnyObject)
    let c = f.config(for: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite"), role: .watcher, systemPrompt: "S", maxOutputTokens: 64)
    #expect(c.modelID == "gemini-3.5-flash-lite" && c.role == .watcher && c.systemPrompt == "S" && c.maxOutputTokens == 64)
    #expect(c.coordinateSpace == .pixels)
    #expect(c.apiKey.keychainAccount == ProviderKind.gemini.keychainAccount)
    #expect(f.config(for: actor, role: .actor, systemPrompt: "").coordinateSpace == .pixels)
}

@Test func staticKeys() throws {
    let k = StaticKeyResolver(["a": "b"])
    #expect(try k.apiKey(for: APIKeyReference(keychainAccount: "a")) == "b")
    #expect(try k.apiKey(for: APIKeyReference(keychainAccount: "z")) == nil)
    #expect(KeychainKeyResolver().store.service.isEmpty == false)
}

@Test func bundledCatalogPresetsBuild() throws {
    let bundled = try ModelCatalog.bundled()
    let f = ProviderSessionFactory(catalog: bundled, keys: StaticKeyResolver([:]))
    for preset in bundled.presets {
        if preset.id == "gemini-live" {
            #expect(throws: ModelError.self, "the live actor needs a live session") { try f.makeRoleSessions(for: preset.setup) }
        } else {
            #expect(try f.makeRoleSessions(for: preset.setup).count == ModelRole.allCases.count, "\(preset.id)")
        }
    }
    #expect(bundled.models.allSatisfy { $0.coordinates != nil }, "every bundled model states its coordinate space")
    #expect(bundled.model(ModelChoice(provider: .gemini, modelID: "gemini-4-live"))?.liveOnly == true)
    #expect(f.capabilities(for: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite")).preferredCoordinates == .norm1000)
    #expect(bundled.models.allSatisfy { !$0.verified }, "latency numbers are estimates until measured")
}
