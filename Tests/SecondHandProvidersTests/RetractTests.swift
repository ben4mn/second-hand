import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

// Taking a turn back (`TurnRetracting`): the agent sends a request before the user has finished
// speaking, and takes it back when the words change. The session's history is then as it was
// before that turn: the next request repeats it byte for byte, and no copy of the retracted
// request delivers anything later.

/// One HTTP provider: how to make its session, a whole reply, a reply that stops after its first
/// command, and where its request keeps the conversation.
struct RetractingProvider: Sendable, CustomStringConvertible {
    var name: String
    var account: String
    /// The request's key that holds the turns, oldest first; the newest user message is last.
    var turnsKey: String
    var make: @Sendable (StubHost, HedgeClock?) -> any TurnRetracting
    /// A whole reply with `text`.
    var reply: @Sendable (String) -> String
    /// The first part of a reply (it says `text`), and the rest that ends it.
    var parts: @Sendable (String) -> (first: String, rest: String)

    var description: String { name }
}

/// The hedge timer fires only when a test says so: without `clock`, no copy ever goes out.
private func environment(_ stub: StubHost, _ clock: HedgeClock?) -> ProviderEnvironment {
    stub.environment(retry: .none, hedges: clock ?? HedgeClock())
}

private let anthropic = RetractingProvider(
    name: "anthropic", account: "apikey.anthropic", turnsKey: "messages",
    make: { stub, clock in
        AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: environment(stub, clock), sessionOptions: SessionOptions())
    },
    reply: { text in anthropicStart + anthropicDelta(text) + anthropicEnd },
    parts: { text in (anthropicStart + anthropicDelta(text), anthropicDelta("done\n") + anthropicEnd) })

private let anthropicStart = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n"
private func anthropicDelta(_ t: String) -> String {
    let escaped = t.replacingOccurrences(of: "\n", with: "\\n")
    return "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"\(escaped)\"}}\n\n"
}
private let anthropicEnd = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":12}}\n\n"
    + "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"

private let compatible = RetractingProvider(
    name: "openai-compatible", account: "apikey.openAICompatible", turnsKey: "messages",
    make: { stub, clock in
        OpenAICompatibleSession(options: OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false), keys: keys,
                                environment: environment(stub, clock), sessionOptions: SessionOptions(turnReminder: "REMINDER"))
    },
    reply: { text in compatDelta(text, finish: true) + "data: [DONE]\n\n" },
    parts: { text in (compatDelta(text, finish: false), compatDelta("done\n", finish: true) + "data: [DONE]\n\n") })

private func compatDelta(_ t: String, finish: Bool) -> String {
    let escaped = t.replacingOccurrences(of: "\n", with: "\\n")
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\(escaped)\"},\"finish_reason\":\(finish ? "\"stop\"" : "null")}]}\n\n"
}

private let responses = RetractingProvider(
    name: "openai-responses", account: "apikey.openAI", turnsKey: "input",
    make: { stub, clock in
        OpenAIResponsesSession(options: OpenAIResponsesOptions(baseURL: stub.url("v1")), keys: keys, environment: environment(stub, clock),
                               sessionOptions: SessionOptions())
    },
    reply: { text in responsesDelta(text) + responsesEnd },
    parts: { text in (responsesDelta(text), responsesDelta("done\n") + responsesEnd) })

private func responsesDelta(_ t: String) -> String {
    let escaped = t.replacingOccurrences(of: "\n", with: "\\n")
    return "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"\(escaped)\"}\n\n"
}
private let responsesEnd = "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n"

private let providers = [anthropic, compatible, responses]

/// The request body without its newest user message, as bytes (keys sorted): what the request
/// repeats of the conversation so far, the system prompt and every other field included.
private func withoutNewest(_ request: SeenRequest, _ p: RetractingProvider) throws -> Data {
    var body = request.json
    var turns = try #require(body[p.turnsKey] as? [Any], "\(p): the request carries its turns")
    turns.removeLast()
    body[p.turnsKey] = turns
    return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
}

private func two(_ text: String) -> StubResponse { .sse(text) }

@Suite(.serialized)
struct RetractTests {
    @Test(.timeLimit(.minutes(1)), arguments: providers)
    func aTurnRetractedBeforeAnyOutputLeavesTheHistoryAsBefore(_ p: RetractingProvider) async throws {
        let gate = StubGate()
        let stub = StubHost([two(p.reply("click 1,1\n")), StubResponse.sse(p.reply("click 2,2\n")).gated(gate), two(p.reply("click 3,3\n"))])
        let s = p.make(stub, nil)
        var reader = EventReader(s)
        try await s.start(config(account: p.account))
        try await s.send(TurnInput(userText: "first", frames: [sentFrame(1)]))
        _ = await reader.turn()
        try await s.send(TurnInput(userText: "open the draft", frames: [sentFrame(2)]))
        #expect(await eventually { stub.requests.count == 2 })
        await s.retractTurn()
        let retracted = await reader.turn()
        #expect(retracted.finish?.1 == .interrupted, "\(p): the open turn ends as interrupted")
        #expect(retracted.actionText.isEmpty)
        gate.open()
        try await s.send(TurnInput(userText: "open the final", frames: [sentFrame(3)]))
        let next = await reader.turn()
        #expect(next.actionText == "click 3,3\n", "\(p): nothing of the retracted turn arrives later")
        try #require(stub.requests.count == 3)
        let after = try withoutNewest(stub.requests[2], p)
        let before = try withoutNewest(stub.requests[1], p)
        #expect(after == before, "\(p): the history is byte for byte what it was before the retracted turn")
        #expect(!String(decoding: stub.requests[2].body, as: UTF8.self).contains("open the draft"), "\(p)")
    }

