import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

// Hedged requests: when a streamed call has delivered nothing after `hedgeAfterMs`, an
// identical copy goes out, and a third later; the first copy with real output wins. The
// hedge timer is a `HedgeClock`, so these tests never wait for the hedge delays.

/// An Anthropic reply with `text` split into `pieces` deltas and its own token counts.
private func reply(_ text: String, pieces: Int = 1, input: Int = 10) -> String {
    let size = max(1, (text.count + pieces - 1) / pieces)
    let chunks = stride(from: 0, to: text.count, by: size).map { i -> String in
        let start = text.index(text.startIndex, offsetBy: i)
        return String(text[start..<(text.index(start, offsetBy: size, limitedBy: text.endIndex) ?? text.endIndex)])
    }
    var sse = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":\(input),\"output_tokens\":1}}}\n\n"
    for c in chunks {
        sse += "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"\(c)\"}}\n\n"
    }
    sse += "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":\(input + 1)}}\n\n"
    sse += "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
    return sse
}

private func session(_ stub: StubHost, clock: HedgeClock, retry: RetryPolicy = .none, options: SessionOptions = SessionOptions()) -> AnthropicSession {
    AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: stub.environment(retry: retry, hedges: clock),
                     sessionOptions: options)
}

/// Waits until the hedge timer is waiting, then lets it fire.
private func fireHedge(_ clock: HedgeClock) async {
    #expect(await eventually { clock.pending > 0 }, "the hedge timer is waiting")
    clock.fire()
}

private func requests(_ events: [ModelEvent]) -> Int? { events.finish?.0.requestsSent }

// MARK: - When copies go out

@Test func hedgeDelaysFollowTheServerAndTheSetting() {
    let remote = URL(string: "https://gateway-fast.example.com/v1")!
    #expect(SessionCore.hedgeDelays(hedgeAfterMs: 1200, server: remote) == [1200, 3000], "a copy at 1.2 s, a third at 3 s")
    #expect(SessionCore.hedgeDelays(hedgeAfterMs: 800, server: remote) == [800, 2000], "the third at 2.5 times the delay")
    #expect(SessionCore.hedgeDelays(hedgeAfterMs: 0, server: remote).isEmpty, "0 switches it off")
    #expect(SessionCore.hedgeDelays(hedgeAfterMs: -5, server: remote).isEmpty)
    for local in ["http://localhost:11434/v1", "http://127.0.0.1:1234/v1", "http://[::1]:8080/v1", "http://gpu-box.local:11434/v1",
                  "http://192.168.1.20:11434/v1"] {
        #expect(SessionCore.hedgeDelays(hedgeAfterMs: 1200, server: URL(string: local)!).isEmpty, "one machine serves one request at a time: \(local)")
    }
    #expect(SessionOptions().hedgeAfterMs == 1200)
}

@Test(.timeLimit(.minutes(1)))
func aFastReplySendsNoCopy() async throws {
    let clock = HedgeClock()
    let stub = StubHost([.sse(reply("click 1,1"))])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(events.actionText == "click 1,1" && events.finish?.1 == .completed)
    #expect(requests(events) == 1)
    #expect(await eventually { clock.pending == 0 }, "the hedge timer is stopped when the reply arrives")
    #expect(clock.fire() == false)
    #expect(stub.requests.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aSilentRequestGetsACopyAtTheHedgeTimeAndTheCopyWins() async throws {
    let clock = HedgeClock()
    let silent = StubGate()
    let stub = StubHost([.sse(reply("click 9,9", input: 99)).gated(silent), .sse(reply("click 2,2", input: 22))])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go", frames: [sentFrame()]))
    #expect(await eventually { stub.requests.count == 1 && clock.pending == 1 })
    #expect(clock.requested == [1.2], "the copy waits for the hedge time")
    clock.fire()
    let events = await reader.turn()
    #expect(events.actionText == "click 2,2", "the copy's reply, once")
    #expect(events.errors.isEmpty && events.finish?.1 == .completed)
    let usage = try #require(events.finish?.0)
    #expect(usage.inputTokens == 22 && usage.outputTokens == 23, "the winner's token counts")
    #expect(usage.requestsSent == 2)
    #expect(stub.requests.count == 2)
    #expect(stub.requests[0].body == stub.requests[1].body, "an identical request")
    #expect(stub.requests[0].headers == stub.requests[1].headers)
    #expect(await eventually { stub.stopCount >= 1 }, "the first request is cancelled")
    #expect(await eventually { clock.pending == 0 }, "no third copy is waiting")
    silent.open()
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(stub.requests.count == 2)
}

