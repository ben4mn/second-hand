import CoreGraphics
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandAgent

// MARK: - State machine

@Test func happyPathTransitions() {
    var s = AgentState.idle
    for (event, expected) in [
        (AgentEvent.userMessage("open notes"), AgentState.thinking),
        (.firstCommand, .acting),
        (.turnDrained(done: false), .thinking),
        (.firstCommand, .acting),
        (.needsUser(.confirmation("send")), .waitingForUser(.confirmation("send"))),
        (.userConfirmed(approved: true), .acting),
        (.turnDrained(done: true), .idle),
    ] {
        s = s.next(on: event) ?? s
        #expect(s == expected, "\(event)")
    }
}

@Test func interruptsAndStops() {
    #expect(AgentState.acting.next(on: .userInterrupted(.mouse)) == .paused(.userInterrupt(.mouse)))
    #expect(AgentState.thinking.next(on: .userInterrupted(.keyboard)) == .paused(.userInterrupt(.keyboard)))
    #expect(AgentState.waitingForUser(.question("?")).next(on: .userInterrupted(.keyboard)) == nil)
    #expect(AgentState.waitingForUser(.question("?")).next(on: .userInterrupted(.doubleEscape)) == .paused(.userInterrupt(.doubleEscape)))
    #expect(AgentState.paused(.userInterrupt(.mouse)).next(on: .resume) == .thinking)
    #expect(AgentState.waitingForUser(.question("?")).next(on: .userAnswered("yes")) == .thinking)
    #expect(AgentState.waitingForUser(.confirmation("x")).next(on: .userConfirmed(approved: false)) == .thinking)
    #expect(AgentState.waitingForUser(.confirmation("x")).next(on: .userAnswered("x")) == nil)
    #expect(AgentState.acting.next(on: .failed("boom")) == .paused(.error("boom")))
    for s in [AgentState.idle, .thinking, .acting, .waitingForUser(.question("q")), .paused(.error("e"))] {
        #expect(s.next(on: .stop) == .idle)
    }
    #expect(AgentState.idle.next(on: .firstCommand) == nil)
    #expect(AgentState.idle.next(on: .userInterrupted(.mouse)) == nil)
}

@Test(.timeLimit(.minutes(1))) func loopPublishesStateChanges() async {
    let loop = AgentLoop(dependencies: AgentDependencies(
        frames: FakeFrameSource(), executor: RecordingExecutor(), overlay: RecordingOverlay(),
        model: ScriptedModelSession(turns: []), safety: AllowAllPolicy()))
    await loop.handle(.userMessage("hi"))
    #expect(await loop.handle(.resume) == nil)
    await loop.handle(.stop)
    #expect(await loop.state == .idle)
    var seen: [AgentState] = []
    for await s in loop.stateChanges {
        seen.append(s)
        if seen.count == 2 { break }
    }
    #expect(seen == [.thinking, .idle])
}

@Test(.timeLimit(.minutes(1))) func latencyPercentiles() async {
    let r = AgentLatency()
    for ms in [10, 20, 30, 40, 100] {
        r.record(LatencySample(stage: .commandToExecuted, nanoseconds: UInt64(ms) * 1_000_000))
    }
    #expect(r.percentile(50, of: .commandToExecuted) == 30)
    #expect(r.percentile(95, of: .commandToExecuted) == 100)
    #expect(r.percentile(50, of: .actionToSettle) == nil)
    #expect(r.recorder.summary("commandToExecuted")?.count == 5, "backed by Core's LatencyRecorder")
    #expect(r.all().count == 5)
    #expect(AgentLatency.percentile(50, [3, 1, 2]) == 2)
    r.reset()
    #expect(r.all().isEmpty && r.recorder.stageNames.isEmpty)
    let s = LatencySample(stage: .captureToEncoded, from: MonotonicInstant(nanoseconds: 5), to: MonotonicInstant(nanoseconds: 2))
    #expect(s.nanoseconds == 0)
}