    @Test(.timeLimit(.minutes(1)), arguments: providers)
    func aTurnRetractedInTheMiddleOfItsReplyLeavesTheHistoryAsBefore(_ p: RetractingProvider) async throws {
        let parts = p.parts("click 2,2\n")
        let middle = StubResponse(chunks: [Data(parts.first.utf8), Data(parts.rest.utf8)], holdAfterFirst: 30)
        let stub = StubHost([two(p.reply("click 1,1\n")), middle, two(p.reply("click 3,3\n"))])
        let s = p.make(stub, nil)
        var reader = EventReader(s)
        try await s.start(config(account: p.account))
        try await s.send(TurnInput(userText: "first", frames: [sentFrame(1)]))
        _ = await reader.turn()
        try await s.send(TurnInput(userText: "open the draft", frames: [sentFrame(2)]))
        var said = ""
        while let e = await reader.next() {
            if case .actionText(let t) = e { said += t }
            if said.contains("click 2,2") { break }
        }
        #expect(said == "click 2,2\n", "\(p): part of the reply came")
        await s.retractTurn()
        #expect(await reader.turn().finish?.1 == .interrupted, "\(p)")
        try await s.send(TurnInput(userText: "open the final", frames: [sentFrame(3)]))
        #expect(await reader.turn().actionText == "click 3,3\n", "\(p)")
        try #require(stub.requests.count == 3)
        let after = try withoutNewest(stub.requests[2], p)
        let before = try withoutNewest(stub.requests[1], p)
        #expect(after == before, "\(p)")
        let next = String(decoding: stub.requests[2].body, as: UTF8.self)
        #expect(!next.contains("click 2,2"), "\(p): the partial reply is gone")
        #expect(!next.contains("open the draft"), "\(p)")
    }

    @Test(.timeLimit(.minutes(1)), arguments: providers)
    func aFinishedTurnCanBeRetractedUntilTheNextSend(_ p: RetractingProvider) async throws {
        let stub = StubHost([two(p.reply("click 1,1\n")), two(p.reply("click 2,2\n")), two(p.reply("click 3,3\n"))])
        let s = p.make(stub, nil)
        var reader = EventReader(s)
        try await s.start(config(account: p.account))
        try await s.send(TurnInput(userText: "first", frames: [sentFrame(1)]))
        _ = await reader.turn()
        try await s.send(TurnInput(userText: "open the draft", frames: [sentFrame(2)]))
        #expect(await reader.turn().finish?.1 == .completed, "\(p): the reply was whole before the user finished")
        await s.retractTurn()
        await s.retractTurn() // twice: the second does nothing
        try await s.send(TurnInput(userText: "open the final", frames: [sentFrame(3)]))
        _ = await reader.turn()
        try #require(stub.requests.count == 3)
        let after = try withoutNewest(stub.requests[2], p)
        let before = try withoutNewest(stub.requests[1], p)
        #expect(after == before, "\(p)")
        #expect(!String(decoding: stub.requests[2].body, as: UTF8.self).contains("click 2,2"), "\(p)")
    }

    @Test(.timeLimit(.minutes(1)), arguments: providers)
    func retractingWithNothingToTakeBackChangesNothing(_ p: RetractingProvider) async throws {
        let stub = StubHost([two(p.reply("click 1,1\n")), two(p.reply("click 2,2\n"))])
        let s = p.make(stub, nil)
        var reader = EventReader(s)
        try await s.start(config(account: p.account))
        await s.retractTurn() // nothing was sent
        try await s.send(TurnInput(userText: "first", frames: [sentFrame(1)]))
        _ = await reader.turn()
        await s.retractTurn()
        await s.retractTurn()
        try await s.send(TurnInput(userText: "second", frames: [sentFrame(2)]))
        _ = await reader.turn()
        try #require(stub.requests.count == 2)
        // The first turn was taken back once; a second call took back nothing more.
        let second = try #require(stub.requests[1].json[p.turnsKey] as? [Any])
        let first = try #require(stub.requests[0].json[p.turnsKey] as? [Any])
        #expect(second.count == first.count, "\(p): only the newest user message, as for the first request")
    }

    @Test(.timeLimit(.minutes(1)))
    func retractingCancelsEveryCopyOfTheRequest() async throws {
        for p in providers {
            let clock = HedgeClock()
            let gates = [StubGate(), StubGate(), StubGate()]
            let stub = StubHost(gates.map { StubResponse.sse(p.reply("click 9,9\n")).gated($0) })
            let s = p.make(stub, clock)
            var reader = EventReader(s)
            try await s.start(config(account: p.account))
            try await s.send(TurnInput(userText: "open the draft"))
            for _ in 0..<2 {
                #expect(await eventually { clock.pending > 0 }, "\(p): the hedge timer is waiting")
                clock.fire()
            }
            #expect(await eventually { stub.requests.count == 3 }, "\(p): three copies are out")
            await s.retractTurn()
            #expect(await reader.turn().finish?.1 == .interrupted, "\(p)")
            #expect(await eventually { stub.stopCount == 3 }, "\(p): every copy is cancelled")
            for g in gates { g.open() }
            try await Task.sleep(nanoseconds: 50_000_000)
            stub.enqueue(.sse(p.reply("click 3,3\n")))
            try await s.send(TurnInput(userText: "open the final"))
            let next = await reader.turn()
            #expect(next.actionText == "click 3,3\n", "\(p): no late reply of a retracted copy")
            #expect(!String(decoding: try #require(stub.requests.last).body, as: UTF8.self).contains("open the draft"), "\(p)")
        }
    }
}