@Test(.timeLimit(.minutes(1)))
func whenBothAnswerOnlyTheEarlierReplyIsDelivered() async throws {
    let clock = HedgeClock()
    let first = StubGate(), second = StubGate()
    let stub = StubHost([.sse(reply("click 1,1 then done", pieces: 4), chunkSize: 40, delay: 0.002).gated(first),
                         .sse(reply("click 2,2 then done", pieces: 4), chunkSize: 40, delay: 0.002).gated(second)])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 2 })
    second.open()
    var events: [ModelEvent] = []
    while let e = await reader.next() {
        events.append(e)
        if case .actionText = e { break }
    }
    first.open() // too late: the first request was cancelled when the copy won
    events += await reader.turn()
    #expect(events.actionText == "click 2,2 then done")
    #expect(events.filter { if case .turnFinished = $0 { true } else { false } }.count == 1, "exactly one reply")
    #expect(requests(events) == 2)
}

@Test(.timeLimit(.minutes(1)))
func simultaneousRepliesNeverMix() async throws {
    for _ in 0..<5 {
        let clock = HedgeClock()
        let gate = StubGate()
        let a = "click 1,1 then type one", b = "click 2,2 then type two"
        let stub = StubHost([.sse(reply(a, pieces: 6), chunkSize: 30, delay: 0.001).gated(gate),
                             .sse(reply(b, pieces: 6), chunkSize: 30, delay: 0.001).gated(gate)])
        let s = session(stub, clock: clock)
        var reader = EventReader(s)
        try await s.start(config())
        try await s.send(TurnInput(userText: "go"))
        await fireHedge(clock)
        #expect(await eventually { stub.requests.count == 2 })
        gate.open() // both answer at once
        let events = await reader.turn()
        #expect(events.actionText == a || events.actionText == b, "one whole reply, never parts of both: \(events.actionText)")
        #expect(events.finish?.1 == .completed)
    }
}

@Test(.timeLimit(.minutes(1)))
func anEmptyRoleEventDoesNotWin() async throws {
    let clock = HedgeClock()
    let roleOnly = Data((#"data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}"# + "\n\n").utf8)
    let stub = StubHost([StubResponse(chunks: [roleOnly], holdAfterFirst: 60), .sse(try fixture("chat-completions-stream"))])
    let opts = OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false)
    let s = OpenAICompatibleSession(options: opts, keys: StaticKeyResolver([:]), environment: stub.environment(retry: .none, hedges: clock))
    var reader = EventReader(s)
    try await s.start(config("vendor/vision-model", account: "apikey.openAICompatible"))
    try await s.send(TurnInput(userText: "Click"))
    #expect(await eventually { stub.requests.count == 1 })
    await fireHedge(clock) // the first stream opened, but said nothing yet
    let events = await reader.turn()
    #expect(events.actionText == "frame 4\nclick 500,300\ndone", "the copy wins")
    #expect(requests(events) == 2)
    #expect(await eventually { stub.stopCount >= 1 }, "the stalled stream is cancelled")
}

@Test(.timeLimit(.minutes(1)))
func anErrorBeforeTheWinnerDoesNotFailTheCall() async throws {
    let clock = HedgeClock()
    let first = StubGate(), second = StubGate()
    let stub = StubHost([StubResponse.status(500, body: "upstream reset").gated(first), .sse(reply("click 2,2")).gated(second)])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 2 })
    first.open() // fails while the copy is still out
    try await Task.sleep(nanoseconds: 50_000_000)
    second.open()
    let events = await reader.turn()
    #expect(events.errors.isEmpty, "no error while another copy could still answer")
    #expect(events.actionText == "click 2,2" && events.finish?.1 == .completed)
    #expect(requests(events) == 2)
}

@Test(.timeLimit(.minutes(1)))
func aFailureWithNothingElseOutFailsAtOnce() async throws {
    let clock = HedgeClock()
    let stub = StubHost([.status(400, body: #"{"type":"error","error":{"type":"invalid_request_error","message":"bad"}}"#)])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    let events = await reader.turn()
    #expect(events.errors.map(\.kind) == [.invalidRequest] && events.finish?.1 == .error, "as before: no waiting for a copy")
    #expect(await eventually { clock.pending == 0 })
    #expect(stub.requests.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func whenEveryCopyFailsTheFirstErrorSurfaces() async throws {
    let clock = HedgeClock()
    let gates = [StubGate(), StubGate(), StubGate()]
    let stub = StubHost([StubResponse.status(503, body: "first copy").gated(gates[0]),
                         StubResponse.status(502, body: "second copy").gated(gates[1]),
                         StubResponse.status(500, body: "third copy").gated(gates[2])])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 2 })
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 3 })
    #expect(clock.requested == [1.2, 1.8], "copies at 1.2 s and 3 s")
    try await Task.sleep(nanoseconds: 20_000_000)
    #expect(clock.pending == 0, "never more than 3")
    gates[1].open()
    try await Task.sleep(nanoseconds: 50_000_000)
    gates[0].open()
    try await Task.sleep(nanoseconds: 50_000_000)
    gates[2].open()
    let events = await reader.turn()
    #expect(events.errors == [ModelError(kind: .provider, message: "HTTP 502: second copy", retryable: true)], "the first error, once")
    #expect(events.finish?.1 == .error)
    #expect(requests(events) == 3)
}

