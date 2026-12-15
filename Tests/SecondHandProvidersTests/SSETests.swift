import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

/// Deterministic PRNG so fuzz failures reproduce.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func parseAll(_ bytes: [UInt8]) -> [SSEEvent] {
    var p = SSEParser()
    return p.feed(bytes) + p.finish()
}

/// Feeds `bytes` in random-size chunks (1...max, including single bytes that split
/// UTF-8 characters and CRLF pairs).
func parseChunked(_ bytes: [UInt8], rng: inout SplitMix64, maxChunk: Int) -> [SSEEvent] {
    var p = SSEParser()
    var out: [SSEEvent] = []
    var i = 0
    while i < bytes.count {
        let n = Int.random(in: 1...maxChunk, using: &rng)
        out += p.feed(bytes[i..<min(i + n, bytes.count)])
        i += n
    }
    return out + p.finish()
}

// MARK: - Rules

@Test func dataLinesJoinAndEventsDispatchOnBlankLine() {
    let events = parseAll(Array("event: a\ndata: one\ndata: two\n\ndata: three\n\n".utf8))
    #expect(events == [SSEEvent(event: "a", data: "one\ntwo"), SSEEvent(event: "message", data: "three")])
}

@Test func lineEndingsCRLFAndCR() {
    #expect(parseAll(Array("data: x\r\n\r\ndata: y\r\rdata: z\n\n".utf8)).map(\.data) == ["x", "y", "z"])
}

@Test func commentsAreCountedNotDispatched() {
    var p = SSEParser()
    let events = p.feed(": keep-alive\n\n:ping\n\ndata: real\n\n")
    #expect(events.map(\.data) == ["real"])
    #expect(p.commentCount == 2)
    #expect(p.byteCount == ": keep-alive\n\n:ping\n\ndata: real\n\n".utf8.count)
}

@Test func fieldDetails() {
    // No space after the colon, only one leading space stripped, a field without a
    // colon, unknown fields, id and retry.
    let text = "data:a\ndata:  b\nid: 7\nretry: 1500\nfoo: bar\ndata\n\nretry: x\ndata: c\n\n"
    let events = parseAll(Array(text.utf8))
    #expect(events.count == 2)
    #expect(events[0].data == "a\n b\n")
    #expect(events[0].id == "7" && events[0].retry == 1500)
    #expect(events[1].id == "7", "the last event id carries over")
    #expect(events[1].retry == nil)
}

@Test func eventWithoutDataIsNotDispatched() {
    #expect(parseAll(Array("event: ping\n\nevent: x\nid: 1\n\n".utf8)).isEmpty)
    #expect(parseAll(Array("event:\ndata: d\n\n".utf8)) == [SSEEvent(event: "message", data: "d")])
}

@Test func byteOrderMarkIsDropped() {
    #expect(parseAll([0xEF, 0xBB, 0xBF] + Array("data: x\n\n".utf8)).map(\.data) == ["x"])
}

@Test func finishFlushesAnUnterminatedEvent() {
    var p = SSEParser()
    #expect(p.feed("data: tail").isEmpty)
    #expect(p.finish().map(\.data) == ["tail"])
    var q = SSEParser()
    #expect(q.feed("data: a\n").isEmpty)
    #expect(q.finish().map(\.data) == ["a"])
}

@Test func idWithNulIsIgnored() {
    #expect(parseAll(Array("id: a\u{0}b\ndata: x\n\n".utf8)).first?.id == nil)
}

// MARK: - Fuzz

let allFixtures = ["anthropic-stream", "anthropic-overloaded", "anthropic-max-tokens", "openai-responses-stream", "openai-responses-failed",
                   "openai-responses-incomplete", "openai-error-event", "chat-completions-stream", "chat-completions-error", "chat-completions-malformed"]

@Test(arguments: allFixtures)
func randomChunkSplitsGiveIdenticalEvents(_ name: String) throws {
    let bytes = try fixtureBytes(name)
    let whole = parseAll(bytes)
    #expect(!whole.isEmpty)
    var rng = SplitMix64(state: UInt64(allFixtures.firstIndex(of: name) ?? 0) + 42)
    for round in 0..<200 {
        let maxChunk = [1, 2, 3, 7, 64, 512][round % 6]
        #expect(parseChunked(bytes, rng: &rng, maxChunk: maxChunk) == whole, "\(name) round \(round)")
    }
}

@Test func everySingleSplitPointGivesIdenticalEvents() throws {
    let bytes = try fixtureBytes("chat-completions-stream") // CRLF line endings
    let whole = parseAll(bytes)
    for cut in 1..<bytes.count {
        var p = SSEParser()
        let events = p.feed(bytes[..<cut]) + p.feed(bytes[cut...]) + p.finish()
        #expect(events == whole, "cut at \(cut)")
    }
}

@Test func multiByteCharactersSurviveAnySplit() throws {
    let bytes = try fixtureBytes("anthropic-stream")
    var rng = SplitMix64(state: 7)
    let decoded = parseChunked(bytes, rng: &rng, maxChunk: 1)
    #expect(decoded.contains { $0.data.contains("héllo 👋 世界") })
}

@Test func randomGarbageNeverCrashes() {
    var rng = SplitMix64(state: 99)
    for _ in 0..<300 {
        let len = Int.random(in: 0...400, using: &rng)
        let alphabet: [UInt8] = Array("data: event:id:retry:\r\n:{}\"[DONE] é".utf8) + [0, 0xFF, 0xC3]
        let bytes = (0..<len).map { _ in alphabet.randomElement(using: &rng)! }
        let whole = parseAll(bytes)
        var r2 = rng
        #expect(parseChunked(bytes, rng: &r2, maxChunk: 5) == whole)
    }
}

// MARK: - Decoders over fixtures

