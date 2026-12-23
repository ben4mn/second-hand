import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

private let catalog = ModelCatalog(models: [
    CatalogModel(provider: .anthropic, modelID: "claude-sonnet-5-5", displayName: "Sonnet", vision: true),
    CatalogModel(provider: .gemini, modelID: "gemini-4-live", displayName: "Live", vision: true, liveVideo: true, liveOnly: true),
    CatalogModel(provider: .gemini, modelID: "gemini-3.5-flash-lite", displayName: "Lite", vision: true, coordinateSpace: .pixels, maxImageLongSide: 1024),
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
    let f = ProviderSessionFactory(catalog: bundled, keys: StaticKeyResolver([:]),
                                   endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: URL(string: "http://localhost:11434/v1")!)))
    for preset in bundled.presets {
        if preset.id == "gemini-live" {
            #expect(throws: ModelError.self, "the live actor needs a live session") { try f.makeRoleSessions(for: preset.setup) }
        } else {
            #expect(try f.makeRoleSessions(for: preset.setup).count == ModelRole.allCases.count, "\(preset.id)")
        }
    }
    #expect(bundled.models.allSatisfy { $0.coordinateSpace != nil }, "every bundled model states its coordinate space")
    #expect(bundled.model(ModelChoice(provider: .gemini, modelID: "gemini-4-live"))?.liveOnly == true)
    #expect(f.capabilities(for: ModelChoice(provider: .gemini, modelID: "gemini-3.5-flash-lite")).preferredCoordinates == .norm1000)
    #expect(bundled.models.filter { $0.provider != .openAICompatible }.allSatisfy { !$0.verified }, "cloud latency numbers are estimates")
    #expect(bundled.models.filter { $0.provider == .openAICompatible }.allSatisfy { $0.verified }, "local entries are measured")
    let gemma = try #require(bundled.model(ModelChoice(provider: .openAICompatible, modelID: "gemma4:e4b")))
    #expect(gemma.extraParams == ["reasoning_effort": .string("none")])
    let qwen25 = ModelChoice(provider: .openAICompatible, modelID: "qwen2.5vl:7b")
    #expect(bundled.model(qwen25)?.coordinateSpace == .resizedPixels)
    #expect(f.capabilities(for: qwen25).modelImageResize == .qwen25VL)
    #expect(f.capabilities(for: ModelChoice(provider: .openAICompatible, modelID: "qwen3-vl:4b-instruct")).preferredCoordinates == .norm1000)
    #expect(bundled.presets.contains { $0.id == "local" } && bundled.presets.contains { $0.id == "local-budget" })
}

@Test func smartResizeMatchesOllama() {
    let r = ImageResizeRule.qwen25VL
    #expect(r.resized(CGSize(width: 1280, height: 800)) == CGSize(width: 1288, height: 812))
    #expect(r.resized(CGSize(width: 768, height: 480)) == CGSize(width: 1148, height: 728), "upscaled to the minimum budget")
    let big = r.resized(CGSize(width: 6000, height: 4000))
    #expect(big.width * big.height <= Double(r.maxPixels) && Int(big.width) % 28 == 0)
    #expect(r.resized(.zero) == .zero)
    let caps = ProviderCapabilities(modelImageResize: r)
    #expect(caps.modelPictureSize(for: CGSize(width: 1280, height: 800)) == CGSize(width: 1288, height: 812))
    #expect(ProviderCapabilities().modelPictureSize(for: CGSize(width: 10, height: 10)) == CGSize(width: 10, height: 10))
}

@Test func jsonValueRoundTrips() throws {
    let json = #"{"a":null,"b":true,"c":1.5,"d":"x","e":[1,"y"],"f":{"g":2}}"#
    let v = try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
    #expect(v["b"] == .bool(true) && v["c"] == .number(1.5) && v["e"] == .array([.number(1), .string("y")]))
    let again = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(v))
    #expect(again == v)
    let any = try #require(JSONValue.object(v).foundationValue as? [String: Any])
    #expect(any["a"] is NSNull && any["c"] as? Double == 1.5 && (any["f"] as? [String: Any])?["g"] as? Int == 2)
}