// MARK: - Fakes

@Test(.timeLimit(.minutes(1))) func fakeFrameSourceBehaves() async throws {
    let src = FakeFrameSource()
    let stream = src.frames
    src.push(FakeFrameSource.makeFrame(1))
    src.push(FakeFrameSource.makeFrame(2, changeScore: 0.3))
    var it = stream.makeAsyncIterator()
    #expect(await it.next()?.id == FrameID(1))
    #expect(await it.next()?.id == FrameID(2))
    #expect(src.latest()?.id == FrameID(2))
    #expect(src.hasChanged(since: FrameID(1), near: nil, radius: 10))
    #expect(!src.hasChanged(since: FrameID(2), near: nil, radius: 10))
    src.setChangeRule { _, near, _, _ in near != nil }
    #expect(src.hasChanged(since: FrameID(2), near: CGPoint(x: 1, y: 1), radius: 10))

    let enc = try await src.encode(FrameID(2), as: .jpeg(quality: 0.7), maxLongSide: 1440)
    #expect(enc.pixelSize == CGSize(width: 1440, height: 900))
    await #expect(throws: FrameSourceError.frameUnavailable(FrameID(9))) {
        try await src.encode(FrameID(9), as: .png, maxLongSide: nil)
    }

    let settled = await src.waitForSettle(after: FrameID(1), minQuietMs: 100, timeoutMs: 1000)
    #expect(settled.settled && settled.frameID == FrameID(2))
    src.enqueueSettle(SettleResult(frameID: FrameID(2), changed: false, timedOut: true))
    #expect(await src.waitForSettle(after: FrameID(2), minQuietMs: 100, timeoutMs: 1000).timedOut)
    #expect(src.settleCallCount == 2)
    src.stop()
}

@Test(.timeLimit(.minutes(1))) func recordingExecutorSimulatesInterrupt() async {
    let ex = RecordingExecutor()
    let mapper = CoordinateMapper(geometry: FakeFrameSource.makeFrame(1).geometry, pictureSize: CGSize(width: 1440, height: 900))
    let click = ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "click", command: .click(at: nil, button: .left, count: 1))
    #expect(await ex.execute(click, mapper: mapper).outcome == .ok)
    await ex.interrupt(beforeSeq: 2, kind: .keyboard)
    let second = ParsedCommand(seq: 2, frame: FrameID(1), sourceLine: "clear", command: .clear)
    #expect(await ex.execute(second, mapper: mapper).outcome == .interrupted)
    var it = ex.userInterrupts.makeAsyncIterator()
    #expect(await it.next()?.kind == .keyboard)
    await ex.clearInterrupt()
    await ex.setOutcome(.skippedStale, forSeq: 3)
    let third = ParsedCommand(seq: 3, frame: FrameID(1), sourceLine: "", command: .clear)
    #expect(await ex.execute(third, mapper: mapper).outcome == .skippedStale)
    await ex.abortAll(reason: "test")
    #expect(await ex.abortReasons == ["test"])
    #expect(await ex.commands.map(\.seq) == [1, 2, 3])
}

// MARK: - End to end: model stream -> parser -> executor

