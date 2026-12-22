import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandProviders

// The element list goes right after the current picture, on every wire; an earlier turn
// shows one short line in its place, and no cache breakpoint lands on or after it.

private let listOne = "Elements in Calculator (click by label, e.g. click \"All Clear\"):\nbutton \"All Clear\" 477,472\nbutton \"4\" 477,551"
private let listTwo = "Elements in Calculator (click by label, e.g. click \"All Clear\"):\nbutton \"All Clear\" 477,472"

private func frame(_ id: UInt64) -> SentFrame { sentFrame(id, data: Data("picture-\(id)".utf8)) }

/// The user messages of a request: each one's content blocks as short strings: the text,
/// `image`, and `*` after a block that carries a cache marker.
private func userBlocks(_ r: SeenRequest, key: String = "messages", marker: String = "cache_control") -> [[String]] {
    ((r.json[key] as? [[String: Any]]) ?? []).filter { $0["role"] as? String == "user" }.map { m in
        ((m["content"] as? [[String: Any]]) ?? []).map { b in
            let t = (b["text"] as? String) ?? "image"
            return b[marker] != nil ? t + "*" : t
        }
    }
}

// MARK: - Rendering

@Test func theListFollowsTheCurrentPicture() {
    let f = sentFrame(4)
    let input = TurnInput(userText: "Clear it", frames: [f], focus: "Calculator", elements: listOne)
    let parts = TurnRenderer.parts(input, includeImages: true, space: .pixels)
    #expect(parts == [.text("Frame 4 (640x400 pixels):"), .image(f.encoded), .elements(listOne),
                      .text("User: Clear it\nKeyboard focus: Calculator")])
    #expect(TurnRenderer.lastRepeatedPart(parts) == 1, "the picture, not the list")
    // Two pictures in one turn: the list belongs to the last.
    let two = TurnRenderer.parts(TurnInput(frames: [sentFrame(3), sentFrame(4)], elements: listOne), includeImages: true, space: .pixels)
    #expect(two.map(\.isElements) == [false, false, false, false, true])
    #expect(two.count == 5, "no text block when there is nothing to say")
}

@Test func anEarlierTurnShowsOneShortLine() {
    let input = TurnInput(userText: "Clear it", frames: [sentFrame(4)], elements: listOne)
    #expect(TurnRenderer.parts(input, includeImages: false, current: false, space: .pixels)
        == [.text("Frame 4 (picture no longer shown)."), .text("(Elements list no longer shown.)"), .text("User: Clear it")])
    // An earlier turn that keeps its picture still drops its list.
    let kept = TurnRenderer.parts(input, includeImages: true, current: false, space: .pixels)
    #expect(kept.map(\.isElements) == [false, false, false, false])
    #expect(kept[2] == .text(TurnRenderer.elementsGone))
}

@Test func noListNoLine() {
    for elements in [nil, ""] as [String?] {
        let input = TurnInput(userText: "Hi", frames: [sentFrame(4)], elements: elements)
        let current = TurnRenderer.parts(input, includeImages: true, space: .pixels)
        #expect(current.count == 3 && !current.contains(where: \.isElements))
        #expect(TurnRenderer.lastRepeatedPart(current) == 2, "the last part, as before")
        #expect(!TurnRenderer.parts(input, includeImages: false, current: false, space: .pixels).contains(.text(TurnRenderer.elementsGone)))
    }
    // A list with no picture comes before the text, and nothing before it is cached.
    let bare = TurnRenderer.parts(TurnInput(userText: "Hi", elements: listOne), includeImages: true, space: .pixels)
    #expect(bare == [.elements(listOne), .text("User: Hi")])
    #expect(TurnRenderer.lastRepeatedPart(bare) == nil)
    #expect(TurnRenderer.lastRepeatedPart([]) == nil)
}

// MARK: - Anthropic

@Test(.timeLimit(.minutes(1)))
func anthropicSendsTheListAndDropsItFromHistory() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream")), .sse(try fixture("anthropic-stream")), .sse(try fixture("anthropic-stream"))])
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: stub.environment())
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "Clear it", frames: [frame(1)], elements: listOne))
    _ = await reader.turn()
    try await s.send(TurnInput(frames: [frame(2)], elements: listTwo))
    _ = await reader.turn()
    try await s.send(TurnInput(userText: "and now?", frames: [frame(3)]))
    _ = await reader.turn()

    #expect(userBlocks(stub.requests[0]) == [["Frame 1 (640x400 pixels):", "image", listOne, "User: Clear it"]])
    #expect(userBlocks(stub.requests[1]) == [
        ["Frame 1 (picture no longer shown).", "(Elements list no longer shown.)", "User: Clear it"],
        ["Frame 2 (640x400 pixels):", "image", listTwo],
    ])
    #expect(userBlocks(stub.requests[2]) == [
        ["Frame 1 (picture no longer shown).", "(Elements list no longer shown.)", "User: Clear it"],
        ["Frame 2 (picture no longer shown).", "(Elements list no longer shown.)"],
        ["Frame 3 (640x400 pixels):", "image", "User: and now?"],
    ], "a turn without a list gets no line")
    // The text history's breakpoint stays on the last earlier reply.
    let marks = ((stub.requests[2].json["messages"] as? [[String: Any]]) ?? []).enumerated().flatMap { n, m in
        ((m["content"] as? [[String: Any]]) ?? []).filter { $0["cache_control"] != nil }.map { _ in n }
    }
    #expect(marks == [3])
    #expect(!String(decoding: stub.requests[2].body, as: UTF8.self).contains("All Clear"), "no earlier list in a later request")
}