@Test(.timeLimit(.minutes(1)))
func catalogExtraParamsAndResizedLabelsReachTheRequest() async throws {
    let stub = StubHost([.sse(try fixture("chat-completions-stream"))])
    let models = [
        CatalogModel(provider: .openAICompatible, modelID: "gemma4:e4b", displayName: "G", vision: true,
                     extraParams: ["reasoning_effort": .string("none"), "max_tokens": .number(64)]),
        CatalogModel(provider: .openAICompatible, modelID: "qwen2.5vl:7b", displayName: "Q", vision: true, coordinateSpace: .resizedPixels),
    ]
    let f = ProviderSessionFactory(catalog: ModelCatalog(models: models), keys: StaticKeyResolver([:]), environment: stub.environment(),
                                   endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false)))
    let gemma = try f.makeSession(for: models[0].choice)
    var reader = EventReader(gemma)
    try await gemma.start(f.config(for: models[0].choice, role: .watcher, systemPrompt: "S"))
    try await gemma.send(TurnInput(userText: "Done?"))
    _ = await reader.turn()
    let body = try #require(stub.requests.first).json
    #expect(body["reasoning_effort"] as? String == "none")
    #expect(body["max_tokens"] as? Int == 64, "catalog parameters override the client's")

    stub.enqueue(.sse(try fixture("chat-completions-stream")))
    let qwen = try f.makeSession(for: models[1].choice)
    #expect(qwen.capabilities.modelImageResize == .qwen25VL && qwen.capabilities.preferredCoordinates == .pixels)
    var r2 = EventReader(qwen)
    try await qwen.start(f.config(for: models[1].choice, role: .actor, systemPrompt: "S"))
    try await qwen.send(TurnInput(frames: [sentFrame(4, size: CGSize(width: 1280, height: 800))]))
    _ = await r2.turn()
    let msgs = try #require(stub.requests.last?.json["messages"] as? [[String: Any]])
    let label = (msgs[1]["content"] as? [[String: Any]])?.first?["text"] as? String
    #expect(label == "Frame 4 (1288x812 pixels):", "the label states the size the model sees")
}