@Test(.timeLimit(.minutes(1))) func streamingPipelineExecutesBeforeTurnEnds() async throws {
    let script = """
    I'll open the File menu and type the name.
    frame 1
    click 40,10
    wait-change
    type "report.txt"
    key return
    done "saved"

    """
    let session = ScriptedModelSession(turns: [ScriptStep.chunked(script, size: 12, delay: .milliseconds(25))])
    let frames = FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)])
    let executor = RecordingExecutor()
    let policy = AllowAllPolicy()

    try await session.start(SessionConfig(systemPrompt: try ActionLanguagePrompt.render(coordinateSpace: .pixels),
                                          modelID: "scripted", apiKey: APIKeyReference(keychainAccount: "none")))
    try await session.send(TurnInput(userText: "save it"))

    // Minimal wiring of the Phase 4 pipeline: every command goes to the executor in order.
    var parser = ActionStreamParser(options: .init(initialFrame: FrameID(1)))
    var firstExecutedAt: MonotonicInstant?
    func run(_ cmds: [ParsedCommand]) async {
        for c in cmds {
            let info = frames.frameInfo(c.frame ?? FrameID(1))!
            let mapper = CoordinateMapper(geometry: info.geometry, pictureSize: info.pictureSize)
            #expect(policy.review(c, context: ActionContext()) == .allow)
            let r = await executor.execute(c, mapper: mapper)
            #expect(r.outcome == .ok)
            if firstExecutedAt == nil { firstExecutedAt = r.finishedAt }
        }
    }
    for await event in session.events {
        switch event {
        case .actionText(let t): await run(parser.feed(t))
        case .turnFinished: await run(parser.finish())
        default: break
        }
        if case .turnFinished = event { break }
    }

    let commands = await executor.commands
    let finals = commands.filter { if case .typeDelta = $0.command { false } else { true } }
    #expect(finals.map(\.command) == [
        .frame(FrameID(1)),
        .click(at: ActionPoint(40, 10), button: .left, count: 1),
        .waitChange(timeoutMs: nil),
        .type("report.txt"),
        .key([KeyChord([], .named(.return))]),
        .done("saved"),
    ])
    // Ordering: sequence numbers never go backwards.
    #expect(commands.map(\.seq) == commands.map(\.seq).sorted())
    #expect(finals.map(\.seq) == [1, 2, 3, 4, 5, 6])
    // Typing streamed: fragments arrived before the final type command and add up to the text.
    let deltas = commands.compactMap { c -> String? in if case .typeDelta(let s) = c.command { s } else { nil } }
    #expect(deltas.count > 1)
    #expect(deltas.joined() == "report.txt")
    #expect(finals[3].textAlreadyStreamed)
    // Streaming: the first command ran before the model finished its turn.
    let finishedAt = try #require(await session.turnFinishedAt.first)
    let first = try #require(firstExecutedAt)
    #expect(first < finishedAt)
    #expect(finishedAt.seconds(since: first) > 0.1)
    await session.close()
}

@Test(.timeLimit(.minutes(1))) func scriptedSessionInterrupt() async throws {
    let session = ScriptedModelSession(turns: [ScriptStep.chunked("click 1,1\n", size: 1, delay: .milliseconds(50))])
    try await session.start(SessionConfig(systemPrompt: "", modelID: "m", apiKey: APIKeyReference(keychainAccount: "k")))
    try await session.send(TurnInput())
    await session.interrupt()
    for await e in session.events {
        if case .turnFinished(_, let reason) = e {
            #expect(reason == .interrupted)
            break
        }
    }
    #expect(await session.interruptCount == 1)
    await session.close()
    await #expect(throws: ScriptedModelSession.ScriptError.closed) { try await session.send(TurnInput()) }
}

/// Review 4, rule B: an unknown focus reading equals nothing, not even another unknown one.
@Test func anUnknownFocusEqualsNothing() {
    let field = TargetIdentity(pid: 1, frontmostPID: 1, element: TargetToken("f"), window: TargetToken("w"))
    let noWindow = TargetIdentity(pid: 1, frontmostPID: 1, element: TargetToken("f"))
    let nothing = TargetIdentity()
    #expect(field.isSameFocus(as: field))
    #expect(!field.isSameFocus(as: nil) && !field.isSameFocus(as: noWindow))
    #expect(!noWindow.isSameFocus(as: noWindow), "no window: unknown")
    #expect(!nothing.isSameFocus(as: nothing) && !nothing.isSameFocus(as: nil))
    var ours = field
    ours.isOwnProcess = true
    #expect(!ours.isSameFocus(as: ours), "Second Hand's own UI is never the expected focus")
}