@Test(.timeLimit(.minutes(1)))
func aRateLimitStopsFurtherCopies() async throws {
    let clock = HedgeClock()
    let first = StubGate()
    let stub = StubHost([.sse(reply("click 1,1")).gated(first),
                         .status(429, body: #"{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}"#, headers: ["retry-after": "2"])])
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 2 })
    #expect(await eventually { clock.pending == 0 }, "after a 429 no third copy is planned")
    #expect(clock.fire() == false)
    first.open()
    let events = await reader.turn()
    #expect(events.actionText == "click 1,1" && events.errors.isEmpty, "the first request still answers")
    #expect(requests(events) == 2)
    #expect(stub.requests.count == 2)
}

@Test(.timeLimit(.minutes(1)))
func aRetryAfterAnswerStopsCopiesWhileTheRequestIsRetried() async throws {
    let clock = HedgeClock()
    let sleeps = SleepLog()
    let resend = StubGate()
    let stub = StubHost([.status(503, body: "busy", headers: ["retry-after": "1"]), .sse(reply("click 1,1")).gated(resend)])
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys,
                             environment: stub.environment(sleeps: sleeps, hedges: clock))
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    #expect(await eventually { stub.requests.count == 2 }, "retried after the backoff, as before")
    #expect(await eventually { clock.pending == 0 }, "no copy after a retry-after answer")
    resend.open()
    let events = await reader.turn()
    #expect(events.actionText == "click 1,1" && requests(events) == 1)
    #expect(sleeps.all == [1])
    #expect(events.contains { if case .retrying = $0 { true } else { false } }, "the backoff is still announced")
}

@Test(.timeLimit(.minutes(1)))
func aLocalServerGetsNoCopy() async throws {
    let clock = HedgeClock()
    let gate = StubGate()
    let stub = StubHost([.sse(try fixture("chat-completions-stream")).gated(gate)], local: true)
    let opts = OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false)
    let s = OpenAICompatibleSession(options: opts, keys: StaticKeyResolver([:]), environment: stub.environment(retry: .none, hedges: clock))
    #expect(s.core.hedgeDelays.isEmpty)
    var reader = EventReader(s)
    try await s.start(config("llava", account: "apikey.openAICompatible"))
    try await s.send(TurnInput(userText: "x"))
    #expect(await eventually { stub.requests.count == 1 })
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(clock.requested.isEmpty, "no hedge timer at all")
    gate.open()
    let events = await reader.turn()
    #expect(events.finish?.1 == .completed && requests(events) == 1)
    #expect(stub.requests.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func theCatalogSetsOrSwitchesOffTheHedgeDelay() async throws {
    let clock = HedgeClock()
    let stub = StubHost()
    let models = [
        CatalogModel(provider: .openAICompatible, modelID: "off", displayName: "Off", vision: true, hedgeAfterMs: 0),
        CatalogModel(provider: .openAICompatible, modelID: "slow-start", displayName: "Slow start", vision: true, hedgeAfterMs: 2000),
        CatalogModel(provider: .openAICompatible, modelID: "whole-reply", displayName: "Whole reply", vision: true, streaming: false),
        CatalogModel(provider: .openAICompatible, modelID: "plain", displayName: "Plain", vision: true),
    ]
    let f = ProviderSessionFactory(catalog: ModelCatalog(models: models), keys: StaticKeyResolver([:]), environment: stub.environment(retry: .none, hedges: clock),
                                   endpoints: ProviderEndpoints(openAICompatible: OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false)))
    func delays(_ id: String) throws -> [Int] {
        let s = try f.makeSession(for: ModelChoice(provider: .openAICompatible, modelID: id))
        return (s as? OpenAICompatibleSession)?.core.hedgeDelays ?? [-1]
    }
    #expect(try delays("off").isEmpty)
    #expect(try delays("slow-start") == [2000, 5000])
    #expect(try delays("whole-reply").isEmpty, "a model that does not stream would always look silent")
    #expect(try delays("plain") == [1200, 3000])
    #expect(try delays("not-in-catalog") == [1200, 3000])

    // hedgeAfterMs 0: a silent request gets no copy.
    let gate = StubGate()
    stub.enqueue(.sse(try fixture("chat-completions-stream")).gated(gate))
    let off = try f.makeSession(for: models[0].choice)
    var reader = EventReader(off)
    try await off.start(f.config(for: models[0].choice, role: .actor, systemPrompt: "S"))
    try await off.send(TurnInput(userText: "x"))
    #expect(await eventually { stub.requests.count == 1 })
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(clock.requested.isEmpty)
    gate.open()
    #expect(await reader.turn().finish?.0.requestsSent == 1)
}