/// Holo-3.1 answered with prose and JSON on Proving Ground until each turn repeated the format.
@Test(.timeLimit(.minutes(1)))
func turnReminderGoesOnlyToTheNewestActorTurn() async throws {
    let holo = try #require(try ModelCatalog.bundled().models.first { $0.modelID.contains("Holo-3.1-9B") })
    let reminder = try #require(holo.turnReminder)
    #expect(!reminder.contains(/[0-9]/), "Holo copies example coordinates literally, so use placeholders")
    let sse = try fixture("chat-completions-stream")
    let stub = StubHost([.sse(sse), .sse(sse), .sse(sse)])
    let f = ProviderSessionFactory(catalog: ModelCatalog(models: [holo]), keys: StaticKeyResolver([:]), environment: stub.environment(),
                                   endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false)))
    let actor = try f.makeSession(for: holo.choice)
    var reader = EventReader(actor)
    try await actor.start(f.config(for: holo.choice, role: .actor, systemPrompt: "S"))
    for text in ["one", "two"] {
        try await actor.send(TurnInput(userText: text))
        _ = await reader.turn()
    }
    let watcher = try f.makeSession(for: holo.choice)
    var watcherReader = EventReader(watcher)
    try await watcher.start(f.config(for: holo.choice, role: .watcher, systemPrompt: "S"))
    try await watcher.send(TurnInput(userText: "Done?"))
    _ = await watcherReader.turn()

    func userTexts(_ i: Int) throws -> [[String]] {
        let messages = try #require(stub.requests[i].json["messages"] as? [[String: Any]])
        return messages.filter { $0["role"] as? String == "user" }.map { ($0["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }
    }
    #expect(try userTexts(1) == [["User: one"], ["User: two", reminder]])
    #expect(try userTexts(2) == [["User: Done?"]], "classifier roles have their own format")
    #expect(stub.requests[1].json["temperature"] as? Double == 0)
}

// MARK: - One connection per host

private let anthropicModels = ModelCatalog(models: [
    CatalogModel(provider: .anthropic, modelID: "claude-sonnet-5-5", displayName: "Sonnet", vision: true),
    CatalogModel(provider: .anthropic, modelID: "claude-haiku-5-5", displayName: "Haiku", vision: true),
])

private func http(_ s: any ModelSession) -> URLSession? {
    switch s {
    case let a as AnthropicSession: a.core.http.session
    case let o as OpenAIResponsesSession: o.core.http.session
    case let c as OpenAICompatibleSession: c.core.http.session
    default: nil
    }
}

@Test(.timeLimit(.minutes(1)))
func aTasksRoleSessionsShareOneClientPerHostAndPrewarmItOnce() async throws {
    let stub = StubHost()
    var env = stub.environment()
    env.prewarm = true
    let factory = ProviderSessionFactory(catalog: anthropicModels, keys: keys, environment: env,
                                         endpoints: ProviderEndpoints(anthropic: AnthropicOptions(baseURL: stub.baseURL)))
        .sharingConnections()
    let sonnet = ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5"), haiku = ModelChoice(provider: .anthropic, modelID: "claude-haiku-5-5")
    let sessions = try [sonnet, sonnet, haiku, haiku].map { try factory.makeSession(for: $0) }
    let first = try #require(http(sessions[0]))
    #expect(sessions.allSatisfy { http($0) === first }, "actor, planner, watcher and safety use one URLSession, so one connection")
    for (s, role) in zip(sessions, [ModelRole.actor, .planner, .watcher, .safety]) { try await s.start(config(role: role)) }
    for _ in 0..<200 where stub.headCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(stub.headCount == 1, "the shared connection is opened once")
    #expect(factory.connections?.hosts == ["https://\(stub.host):443"])
}

@Test func differentHostsGetTheirOwnClient() throws {
    let a = StubHost(), b = StubHost()
    let factory = ProviderSessionFactory(catalog: anthropicModels, keys: keys, environment: a.environment(),
                                         endpoints: ProviderEndpoints(anthropic: AnthropicOptions(baseURL: a.baseURL),
                                                                      openAI: OpenAIResponsesOptions(baseURL: b.url("v1"))))
        .sharingConnections()
    let claude = try factory.makeSession(for: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5"))
    let gpt = try factory.makeSession(for: ModelChoice(provider: .openAI, modelID: "gpt-6.1-terra"))
    #expect(http(claude) !== http(gpt))
    #expect(factory.connections?.hosts.count == 2)
}

@Test func withoutSharingEverySessionHasItsOwnClient() throws {
    let factory = ProviderSessionFactory(catalog: anthropicModels, keys: keys)
    #expect(factory.connections == nil)
    let one = try factory.makeSession(for: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5"))
    let two = try factory.makeSession(for: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5"))
    #expect(http(one) !== http(two))
}

@Test func aTasksKeysAreReadOncePerAccount() throws {
    final class Counting: APIKeyResolver, @unchecked Sendable {
        let lock = NSLock()
        var reads = 0
        func apiKey(for reference: APIKeyReference) throws -> String? {
            lock.withLock { reads += 1 }
            return reference.keychainAccount == "apikey.anthropic" ? "sk-ant-x" : nil
        }
    }
    let base = Counting()
    let once = OnceKeyResolver(base)
    let anthropic = APIKeyReference(keychainAccount: "apikey.anthropic"), openAI = APIKeyReference(keychainAccount: "apikey.openAI")
    for _ in 0..<4 { #expect(try once.apiKey(for: anthropic) == "sk-ant-x") }
    #expect(base.reads == 1, "the key check and every role session's start share one Keychain read")
    #expect(try once.apiKey(for: openAI) == nil)
    #expect(try once.apiKey(for: openAI) == nil)
    #expect(base.reads == 3, "a missing key is looked up again (it may have been added)")
}

@Test func localNetworkServersAreMarkedLocal() {
    func caps(_ url: String) -> ProviderCapabilities {
        let f = ProviderSessionFactory(catalog: anthropicModels, keys: keys,
                                       endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: URL(string: url)!)))
        return f.capabilities(for: ModelChoice(provider: .openAICompatible, modelID: "m"))
    }
    #expect(caps("http://localhost:11434/v1").isLocal, "a cold model load on this machine may take long")
    #expect(caps("http://127.0.0.1:1234/v1").isLocal)
    #expect(caps("http://[::1]:8080/v1").isLocal)
    for lan in ["http://gpu-box.local:11434/v1", "http://192.168.1.20:11434/v1", "http://10.0.0.5/v1", "http://172.20.1.1/v1",
                "http://169.254.3.4/v1", "http://[fd12:3456::1]:11434/v1", "http://[fe80::1]/v1"] {
        #expect(caps(lan).isLocal, "a model server on the local network loads cold too: \(lan)")
    }
    for remote in ["https://172.32.0.1/v1", "https://8.8.8.8/v1", "https://openrouter.ai/api/v1", "https://[2001:db8::1]/v1"] {
        #expect(!caps(remote).isLocal, "\(remote)")
    }
    #expect(!ProviderSessionFactory(catalog: anthropicModels, keys: keys).capabilities(for: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5")).isLocal)
}

// MARK: - A stalled connection is replaced

private func sharedPair(_ stub: StubHost, staleAfter: Double) throws -> (actor: AnthropicSession, watcher: AnthropicSession, factory: ProviderSessionFactory) {
    var options = SessionOptions()
    options.staleConnectionSeconds = staleAfter
    let factory = ProviderSessionFactory(catalog: anthropicModels, keys: keys, environment: stub.environment(),
                                         endpoints: ProviderEndpoints(anthropic: AnthropicOptions(baseURL: stub.baseURL)),
                                         sessionOptions: options).sharingConnections()
    let actor = try #require(try factory.makeSession(for: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5")) as? AnthropicSession)
    let watcher = try #require(try factory.makeSession(for: ModelChoice(provider: .anthropic, modelID: "claude-haiku-5-5")) as? AnthropicSession)
    return (actor, watcher, factory)
}

/// Review finding: one shared connection can be a shared failure. After a stall, the
/// actor's resend and the other roles get a fresh connection for the host.
@Test func aTimedOutRoleCallCountsAsAStall() {
    #expect(SessionOptions().staleConnectionSeconds < 5, "below the agent's role-call timeout (5 s), so its interrupt replaces the connection")
}

@Test(.timeLimit(.minutes(1)))
func aStalledRequestGetsTheHostAFreshConnection() async throws {
    let stub = StubHost([StubResponse(chunks: [Data("event: ping\ndata: {\"type\":\"ping\"}\n\n".utf8)], holdAfterFirst: 60)])
    let (actor, watcher, _) = try sharedPair(stub, staleAfter: 0.05)
    let before = try #require(http(actor))
    #expect(http(watcher) === before)
    var reader = EventReader(actor)
    try await actor.start(config())
    try await watcher.start(config(role: .watcher))
    try await actor.send(TurnInput(userText: "go"))
    try await Task.sleep(nanoseconds: 200_000_000) // the stream has gone quiet
    await actor.interrupt()
    #expect(await reader.turn().finish?.1 == .interrupted)
    let after = try #require(http(actor))
    #expect(after !== before, "the stalled connection is dropped")
    #expect(http(watcher) === after, "the other roles on the host use the fresh one too")
}

@Test(.timeLimit(.minutes(1)))
func aQuickInterruptKeepsTheConnection() async throws {
    let stub = StubHost([StubResponse(chunks: [Data("event: ping\ndata: {\"type\":\"ping\"}\n\n".utf8)], holdAfterFirst: 60)])
    let (actor, _, _) = try sharedPair(stub, staleAfter: 30)
    let before = try #require(http(actor))
    var reader = EventReader(actor)
    try await actor.start(config())
    try await actor.send(TurnInput(userText: "go"))
    await actor.interrupt() // the user talked over it: nothing wrong with the connection
    _ = await reader.turn()
    #expect(http(actor) === before)
}

@Test(.timeLimit(.minutes(1)))
func aTimeoutBeforeTheStreamRetriesOnAFreshConnection() async throws {
    let stub = StubHost([StubResponse(error: URLError(.timedOut)), .sse(try fixture("anthropic-stream"))])
    let (actor, watcher, _) = try sharedPair(stub, staleAfter: 30)
    let before = try #require(http(actor))
    var reader = EventReader(actor)
    try await actor.start(config())
    try await actor.send(TurnInput(userText: "go"))
    #expect(await reader.turn().finish?.1 == .completed)
    #expect(stub.requests.count == 2)
    #expect(http(actor) !== before && http(watcher) === http(actor), "the retry went out on a fresh connection")
}