/// With earlier pictures kept, the newest turn's breakpoint sits on its picture, which the
/// next request repeats byte for byte; the list after it is replaced next turn.
@Test(.timeLimit(.minutes(1)))
func anthropicKeptPicturesCacheUpToThePicture() async throws {
    let stub = StubHost([.sse(try fixture("anthropic-stream")), .sse(try fixture("anthropic-stream"))])
    let s = AnthropicSession(options: AnthropicOptions(baseURL: stub.baseURL), keys: keys, environment: stub.environment(),
                             sessionOptions: SessionOptions(maxHistoryImages: 2))
    var reader = EventReader(s)
    try await s.start(config())
    try await s.send(TurnInput(userText: "Clear it", frames: [frame(1)], elements: listOne))
    _ = await reader.turn()
    try await s.send(TurnInput(frames: [frame(2)], elements: listTwo))
    _ = await reader.turn()

    #expect(userBlocks(stub.requests[0]) == [["Frame 1 (640x400 pixels):", "image*", listOne, "User: Clear it"]])
    #expect(userBlocks(stub.requests[1]) == [
        ["Frame 1 (640x400 pixels):", "image", "(Elements list no longer shown.)", "User: Clear it"],
        ["Frame 2 (640x400 pixels):", "image*", listTwo],
    ])
    // Everything up to the marked block is repeated byte for byte.
    func upToPicture(_ i: Int) throws -> Data {
        let first = try #require((stub.requests[i].json["messages"] as? [[String: Any]])?.first)
        let blocks = ((first["content"] as? [[String: Any]]) ?? []).prefix(2).map { b in var b = b; b["cache_control"] = nil; return b }
        return try JSON.data(blocks)
    }
    #expect(try upToPicture(0) == upToPicture(1))
}

// MARK: - OpenAI-compatible chat

@Test(.timeLimit(.minutes(1)))
func chatCompletionsSendTheListAndDropItFromHistory() async throws {
    let sse = try fixture("chat-completions-stream")
    let stub = StubHost([.sse(sse), .sse(sse)])
    let s = OpenAICompatibleSession(options: OpenAICompatibleOptions(baseURL: stub.url("v1"), requiresKey: false), keys: keys,
                                    environment: stub.environment(), sessionOptions: SessionOptions(turnReminder: "REMINDER"))
    var reader = EventReader(s)
    try await s.start(config(account: "apikey.openAICompatible"))
    try await s.send(TurnInput(userText: "Clear it", frames: [frame(1)], elements: listOne))
    _ = await reader.turn()
    try await s.send(TurnInput(frames: [frame(2)], elements: listTwo))
    _ = await reader.turn()
    #expect(userBlocks(stub.requests[0]) == [["Frame 1 (640x400 pixels):", "image", listOne, "User: Clear it", "REMINDER"]])
    #expect(userBlocks(stub.requests[1]) == [
        ["Frame 1 (picture no longer shown).", "(Elements list no longer shown.)", "User: Clear it"],
        ["Frame 2 (640x400 pixels):", "image", listTwo, "REMINDER"],
    ])
}

// MARK: - Responses

@Test(.timeLimit(.minutes(1)))
func responsesSendTheListAndMarkOnlyRepeatedBlocks() async throws {
    let sse = try fixture("openai-responses-stream")
    for keep in [0, 2] {
        let stub = StubHost([.sse(sse), .sse(sse)])
        let s = OpenAIResponsesSession(options: OpenAIResponsesOptions(baseURL: stub.url("v1"), explicitCacheBreakpoints: true), keys: keys,
                                       environment: stub.environment(), sessionOptions: SessionOptions(maxHistoryImages: keep))
        var reader = EventReader(s)
        try await s.start(config(account: "apikey.openAI"))
        try await s.send(TurnInput(userText: "Clear it", frames: [frame(1)], elements: listOne))
        _ = await reader.turn()
        try await s.send(TurnInput(frames: [frame(2)], elements: listTwo))
        _ = await reader.turn()
        let first = userBlocks(stub.requests[0], key: "input", marker: "prompt_cache_breakpoint")
        let second = userBlocks(stub.requests[1], key: "input", marker: "prompt_cache_breakpoint")
        if keep == 0 {
            #expect(first == [["Frame 1 (640x400 pixels):", "image", listOne, "User: Clear it"]])
            #expect(second == [["Frame 1 (picture no longer shown).", "(Elements list no longer shown.)", "User: Clear it*"],
                               ["Frame 2 (640x400 pixels):", "image", listTwo]], "the text history's end")
        } else {
            #expect(first == [["Frame 1 (640x400 pixels):", "image*", listOne, "User: Clear it"]])
            #expect(second == [["Frame 1 (640x400 pixels):", "image", "(Elements list no longer shown.)", "User: Clear it"],
                               ["Frame 2 (640x400 pixels):", "image*", listTwo]], "the newest picture, never its list")
        }
    }
}