@Test(.timeLimit(.minutes(1)))
func interruptCancelsEveryCopy() async throws {
    let clock = HedgeClock()
    let gates = [StubGate(), StubGate(), StubGate()]
    let stub = StubHost(gates.map { StubResponse.sse(reply("click 1,1")).gated($0) })
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 3 })
    await s.interrupt()
    let events = await reader.turn()
    #expect(events.finish?.1 == .interrupted && requests(events) == 3)
    #expect(await eventually { stub.stopCount == 3 }, "all three requests are cancelled")
    for g in gates { g.open() }
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(stub.requests.count == 3)

    // The session keeps working.
    stub.enqueue(.sse(reply("click 3,3")))
    try await s.send(TurnInput(userText: "again"))
    let next = await reader.turn()
    #expect(next.actionText == "click 3,3" && requests(next) == 1)
}

@Test(.timeLimit(.minutes(1)))
func closeCancelsEveryCopy() async throws {
    let clock = HedgeClock()
    let stub = StubHost([StubGate(), StubGate()].map { StubResponse.sse(reply("x")).gated($0) })
    let s = session(stub, clock: clock)
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 2 })
    await s.close()
    #expect(await reader.turn().finish?.1 == .interrupted)
    #expect(await eventually { stub.stopCount == 2 })
    #expect(await eventually { clock.pending == 0 })
}

// MARK: - Connections

private func shared(_ stub: StubHost, clock: HedgeClock, staleAfter: Double = 30) throws -> (AnthropicSession, ProviderSessionFactory) {
    var options = SessionOptions()
    options.staleConnectionSeconds = staleAfter
    let factory = ProviderSessionFactory(catalog: ModelCatalog(), keys: keys, environment: stub.environment(retry: .none, hedges: clock),
                                         endpoints: ProviderEndpoints(anthropic: AnthropicOptions(baseURL: stub.baseURL)),
                                         sessionOptions: options).sharingConnections()
    let s = try #require(try factory.makeSession(for: ModelChoice(provider: .anthropic, modelID: "m")) as? AnthropicSession)
    return (s, factory)
}

@Test(.timeLimit(.minutes(1)))
func theThirdCopyGoesOutOnASpareConnection() async throws {
    let clock = HedgeClock()
    let gates = [StubGate(), StubGate(), StubGate()]
    let stub = StubHost(gates.map { StubResponse.sse(reply("click 1,1")).gated($0) })
    let (s, _) = try shared(stub, clock: clock)
    let main = s.core.http.session
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 3 })
    let sessions = await s.core.copySessions
    #expect(sessions.count == 3)
    #expect(sessions[0] === main && sessions[1] === main, "the first copy reuses the warm connection")
    #expect(sessions[2] !== main && sessions[2] === s.core.http.spareSession, "the third does not wait on the same connection")
    gates[2].open()
    let events = await reader.turn()
    #expect(events.actionText == "click 1,1")
    #expect(s.core.http.session !== main, "the first two got nothing at all while the spare answered: the shared connection is replaced")
}

@Test(.timeLimit(.minutes(1)))
func aCopyThatWinsOnTheSameConnectionKeepsIt() async throws {
    let clock = HedgeClock()
    let first = StubGate()
    let stub = StubHost([StubResponse.sse(reply("x")).gated(first), .sse(reply("click 2,2"))])
    let (s, _) = try shared(stub, clock: clock, staleAfter: 0)
    let main = s.core.http.session
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await reader.turn().actionText == "click 2,2")
    #expect(s.core.http.session === main, "the server was slow, not the connection")
}

@Test(.timeLimit(.minutes(1)))
func anInterruptAfterAStallStillReplacesTheConnection() async throws {
    let clock = HedgeClock()
    let stub = StubHost([StubGate(), StubGate()].map { StubResponse.sse(reply("x")).gated($0) })
    let (s, _) = try shared(stub, clock: clock, staleAfter: 0.05)
    let main = s.core.http.session
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "go"))
    await fireHedge(clock)
    #expect(await eventually { stub.requests.count == 2 })
    try await Task.sleep(nanoseconds: 150_000_000) // both copies have gone quiet
    await s.interrupt()
    #expect(await reader.turn().finish?.1 == .interrupted)
    #expect(s.core.http.session !== main, "the stale-connection rule still holds")
}