func decode(_ name: String, _ decoder: some WireDecoder) throws -> [WireEvent] {
    var d = decoder
    return parseAll(try fixtureBytes(name)).flatMap { d.decode($0) }
}

func text(_ events: [WireEvent]) -> String { events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined() }

@Test func anthropicFixtureDecodes() throws {
    let events = try decode("anthropic-stream", AnthropicDecoder())
    #expect(text(events) == "frame 12\nclick 412,88\ntype \"héllo 👋 世界\"\ndone \"saved\"\n")
    #expect(events.contains(.reasoning("The Save button is at the top right.")))
    #expect(events.contains(.usage(input: 12, output: 1, cacheRead: 2048, cacheWrite: 310)))
    #expect(events.contains(.usage(input: nil, output: 27, cacheRead: nil, cacheWrite: nil)))
    #expect(events.suffix(2) == [.stop(.completed), .done] || events.last == .done)
    #expect(try decode("anthropic-max-tokens", AnthropicDecoder()).contains(.stop(.maxTokens)))
    #expect(text(try decode("anthropic-max-tokens", AnthropicDecoder())) == "YES\nbecause the note")
    let overloaded = try decode("anthropic-overloaded", AnthropicDecoder())
    #expect(overloaded.last == .error(ModelError(kind: .rateLimited, message: "overloaded_error: Overloaded", retryable: true)))
}

@Test func anthropicErrorTypesMap() {
    #expect(AnthropicDecoder.error(type: "rate_limit_error", message: "m").kind == .rateLimited)
    #expect(AnthropicDecoder.error(type: "api_error", message: "m").retryable)
    #expect(AnthropicDecoder.error(type: "authentication_error", message: "m").kind == .auth)
    #expect(AnthropicDecoder.error(type: "invalid_request_error", message: "m").kind == .invalidRequest)
    #expect(AnthropicDecoder.error(type: "weird", message: "m").kind == .provider)
    #expect(AnthropicDecoder.stopReason("model_context_window_exceeded") == .maxTokens)
    #expect(AnthropicDecoder.stopReason("refusal") == .completed)
    var d = AnthropicDecoder()
    #expect(d.decode(SSEEvent(data: "not json")).isEmpty)
    #expect(d.decode(SSEEvent(data: #"{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{"}}"#)).isEmpty)
    #expect(d.decode(SSEEvent(data: #"{"type":"something_new"}"#)).isEmpty)
}

@Test func openAIFixturesDecode() throws {
    let events = try decode("openai-responses-stream", OpenAIResponsesDecoder())
    #expect(text(events) == "frame 7\nclick 320,200\ndone\n")
    #expect(events.contains(.reasoning("Find the button.")))
    #expect(events.contains(.usage(input: 1900, output: 21, cacheRead: 1792, cacheWrite: nil)))
    #expect(events.suffix(2) == [.stop(.completed), .done])
    let failed = try decode("openai-responses-failed", OpenAIResponsesDecoder())
    #expect(failed.last == .error(ModelError(kind: .provider, message: "server_error: The server had an error while processing your request.", retryable: true)))
    #expect(try decode("openai-responses-incomplete", OpenAIResponsesDecoder()).contains(.stop(.maxTokens)))
    #expect(try decode("openai-error-event", OpenAIResponsesDecoder()) == [.error(ModelError(kind: .rateLimited, message: "rate_limit_exceeded: Rate limit reached for requests", retryable: true))])
    #expect(OpenAIResponsesDecoder.error(code: "invalid_image", message: nil).kind == .invalidRequest)
    #expect(OpenAIResponsesDecoder.error(code: "invalid_api_key", message: nil).kind == .invalidRequest)
    #expect(OpenAIResponsesDecoder.error(code: "insufficient_quota", message: nil) == ModelError(kind: .rateLimited, message: "insufficient_quota: Unknown error"))
    #expect(OpenAIResponsesDecoder.error(code: "permission_denied", message: "x").kind == .auth)
    #expect(OpenAIResponsesDecoder.error(code: nil, message: "x").kind == .provider)
}

@Test func chatCompletionsFixturesDecode() throws {
    let events = try decode("chat-completions-stream", ChatCompletionsDecoder())
    #expect(text(events) == "frame 4\nclick 500,300\ndone")
    #expect(events.contains(.reasoning("Looking at the button.")))
    #expect(events.contains(.usage(input: 900, output: 12, cacheRead: 512, cacheWrite: nil)))
    #expect(events.last == .done)
    let err = try decode("chat-completions-error", ChatCompletionsDecoder())
    #expect(err.last == .error(ModelError(kind: .rateLimited, message: "429: Rate limited upstream", retryable: true)))
    var d = ChatCompletionsDecoder()
    let malformed = parseAll(try fixtureBytes("chat-completions-malformed")).flatMap { d.decode($0) }
    #expect(text(malformed) == "click 10,20\n")
    #expect(d.malformed == 1)
    #expect(malformed.last == .done)
    #expect(ChatCompletionsDecoder.error(code: "401", message: "m").kind == .auth)
    #expect(ChatCompletionsDecoder.error(code: "400", message: "m").kind == .invalidRequest)
    #expect(ChatCompletionsDecoder.error(code: "503", message: "m").retryable)
    #expect(ChatCompletionsDecoder.error(code: nil, message: "m") == ModelError(kind: .provider, message: "m"))
    var e = ChatCompletionsDecoder()
    #expect(e.decode(SSEEvent(data: #"{"error":"plain text error"}"#)) == [.error(ModelError(kind: .provider, message: "plain text error"))])
    #expect(e.decode(SSEEvent(data: #"{"choices":[{"delta":{"content":"x"},"finish_reason":"length"}]}"#)) == [.text("x"), .stop(.maxTokens)])
}
