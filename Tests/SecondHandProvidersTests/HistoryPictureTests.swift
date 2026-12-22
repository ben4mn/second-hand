import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

// Each request carries the current picture only (earlier pictures made the model slower
// and moved its clicks); earlier turns stay as text. A catalog entry may ask for some.

private let done = "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

private func frame(_ id: UInt64) -> SentFrame { sentFrame(id, data: Data("picture-\(id)".utf8)) }

private func blocks(_ r: SeenRequest, key: String = "messages") -> [[String: Any]] {
    ((r.json[key] as? [[String: Any]]) ?? []).flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
}

private func pictures(_ r: SeenRequest) -> [String] {
    blocks(r).compactMap { ($0["source"] as? [String: Any])?["data"] as? String }
}

@Test func currentPictureOnlyIsTheDefault() {
    #expect(SessionOptions().maxHistoryImages == 0)
}

@Test(.timeLimit(.minutes(1)))
func eachRequestCarriesOnlyTheCurrentPicture() async throws {
    let stub = StubHost((0..<4).map { _ in StubResponse.sse("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"click 1,1\"}}\n\n" + done) })
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config())
    for i in 1...4 {
        try await s.send(TurnInput(userText: i == 1 ? "Save" : nil, frames: [frame(UInt64(i))],
                                   receipts: i == 1 ? [] : [Receipt(seq: i - 1, outcome: .ok, startedAt: .now(), finishedAt: .now())]))
        _ = await reader.turn()
    }
    for (i, r) in stub.requests.enumerated() {
        #expect(pictures(r) == [Data("picture-\(i + 1)".utf8).base64EncodedString()], "request \(i + 1): its own picture, never an earlier one")
    }
    let texts = blocks(stub.requests[3]).compactMap { $0["text"] as? String }
    #expect(texts.filter { $0.hasSuffix("(picture no longer shown).") } == ["Frame 1 (picture no longer shown).", "Frame 2 (picture no longer shown).",
                                                                           "Frame 3 (picture no longer shown)."])
    #expect(texts.contains("User: Save") && texts.contains("Receipts: #2 ok") && texts.filter { $0 == "click 1,1" }.count == 3,
            "earlier turns stay as text: the user's words, the receipts and the replies")
    #expect(await s.core.history.allSatisfy { !$0.includeImages })
}

/// With a text-only history the newest turn's picture is gone next turn, so caching it is
/// wasted: the breakpoint goes on the end of the history, which the next request repeats.
@Test(.timeLimit(.minutes(1)))
func aTextHistoryCachesTheEndOfTheHistory() async throws {
    let stub = StubHost((0..<3).map { _ in StubResponse.sse(try! fixture("anthropic-stream")) })
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config())
    for i in 1...3 {
        try await s.send(TurnInput(userText: "t\(i)", frames: [frame(UInt64(i))]))
        _ = await reader.turn()
    }
    func marks(_ i: Int) -> [String] {
        ((stub.requests[i].json["messages"] as? [[String: Any]]) ?? []).enumerated().flatMap { (n, m) in
            ((m["content"] as? [[String: Any]]) ?? []).filter { $0["cache_control"] != nil }.map { _ in "\(n):\(m["role"] as? String ?? "")" }
        }
    }
    #expect(marks(0).isEmpty, "first turn: only the system prompt is cached")
    #expect(marks(1) == ["1:assistant"], "the end of the history, not the picture")
    #expect(marks(2) == ["3:assistant"])
    for i in 0..<3 {
        let system = try #require((stub.requests[i].json["system"] as? [[String: Any]])?.first)
        #expect(system["cache_control"] != nil)
    }
    // Request 3 repeats request 2's history byte for byte (apart from the moved marker).
    func stripped(_ i: Int, upTo n: Int) throws -> Data {
        var msgs = Array(((stub.requests[i].json["messages"] as? [[String: Any]]) ?? []).prefix(n))
        for k in msgs.indices {
            msgs[k]["content"] = ((msgs[k]["content"] as? [[String: Any]]) ?? []).map { b in var b = b; b["cache_control"] = nil; return b }
        }
        return try JSON.data(msgs)
    }
    #expect(try stripped(1, upTo: 2) == stripped(2, upTo: 2))
}

@Test(.timeLimit(.minutes(1)))
func openAIExplicitBreakpointsMarkTheTextHistory() async throws {
    let stub = StubHost([.sse(try fixture("openai-responses-stream")), .sse(try fixture("openai-responses-stream"))])
    let s = OpenAIResponsesSession(options: OpenAIResponsesOptions(baseURL: stub.url("v1"), explicitCacheBreakpoints: true), keys: keys,
                                   environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config(account: "apikey.openAI"))
    try await s.send(TurnInput(userText: "one", frames: [frame(1)]))
    _ = await reader.turn()
    try await s.send(TurnInput(userText: "two", frames: [frame(2)]))
    _ = await reader.turn()
    func marked(_ i: Int) -> [Bool] {
        ((stub.requests[i].json["input"] as? [[String: Any]]) ?? []).dropFirst().filter { $0["role"] as? String == "user" }.map { m in
            ((m["content"] as? [[String: Any]]) ?? []).contains { $0["prompt_cache_breakpoint"] != nil }
        }
    }
    #expect(marked(0) == [false], "nothing worth caching after the system prompt yet")
    #expect(marked(1) == [true, false], "the newest earlier turn, not the current picture")
    let images = ((stub.requests[1].json["input"] as? [[String: Any]]) ?? []).flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
        .filter { $0["type"] as? String == "input_image" }
    #expect(images.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func theCatalogCanKeepEarlierPictures() async throws {
    let sse = try fixture("chat-completions-stream")
    let stub = StubHost((0..<3).map { _ in StubResponse.sse(sse) })
    let models = [CatalogModel(provider: .openAICompatible, modelID: "likes-history", displayName: "H", vision: true, historyImages: 2),
                  CatalogModel(provider: .openAICompatible, modelID: "too-many", displayName: "T", vision: true, historyImages: 9),
                  CatalogModel(provider: .openAICompatible, modelID: "negative", displayName: "N", vision: true, historyImages: -1)]
    let f = ProviderSessionFactory(catalog: ModelCatalog(models: models), keys: StaticKeyResolver([:]), environment: stub.environment(),
                                   endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false)))
    func kept(_ id: String) throws -> Int {
        let s = try f.makeSession(for: ModelChoice(provider: .openAICompatible, modelID: id))
        return (s as? OpenAICompatibleSession)?.core.options.maxHistoryImages ?? -1
    }
    #expect(try kept("too-many") == 4 && kept("negative") == 0 && kept("unknown") == 0, "0 to 4")
    let s = try f.makeSession(for: models[0].choice)
    var reader = EventReader(s)
    try await s.start(f.config(for: models[0].choice, role: .actor, systemPrompt: "S"))
    for i in 1...3 {
        try await s.send(TurnInput(userText: "t\(i)", frames: [frame(UInt64(i))]))
        _ = await reader.turn()
    }
    let urls = ((stub.requests[2].json["messages"] as? [[String: Any]]) ?? []).flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
        .compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String }
    #expect(urls.count == 3, "two earlier pictures and the current one")
    #expect(urls.last == "data:image/png;base64," + Data("picture-3".utf8).base64EncodedString())
}
