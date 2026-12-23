import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

private func anthropic(_ stub: StubHost, sleeps: SleepLog = SleepLog(), options: SessionOptions = SessionOptions(),
                       anthropic: AnthropicOptions? = nil, retry: RetryPolicy? = nil) -> AnthropicSession {
    var o = anthropic ?? AnthropicOptions()
    o.baseURL = stub.baseURL
    return AnthropicSession(options: o, keys: keys,
                            environment: retry.map { stub.environment(retry: $0, sleeps: sleeps) } ?? stub.environment(sleeps: sleeps),
                            sessionOptions: options)
}

private func noLeak(_ events: [ModelEvent]) -> Bool {
    !events.errors.contains { $0.message.contains(testKey) || $0.message.contains("SECRET") }
}

// MARK: - Anthropic request

@Test(.timeLimit(.minutes(1)))
func anthropicRequestIsExact() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream"))])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config("claude-sonnet-5-5"))
    try await s.send(TurnInput(userText: "Save the file", frames: [sentFrame()], receipts: [Receipt(seq: 3, outcome: .skippedStale, startedAt: .now(), finishedAt: .now())],
                               notes: [.userInterrupted(.mouse)]))
    _ = await reader.turn()

    let req = try #require(stub.requests.first)
    #expect(req.url.path == "/v1/messages" && req.method == "POST")
    #expect(req.header("x-api-key") == testKey)
    #expect(req.header("anthropic-version") == "2026-10-21")
    #expect(req.header("content-type") == "application/json")
    #expect(req.header("authorization") == nil)
    let body = req.json
    #expect(body["model"] as? String == "claude-sonnet-5-5")
    #expect(body["stream"] as? Bool == true)
    #expect(body["max_tokens"] as? Int == 4096)
    #expect((body["output_config"] as? [String: Any])?["effort"] as? String == "low")
    #expect(body["thinking"] == nil && body["temperature"] == nil)
    let system = try #require(body["system"] as? [[String: Any]])
    #expect(system.count == 1 && system[0]["text"] as? String == "SYSTEM PROMPT")
    #expect((system[0]["cache_control"] as? [String: Any])?["type"] as? String == "ephemeral")
    let messages = try #require(body["messages"] as? [[String: Any]])
    #expect(messages.count == 1 && messages[0]["role"] as? String == "user")
    let content = try #require(messages[0]["content"] as? [[String: Any]])
    #expect(content.count == 3)
    #expect(content[0]["text"] as? String == "Frame 12 (640x400 pixels):")
    let source = try #require(content[1]["source"] as? [String: Any])
    #expect(content[1]["type"] as? String == "image")
    #expect(source["type"] as? String == "base64" && source["media_type"] as? String == "image/png")
    #expect(source["data"] as? String == Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())
    #expect(content[2]["text"] as? String == """
    User: Save the file
    Receipts: #3 stale
    Note: The user moved or clicked the mouse, so your remaining commands were dropped. Look at the new frame before acting.
    """)
    #expect(content.allSatisfy { $0["cache_control"] == nil }, "the current picture leaves the history next turn, so it is not cached")
    #expect(!String(decoding: req.body, as: UTF8.self).contains("\\/"), "no escaped slashes")
}

/// A model that keeps earlier pictures (catalog `historyImages`): the newest turn is cached.
@Test(.timeLimit(.minutes(1)))
func anthropicHistoryIsByteStableAndCached() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream")), .sse(try fixture("anthropic-stream"))])
    let s = anthropic(stub, options: SessionOptions(maxHistoryImages: 2))
    var reader = EventReader(s)
    try await s.start(config())
    let first = TurnInput(userText: "Save", frames: [sentFrame(1)])
    try await s.send(first)
    _ = await reader.turn()
    try await s.send(TurnInput(frames: [sentFrame(2)], receipts: [Receipt(seq: 1, outcome: .ok, startedAt: .now(), finishedAt: .now())]))
    _ = await reader.turn()

    let r1 = stub.requests[0].json, r2 = stub.requests[1].json
    var m1 = try #require(r1["messages"] as? [[String: Any]])
    let m2 = try #require(r2["messages"] as? [[String: Any]])
    #expect(m2.count == 3)
    #expect(m2[1]["role"] as? String == "assistant")
    #expect((m2[1]["content"] as? [[String: Any]])?.first?["text"] as? String == "frame 12\nclick 412,88\ntype \"héllo 👋 世界\"\ndone \"saved\"\n")
    // The first user message is identical except for the moved cache breakpoint.
    var c1 = try #require(m1[0]["content"] as? [[String: Any]])
    c1[c1.count - 1]["cache_control"] = nil
    m1[0]["content"] = c1
    #expect(try JSON.data(m1[0]) == JSON.data(m2[0]))
    #expect(try JSON.data(r1["system"]!) == JSON.data(r2["system"]!))
    let last = try #require((m2[2]["content"] as? [[String: Any]])?.last)
    #expect(last["cache_control"] != nil)
}

@Test(.timeLimit(.minutes(1)))
func anthropicOptionsAreSent() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream"))])
    let s = anthropic(stub, anthropic: AnthropicOptions(effort: nil, thinking: "disabled", cacheTTL: "1h", betas: ["a-beta", "b-beta"]))
    var reader = EventReader(s)
    try await s.start(config(role: .watcher))
    try await s.send(TurnInput(userText: "Done?"))
    _ = await reader.turn()
    let req = try #require(stub.requests.first)
    #expect(req.header("anthropic-beta") == "a-beta,b-beta")
    let body = req.json
    #expect(body["output_config"] == nil)
    #expect((body["thinking"] as? [String: Any])?["type"] as? String == "disabled")
    #expect(body["max_tokens"] as? Int == 1024, "classifier roles get a small cap")
    let system = try #require((body["system"] as? [[String: Any]])?.first)
    #expect((system["cache_control"] as? [String: Any])?["ttl"] as? String == "1h")
    let content = try #require(((body["messages"] as? [[String: Any]])?.first?["content"]) as? [[String: Any]])
    #expect(content.last?["cache_control"] == nil, "stateless roles only cache the system prompt")
}

@Test(.timeLimit(.minutes(1)))
func statelessRolesKeepNoHistory() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-max-tokens")), .sse(try fixture("anthropic-max-tokens"))])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config(role: .safety))
    try await s.send(TurnInput(userText: "one"))
    let events = await reader.turn()
    #expect(events.finish?.1 == .maxTokens)
    try await s.send(TurnInput(userText: "two"))
    _ = await reader.turn()
    #expect((stub.requests[1].json["messages"] as? [[String: Any]])?.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func oldPicturesLeaveHistoryInBatches() async throws {
    let stub = StubHost((0..<6).map { _ in StubResponse.sse("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n") })
    let s = anthropic(stub, options: SessionOptions(maxHistoryImages: 1, maxHistoryTurns: 4))
    var reader = EventReader(s)
    try await s.start(config())
    for i in 1...6 {
        try await s.send(TurnInput(userText: "t\(i)", frames: [sentFrame(UInt64(i))]))
        let e = await reader.turn()
        #expect(e.finish?.1 == .completed)
    }
    func images(_ r: SeenRequest) -> Int {
        ((r.json["messages"] as? [[String: Any]]) ?? []).flatMap { ($0["content"] as? [[String: Any]]) ?? [] }.filter { $0["type"] as? String == "image" }.count
    }
    // Request 3 carries 2 earlier pictures (limit 1, stripped once more than 2 pile up).
    #expect(images(stub.requests[2]) == 3)
    #expect(images(stub.requests[3]) == 2, "stripped down to the newest earlier picture plus the current one")
    let r4 = ((stub.requests[3].json["messages"] as? [[String: Any]]) ?? []).flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
    #expect(r4.contains { ($0["text"] as? String)?.contains("picture no longer shown") == true })
    let r6 = stub.requests[5].json
    let msgs = try #require(r6["messages"] as? [[String: Any]])
    #expect(msgs.count <= 2 * 4 + 1, "history trimmed")
    let texts = msgs.flatMap { ($0["content"] as? [[String: Any]]) ?? [] }.compactMap { $0["text"] as? String }
    #expect(texts.contains("(no output)"), "an empty reply is recorded as a placeholder")
}

// MARK: - Anthropic stream mapping

@Test(.timeLimit(.minutes(1)))
func anthropicStreamMapsToEvents() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream"), chunkSize: 7)])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(events.actionText == "frame 12\nclick 412,88\ntype \"héllo 👋 世界\"\ndone \"saved\"\n")
    #expect(events.thoughts == "The Save button is at the top right.")
    let (usage, reason) = try #require(events.finish)
    #expect(reason == .completed)
    #expect(usage == TokenUsage(inputTokens: 12, outputTokens: 27, cachedInputTokens: 2048, cacheWriteInputTokens: 310))
    #expect((events.firstIndex { if case .actionText = $0 { true } else { false } } ?? .max) < events.count - 1, "text streams before the turn ends")
}

@Test(.timeLimit(.minutes(1)))
func anthropicMidStreamOverloadEndsTheTurnWithAnError() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-overloaded"))])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(events.actionText == "frame 3\n")
    #expect(events.errors == [ModelError(kind: .rateLimited, message: "overloaded_error: Overloaded", retryable: true)])
    #expect(events.finish?.1 == .error)
    #expect(stub.requests.count == 1, "a stream that already started is not retried here")
}

// MARK: - Retry, errors, redaction

@Test(.timeLimit(.minutes(1)))
func rateLimitIsRetriedHonoringRetryAfter() async throws {
    let sleeps = SleepLog()
    let stub = StubHost([.status(429, body: #"{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}"#, headers: ["retry-after": "2"]),
                         .status(529, body: #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#),
                         .sse(try fixture("anthropic-stream"))])
    let s = anthropic(stub, sleeps: sleeps)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(events.finish?.1 == .completed)
    #expect(stub.requests.count == 3)
    #expect(sleeps.all == [2, 1], "retry-after first, then exponential backoff (0.5 × 2)")
    // Each backoff is announced, so the agent does not count it as waiting for a reply.
    let retries = events.compactMap { e -> (ModelError.Kind, Double)? in if case .retrying(let err, let s) = e { (err.kind, s) } else { nil } }
    #expect(retries.map(\.0) == [.rateLimited, .provider] && retries.map(\.1) == [2, 1])
    let firstText = events.firstIndex { if case .actionText = $0 { true } else { false } } ?? -1
    let lastRetry = events.lastIndex { if case .retrying = $0 { true } else { false } } ?? Int.max
    #expect(lastRetry < firstText)
}

@Test(.timeLimit(.minutes(1)))
func aRateLimitThatRunsOutOfRetriesKeepsItsRetryAfter() async throws {
    let stub = StubHost([.status(429, body: #"{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}"#, headers: ["retry-after": "3"])])
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: stub.environment(retry: .none))
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let e = try #require(await reader.turn().errors.first)
    #expect(e.kind == .rateLimited && e.retryAfter == 3, "the agent waits as long before it sends the turn again")
}

@Test(.timeLimit(.minutes(1)))
func serverErrorsGiveUpAfterMaxRetries() async throws {
    let stub = StubHost((0..<4).map { _ in StubResponse.status(503, body: "upstream unavailable", headers: [:]) })
    let sleeps = SleepLog()
    let s = anthropic(stub, sleeps: sleeps)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(events.errors == [ModelError(kind: .provider, message: "HTTP 503: upstream unavailable", retryable: true)])
    #expect(events.finish?.1 == .error)
    #expect(stub.requests.count == 4)
    #expect(sleeps.all == [0.5, 1, 2])
}

@Test(.timeLimit(.minutes(1)))
func authErrorIsNotRetriedAndNeverShowsTheKey() async throws {
    let stub = StubHost([.status(401, body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key: \#(testKey)"}}"#)])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    let e = try #require(events.errors.first)
    #expect(e.kind == .auth && !e.retryable)
    #expect(e.message == "HTTP 401: authentication_error: invalid x-api-key: [redacted]")
    #expect(noLeak(events))
    #expect(!"\(events)".contains(testKey))
    #expect(stub.requests.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func networkErrorsRetryThenFail() async throws {
    let stub = StubHost([StubResponse(error: URLError(.networkConnectionLost)), StubResponse(error: URLError(.badURL))])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(stub.requests.count == 2)
    #expect(events.errors.first?.kind == .network)
    #expect(events.errors.first?.retryable == false)
}

@Test func httpErrorMapping() {
    let k = { (code: Int) in HTTPErrorMapper.error(status: code, body: Data(), secrets: []).kind }
    #expect(k(403) == .auth && k(408) == .network && k(413) == .invalidRequest && k(418) == .provider && k(500) == .provider)
    #expect(HTTPErrorMapper.message(from: Data(#"{"message":"m"}"#.utf8)) == "m")
    #expect(HTTPErrorMapper.message(from: Data(#"{"error":"e"}"#.utf8)) == "e")
    #expect(HTTPErrorMapper.message(from: Data(#"{"error":{"code":"c","message":"m"}}"#.utf8)) == "c: m")
    #expect(HTTPErrorMapper.message(from: Data()) == nil)
    #expect(HTTPErrorMapper.message(from: Data("  \n".utf8)) == nil)
    #expect(HTTPErrorMapper.error(URLError(.cancelled), secrets: []).kind == .cancelled)
    #expect(HTTPErrorMapper.error(URLError(.timedOut), secrets: []).retryable)
}

@Test func retryPolicyDelays() {
    let p = RetryPolicy(maxRetries: 5, baseDelay: 0.5, maxDelay: 3, jitter: 0.2)
    #expect(p.delay(attempt: 0, retryAfter: nil, random: 0) == 0.5)
    #expect(p.delay(attempt: 2, retryAfter: nil, random: 1) == 2.4)
    #expect(p.delay(attempt: 9, retryAfter: nil, random: 0) == 3)
    #expect(p.delay(attempt: 0, retryAfter: 60) == 3, "retry-after is capped")
    #expect(RetryPolicy.none.maxRetries == 0)
}

@Test func redactorRemovesSecretsAndKeyShapes() {
    #expect(Redactor.redact("key=\(testKey) end", secrets: [testKey]) == "key=[redacted] end")
    #expect(Redactor.redact("got sk-proj-abcdefghijklmnop", secrets: []) == "got [redacted]")
    #expect(Redactor.redact("Authorization: Bearer abc.def-ghijklmnop") == "Authorization: Bearer [redacted]")
    #expect(Redactor.redact("x-api-key: 12345678abcd") == "x-api-key: [redacted]")
    #expect(Redactor.redact("AIza" + String(repeating: "x", count: 35)) == "[redacted]")
    #expect(Redactor.redact("short", secrets: ["abc"]) == "short", "secrets under 8 characters are ignored")
}

// MARK: - Lifecycle and cancellation

@Test(.timeLimit(.minutes(1)))
func interruptAbortsTheStreamImmediately() async throws {
    var r = StubResponse.sse(try fixture("anthropic-stream"), chunkSize: 1110) // first chunk ends after the first text delta
    r.holdAfterFirst = 30
    let stub = StubHost([r])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    // Wait for the first streamed text, then interrupt.
    while let e = await reader.next() {
        if case .actionText = e { break }
        if case .textDelta = e { continue }
    }
    let started = Date()
    await s.interrupt()
    let rest = await reader.turn()
    #expect(rest.finish?.1 == .interrupted)
    #expect(Date().timeIntervalSince(started) < 2, "no waiting for the held stream")
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(stub.stopCount >= 1, "the HTTP stream was cancelled")
    // A second interrupt is harmless and the session keeps working.
    await s.interrupt()
    stub.enqueue(.sse(try fixture("anthropic-max-tokens")))
    try await s.send(TurnInput(userText: "again"))
    #expect(await reader.turn().actionText == "YES\nbecause the note")
    let msgs = try #require(stub.requests.last?.json["messages"] as? [[String: Any]])
    #expect(msgs.count == 3, "the interrupted turn stays in history")
}

@Test(.timeLimit(.minutes(1)))
func lifecycleErrors() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream"), chunkSize: 2000)])
    let s = anthropic(stub)
    await #expect(throws: ModelError.self) { try await s.send(TurnInput(userText: "x")) }
    let noKey = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: StaticKeyResolver([:]), environment: stub.environment())
    do {
        try await noKey.start(config())
        Issue.record("start without a key must throw")
    } catch let e as ModelError {
        #expect(e.kind == .auth && e.message == "No API key stored for keychain:apikey.anthropic")
    }
    struct Failing: APIKeyResolver { func apiKey(for reference: APIKeyReference) throws -> String? { throw CancellationError() } }
    let failing = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: Failing(), environment: stub.environment())
    await #expect(throws: ModelError(kind: .auth, message: "Could not read the API key (keychain:apikey.anthropic)")) { try await failing.start(config()) }

    var reader = EventReader(s)
    try await s.start(config())
    var held = StubResponse.sse(try fixture("anthropic-stream"), chunkSize: 100)
    held.holdAfterFirst = 5
    _ = stub.requests
    try await s.send(TurnInput(userText: "x"))
    await #expect(throws: ModelError(kind: .invalidRequest, message: "A turn is already running")) { try await s.send(TurnInput(userText: "y")) }
    _ = await reader.turn()
    await s.close()
    await #expect(throws: ModelError(kind: .invalidRequest, message: "The session is closed")) { try await s.send(TurnInput(userText: "z")) }
    await #expect(throws: ModelError(kind: .invalidRequest, message: "The session is closed")) { try await s.start(config()) }
    #expect(await reader.next() == nil, "events finish after close")
}

@Test(.timeLimit(.minutes(1)))
func streamThatEndsEarly() async throws {
    // Text but no stop event: completed. Nothing at all: a retryable network error.
    let stub = StubHost([.sse("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"click 1,1\"}}\n\n"),
                         .sse(": nothing\n\n")])
    let s = anthropic(stub)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "a"))
    #expect(await reader.turn().finish?.1 == .completed)
    try await s.send(TurnInput(userText: "b"))
    let e = await reader.turn()
    #expect(e.errors == [ModelError(kind: .network, message: "The stream ended before the reply finished", retryable: true)])
}

@Test(.timeLimit(.minutes(1)))
func prewarmOpensTheConnectionAtStart() async throws {
    let stub = StubHost()
    var env = stub.environment()
    env.prewarm = true
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: env)
    try await s.start(config())
    for _ in 0..<200 where stub.headCount == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(stub.headCount == 1)
    #expect(stub.requests.isEmpty)
}

// MARK: - OpenAI Responses

@Test(.timeLimit(.minutes(1)))
func openAIResponsesRequestAndStream() async throws {
    let stub = StubHost([.sse(try fixture("openai-responses-stream"), chunkSize: 5), .sse(try fixture("openai-responses-stream"))])
    let s = OpenAIResponsesSession(options: OpenAIResponsesOptions(baseURL: stub.url("v1"), reasoningEffort: "low"), keys: keys,
                                   environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config("gpt-6.1-terra", account: "apikey.openAI"))
    try await s.send(TurnInput(userText: "Click OK", frames: [sentFrame(7)]))
    let events = await reader.turn()
    #expect(events.actionText == "frame 7\nclick 320,200\ndone\n")
    #expect(events.thoughts == "Find the button.")
    #expect(events.finish?.0 == TokenUsage(inputTokens: 1900, outputTokens: 21, cachedInputTokens: 1792))

    let req = try #require(stub.requests.first)
    #expect(req.url.path == "/v1/responses")
    #expect(req.header("authorization") == "Bearer \(testKey)")
    #expect(req.header("x-api-key") == nil)
    let body = req.json
    #expect(body["model"] as? String == "gpt-6.1-terra")
    #expect(body["stream"] as? Bool == true && body["store"] as? Bool == false)
    #expect(body["max_output_tokens"] as? Int == 4096)
    #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "low")
    #expect((body["prompt_cache_key"] as? String)?.hasPrefix("secondhand-actor-") == true)
    #expect(body["prompt_cache_options"] == nil)
    let input = try #require(body["input"] as? [[String: Any]])
    #expect(input[0]["role"] as? String == "developer")
    #expect((input[0]["content"] as? [[String: Any]])?.first?["text"] as? String == "SYSTEM PROMPT")
    let content = try #require(input[1]["content"] as? [[String: Any]])
    #expect(content.map { $0["type"] as? String } == ["input_text", "input_image", "input_text"])
    #expect(content[1]["image_url"] as? String == "data:image/png;base64,iVBORw==")
    #expect(content[1]["detail"] as? String == "high")
    #expect(content.allSatisfy { $0["prompt_cache_breakpoint"] == nil })

    try await s.send(TurnInput(userText: "next"))
    _ = await reader.turn()
    let input2 = try #require(stub.requests[1].json["input"] as? [[String: Any]])
    #expect(input2.count == 4)
    #expect(input2[2]["role"] as? String == "assistant" && input2[2]["content"] as? String == "frame 7\nclick 320,200\ndone\n")
    #expect(stub.requests[1].json["prompt_cache_key"] as? String == body["prompt_cache_key"] as? String, "stable cache key")
}

@Test(.timeLimit(.minutes(1)))
func openAIExplicitCacheBreakpoints() async throws {
    let stub = StubHost([.sse(try fixture("openai-responses-incomplete"))])
    let s = OpenAIResponsesSession(options: OpenAIResponsesOptions(baseURL: stub.url("v1"), imageDetail: nil, explicitCacheBreakpoints: true,
                                                                   promptCacheKey: "fixed"),
                                   keys: keys, environment: stub.environment(), sessionOptions: SessionOptions(maxHistoryImages: 2))
    var reader = EventReader(s)
    try await s.start(config(account: "apikey.openAI"))
    try await s.send(TurnInput(userText: "x", frames: [sentFrame()]))
    #expect(await reader.turn().finish?.1 == .maxTokens)
    let body = try #require(stub.requests.first).json
    #expect(body["prompt_cache_key"] as? String == "fixed")
    #expect((body["prompt_cache_options"] as? [String: Any])?["mode"] as? String == "explicit")
    let input = try #require(body["input"] as? [[String: Any]])
    #expect(((input[0]["content"] as? [[String: Any]])?.first?["prompt_cache_breakpoint"] as? [String: Any])?["mode"] as? String == "explicit")
    let user = try #require(input[1]["content"] as? [[String: Any]])
    #expect(user.last?["prompt_cache_breakpoint"] != nil)
    #expect(user[1]["detail"] == nil)
}

@Test(.timeLimit(.minutes(1)))
func openAIFailureAndErrorEvents() async throws {
    let stub = StubHost([.sse(try fixture("openai-responses-failed")), .sse(try fixture("openai-error-event"))])
    let s = OpenAIResponsesSession(options: OpenAIResponsesOptions(baseURL: stub.url("v1")), keys: keys, environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config(account: "apikey.openAI"))
    try await s.send(TurnInput(userText: "x"))
    let failed = await reader.turn()
    #expect(failed.errors.first?.kind == .provider && failed.finish?.1 == .error)
    try await s.send(TurnInput(userText: "x"))
    #expect(await reader.turn().errors.first?.kind == .rateLimited)
}

// MARK: - OpenAI-compatible

@Test(.timeLimit(.minutes(1)))
func openAICompatibleRequestAndStream() async throws {
    let stub = StubHost([.sse(try fixture("chat-completions-stream"), chunkSize: 3)])
    let opts = OpenAICompatibleOptions(baseURL: stub.url("api/v1"), imageDetail: "high", reasoningEffort: "low",
                                       extraHeaders: ["X-Title": "Second Hand"])
    let s = OpenAICompatibleSession(options: opts, keys: keys, environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config("vendor/vision-model", account: "apikey.openAICompatible"))
    try await s.send(TurnInput(userText: "Click", frames: [sentFrame(4)]))
    let events = await reader.turn()
    #expect(events.actionText == "frame 4\nclick 500,300\ndone")
    #expect(events.thoughts == "Looking at the button.")
    #expect(events.finish?.0 == TokenUsage(inputTokens: 900, outputTokens: 12, cachedInputTokens: 512))
    #expect(events.finish?.1 == .completed)

    let req = try #require(stub.requests.first)
    #expect(req.url.path == "/api/v1/chat/completions")
    #expect(req.header("authorization") == "Bearer \(testKey)")
    #expect(req.header("x-title") == "Second Hand")
    let body = req.json
    #expect(body["stream"] as? Bool == true && body["max_tokens"] as? Int == 4096)
    #expect((body["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true)
    #expect(body["reasoning_effort"] as? String == "low")
    let messages = try #require(body["messages"] as? [[String: Any]])
    #expect(messages[0]["role"] as? String == "system" && messages[0]["content"] as? String == "SYSTEM PROMPT")
    let content = try #require(messages[1]["content"] as? [[String: Any]])
    #expect(content.map { $0["type"] as? String } == ["text", "image_url", "text"])
    let image = try #require(content[1]["image_url"] as? [String: Any])
    #expect(image["url"] as? String == "data:image/png;base64,iVBORw==" && image["detail"] as? String == "high")
}

@Test(.timeLimit(.minutes(1)))
func localServerWithoutKeyAndEndOfStreamWithoutDone() async throws {
    let stub = StubHost([.sse(#"data: {"choices":[{"delta":{"content":"click 1,2\n"},"finish_reason":"stop"}]}"# + "\n\n"),
                         .sse(try fixture("chat-completions-error"))])
    let opts = OpenAICompatibleOptions(baseURL: stub.url("v1/chat/completions"), requiresKey: false, includeUsage: false)
    let s = OpenAICompatibleSession(options: opts, keys: StaticKeyResolver([:]), environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config("llava", account: "apikey.openAICompatible"))
    try await s.send(TurnInput(userText: "x"))
    let events = await reader.turn()
    #expect(events.actionText == "click 1,2\n" && events.finish?.1 == .completed)
    let req = try #require(stub.requests.first)
    #expect(req.url.path == "/v1/chat/completions")
    #expect(req.header("authorization") == nil)
    #expect(req.json["stream_options"] == nil)
    try await s.send(TurnInput(userText: "y"))
    let err = await reader.turn()
    #expect(err.errors.first?.kind == .rateLimited)
}

@Test func compatibleEndpointJoining() {
    #expect(OpenAICompatibleOptions(baseURL: URL(string: "http://localhost:11434/v1")!).endpoint.absoluteString == "http://localhost:11434/v1/chat/completions")
    #expect(OpenAICompatibleOptions(baseURL: URL(string: "http://localhost:1234/v1/")!).endpoint.absoluteString == "http://localhost:1234/v1/chat/completions")
    #expect(OpenAICompatibleOptions.gemini.endpoint.absoluteString == "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
    #expect(OpenAICompatibleOptions(baseURL: URL(string: "https://x.test/v1/chat/completions")!).endpoint.path == "/v1/chat/completions")
}

// MARK: - Rendering

@Test func turnTextRendering() {
    let issue = ParseIssue(line: 3, text: "type hello", kind: .invalidArguments, message: "needs quotes")
    let input = TurnInput(userText: nil, receipts: [], notes: [.userInterrupted(.keyboard), .userInterrupted(.doubleEscape), .userAnswered("Desktop"),
                                                                 .confirmation(approved: true), .confirmation(approved: false), .parseIssues([issue]), .text("plain")])
    let text = TurnRenderer.text(for: input)
    #expect(text.contains("The user pressed a key"))
    #expect(text.contains("Escape twice"))
    #expect(text.contains("The user answered: Desktop"))
    #expect(text.contains("approved the confirmation"))
    #expect(text.contains("declined the confirmation"))
    #expect(text.contains("line 3 (invalidArguments): type hello"))
    #expect(text.hasSuffix("Note: plain"))
    #expect(TurnRenderer.parts(TurnInput(), includeImages: true, space: .pixels) == [.text("Continue.")])
    let norm = TurnRenderer.parts(TurnInput(frames: [sentFrame(5)]), includeImages: true, space: .norm1000)
    #expect(norm.first == .text("Frame 5:"))
    #expect(norm.count == 2)
    #expect(stableHash("abc") == stableHash("abc") && stableHash("abc") != stableHash("abd"))
}

@Test func voiceInterruptNoteSaysTheUserSpoke() {
    let text = TurnRenderer.text(for: TurnInput(userText: "use the blue folder", notes: [.userInterrupted(.voice)]))
    #expect(text.hasPrefix("User: use the blue folder"))
    #expect(text.contains("Note: The user started speaking while you worked, so your remaining commands were dropped."))
    #expect(!text.contains("mouse") && !text.contains("pressed a key"))
}

/// L2: a held-back command reads as "not run", never as "failed"; real failures still do.
@Test func heldBackReceiptsAreNotFailures() {
    let t = MonotonicInstant(nanoseconds: 1)
    let receipts = [Receipt(seq: 1, outcome: .ok, startedAt: t, finishedAt: t),
                    Receipt(seq: 2, outcome: .failed(reason: "not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies."),
                            startedAt: t, finishedAt: t),
                    Receipt(seq: 3, outcome: .failed(reason: "no change within 3000 ms"), startedAt: t, finishedAt: t)]
    #expect(TurnRenderer.text(for: TurnInput(receipts: receipts)) == """
        Receipts: #1 ok
        #2 not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies.
        #3 failed: no change within 3000 ms
        """)
    #expect(receipts.map(\.isHeldBack) == [false, true, false])
}

/// Review 3, item 9: every turn tells the model where keyboard input goes.
@Test func focusLineIsRendered() {
    let text = TurnRenderer.text(for: TurnInput(receipts: [], notes: [.text("n")], focus: "Claude, text area \"Prompt\""))
    #expect(text == "Keyboard focus: Claude, text area \"Prompt\"\nNote: n")
    #expect(!TurnRenderer.text(for: TurnInput(notes: [.text("n")])).contains("Keyboard focus"), "no line when it is not known")
}
