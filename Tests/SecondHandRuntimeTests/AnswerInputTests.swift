import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// The user answers a confirmation or a question in the HUD with the real mouse or
// keyboard. The event tap sees that input like any other, and once the agent has acted
// the arbiter is engaged, so it latches. These tests run the real `InputArbiter` and
// `InputExecutor` (a recording sink instead of CGEvent posting, no tap) with the tap's
// events fed by hand, so the latch behaves as it does on a real Mac.

/// The real Hands without a tap, wired to an agent loop.
private struct AnswerRig {
    let arbiter: InputArbiter
    let sink = RecordingEventSink()
    let executor: InputExecutor
    let loop: AgentLoop
    let actor: ScriptedModelSession

    init(turns: [[ScriptStep]], policy: any SafetyPolicy = ConfirmClicksPolicy(), clickQuietMs: Int = 60,
         wrap: (InputExecutor) -> any ActionExecutor = { $0 }) {
        var a = ArbiterConfiguration()
        a.pointerQuietMs = 30
        a.clickQuietMs = clickQuietMs
        a.keyboardQuietMs = 40
        arbiter = InputArbiter(configuration: a)
        var c = InputExecutor.Configuration()
        c.defaultSpeed = .instant
        executor = InputExecutor(sink: sink, arbiter: arbiter, pointer: FixedPointerLocator(CGPoint(x: 10, y: 10)), configuration: c)
        sink.onTap { [arbiter] e in arbiter.observe(TapEvent(e, type: e.type, at: .now())) } // what the tap sees of Hands' own posts
        actor = ScriptedModelSession(turns: turns, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
        let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends it")]])
        let watcher = ScriptedModelSession(turns: Array(repeating: [.action("YES\nthe screen shows it")], count: 10))
        self.watcher = watcher
        var settings = testAgentSettings()
        settings.interruptEventGraceMs = 2000
        // These tests check answers and the input around them, with a `done` after keys in
        // the same turn; the `done` rule has its own tests (SpeedLoopTests).
        settings.doneUnseen = true
        self.safety = safety
        let hands = executor
        loop = AgentLoop(dependencies: AgentDependencies(frames: FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)]), executor: wrap(executor),
                                                         overlay: RecordingOverlay(), model: actor, safety: policy, clock: SystemTimeSource(),
                                                         roles: [.safety: safety, .watcher: watcher],
                                                         latch: InputExecutorLatch(hands)),
                         settings: settings)
    }

    private let safety: ScriptedModelSession
    private let watcher: ScriptedModelSession

    /// Starts the model sessions (the loop expects started sessions).
    func start() async {
        try? await actor.start(SessionConfig(systemPrompt: "a", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .actor))
        try? await safety.start(SessionConfig(systemPrompt: "s", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .safety))
        try? await watcher.start(SessionConfig(systemPrompt: "w", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .watcher))
    }

    /// What the tap reports for real user input.
    func user(_ kind: TapEvent.Kind, at p: CGPoint = CGPoint(x: 700, y: 40), key: Int64 = 0) {
        arbiter.observe(TapEvent(kind: kind, location: p, keyCode: key, at: .now()))
    }

    /// The user moves to the HUD's button and clicks it.
    func clickInTheHUD() {
        user(.mouseMoved)
        user(.mouseDown)
        user(.mouseUp)
    }

    /// The user types an answer in the HUD's text field.
    func typeInTheHUD() {
        for key: Int64 in [3, 31, 31] { // f, o, o
            user(.keyDown, key: key)
            user(.keyUp, key: key)
        }
    }

    /// Clicks the agent's commands posted (left button downs).
    var agentClicks: Int { sink.events.filter { $0.type == .leftMouseDown && $0.isTagged }.count }
    var agentKeyDowns: Int { sink.events.filter { $0.type == .keyDown && $0.isTagged }.count }

    func waitFor(_ match: (AgentState) -> Bool) async -> Bool {
        for await s in loop.stateChanges where match(s) { return true }
        return false
    }
}

private func isConfirmation(_ s: AgentState) -> Bool { if case .waitingForUser(.confirmation) = s { true } else { false } }
private func isQuestion(_ s: AgentState) -> Bool { if case .waitingForUser(.question) = s { true } else { false } }

@Test(.timeLimit(.minutes(1)))
func clickingAllowInTheHUDDoesNotPauseTheRun() async throws {
    // The `done` after the click waits for the next picture: the second turn says it.
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n"), .action("done \"sent\"\n")], [.action("done \"sent\"\n")]])
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    #expect(rig.arbiter.isEngaged, "the key the agent typed engaged the arbiter")
    rig.clickInTheHUD()
    #expect(rig.arbiter.isLatched, "the tap counts the click on Allow as user input")
    try await Task.sleep(for: .milliseconds(50)) // the interrupt reaches the loop, as the mouse moves long before the click lands
    await rig.loop.confirmPending(true, source: .userInterface)
    let result = await outcome
    #expect(result == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks == 1, "the approved click ran")
}

@Test(.timeLimit(.minutes(1)))
func denyingInTheHUDDoesNotPauseTheNextTurn() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n")], [.action("key b\n"), .action("done \"skipped\"\n")]])
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    try await Task.sleep(for: .milliseconds(50))
    await rig.loop.confirmPending(false, source: .userInterface)
    let result = await outcome
    #expect(result == .done(summary: "skipped", verified: nil))
    #expect(rig.agentClicks == 0)
    #expect(rig.agentKeyDowns == 2, "the next turn's key ran")
}

@Test(.timeLimit(.minutes(1)))
func typingTheAnswerToAQuestionDoesNotPauseTheRun() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("ask \"Which file?\"\n")], [.action("key b\n"), .action("done \"opened\"\n")]],
                        policy: AllowAllPolicy())
    await rig.start()
    async let outcome = rig.loop.run(task: "open the file")
    #expect(await rig.waitFor(isQuestion))
    rig.typeInTheHUD()
    #expect(rig.arbiter.isLatched)
    try await Task.sleep(for: .milliseconds(50))
    await rig.loop.answerPending("foo", source: .userInterface)
    let result = await outcome
    #expect(result == .done(summary: "opened", verified: nil))
    #expect(rig.agentKeyDowns == 2)
}

/// The key that answers is also the key the tap saw: with Escape on Deny, its interrupt
/// can reach the loop after the answer did.
@Test(.timeLimit(.minutes(1)))
func anAnswerWhoseInterruptArrivesLateDoesNotPauseTheRun() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n"), .action("done \"sent\"\n")], [.action("done \"sent\"\n")]],
                        wrap: { LateInterrupts(inner: $0, delay: .milliseconds(150)) })
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    await rig.loop.confirmPending(true, source: .userInterface) // before the interrupt event is delivered
    let result = await outcome
    #expect(result == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks == 1)
}

/// The late event of the answer is used once. A takeover in a later turn, whose event is
/// also slow, is never put down to the answer.
@Test(.timeLimit(.minutes(1)))
func aLateAnswerDoesNotExcuseALaterTakeover() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n")], [.action("wait 200\n"), .action("key b\n"), .action("done \"x\"\n")]],
                        wrap: { LateInterrupts(inner: $0, delay: .milliseconds(400)) })
    // The user grabs the mouse 50 ms after the approved click lands.
    rig.sink.onPost { [rig] e in
        guard e.type == .leftMouseDown, e.isTagged else { return }
        Task { try? await Task.sleep(for: .milliseconds(50)); rig.user(.mouseMoved, at: CGPoint(x: 300, y: 300)) }
    }
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    await rig.loop.confirmPending(true, source: .userInterface) // before the answer's event is delivered
    let result = await outcome
    #expect(result == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentClicks == 1, "the approved click ran")
    #expect(rig.agentKeyDowns == 1, "nothing after the takeover")
}

/// Finding from review: only an answer given with the mouse or keyboard in the app's UI
/// excuses input. A policy or code answering (CLI --on-confirm) does not.
@Test(.timeLimit(.minutes(1)))
func aTakeoverDuringTheWaitIsNotExcusedByAProgrammaticAnswer() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n"), .action("done \"sent\"\n")]])
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.user(.mouseMoved, at: CGPoint(x: 300, y: 300)) // the user works in another app
    try await Task.sleep(for: .milliseconds(50))
    await rig.loop.confirmPending(true, source: .programmatic)
    let result = await outcome
    #expect(result == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentClicks == 0)
}

@Test(.timeLimit(.minutes(1)))
func aLateTakeoverIsNotExcusedByAProgrammaticAnswer() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n"), .action("done \"sent\"\n")]],
                        wrap: { LateInterrupts(inner: $0, delay: .milliseconds(150)) })
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.user(.mouseMoved, at: CGPoint(x: 300, y: 300)) // a few ms before the answer; its event is late
    await rig.loop.confirmPending(true, source: .programmatic)
    let result = await outcome
    #expect(result == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentClicks == 0)
}

/// A question's earlier input does not count: the next turn is planned from a frame
/// taken after the answer.
@Test(.timeLimit(.minutes(1)))
func inputBeforeASpokenAnswerToAQuestionDoesNotCount() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("ask \"Which file?\"\n")], [.action("key b\n"), .action("done \"x\"\n")]],
                        policy: AllowAllPolicy())
    await rig.start()
    async let outcome = rig.loop.run(task: "open the file")
    #expect(await rig.waitFor(isQuestion))
    rig.user(.mouseMoved, at: CGPoint(x: 300, y: 300)) // while the speech is being finalised
    try await Task.sleep(for: .milliseconds(50))
    await rig.loop.answerPending("notes", source: .voice)
    let result = await outcome
    #expect(result == .done(summary: "x", verified: nil))
    #expect(rig.agentKeyDowns == 2)
}

/// Review 3: the end-to-end case the inverted test above no longer covers. A spoken answer
/// gave no mouse or keyboard input, so input after it is the user taking over: the run pauses
/// and the next turn's key never runs.
@Test(.timeLimit(.minutes(1)))
func inputAfterASpokenAnswerPausesTheRun() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("ask \"Which file?\"\n")],
                                [.action("key b\n", after: .milliseconds(300)), .action("done \"x\"\n")]],
                        policy: AllowAllPolicy())
    await rig.start()
    async let outcome = rig.loop.run(task: "open the file")
    #expect(await rig.waitFor(isQuestion))
    await rig.loop.answerPending("notes", source: .voice)
    rig.user(.mouseDown, at: CGPoint(x: 300, y: 300)) // after the answer
    rig.user(.mouseUp, at: CGPoint(x: 300, y: 300))
    #expect(await outcome == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentKeyDowns == 1, "only key a; key b never ran")
}

@Test(.timeLimit(.minutes(1)))
func inputAfterASpokenApprovalPausesTheRun() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n"), .action("key b\n", after: .milliseconds(300)), .action("done \"x\"\n")]])
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    await rig.loop.confirmPending(true, source: .voice)
    try await Task.sleep(for: .milliseconds(100)) // the approved click has run
    rig.user(.mouseMoved, at: CGPoint(x: 300, y: 300))
    #expect(await outcome == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentKeyDowns == 1, "key b, after the takeover, never ran")
}

/// The click on Allow is input from before the answer: whenever its event arrives, it
/// never counts against the answer. Input after the answer: see PreCommandWindowTests.
@Test(.timeLimit(.minutes(1)))
func aLateEventForTheAnsweringClickNeverCountsAgainstIt() async throws {
    let rig = AnswerRig(turns: [[.action("key a\n"), .action("click 100,100\n"), .action("wait 1500\n"), .action("key b\n"), .action("done \"x\"\n")],
                                [.action("done \"x\"\n")]],
                        wrap: { LateInterrupts(inner: $0, delay: .milliseconds(900)) })
    await rig.start()
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    await rig.loop.confirmPending(true, source: .userInterface)
    let result = await outcome
    #expect(result == .done(summary: "x", verified: nil))
    #expect(rig.agentKeyDowns == 2)
}

/// Delivers the executor's interrupt events `delay` late.
private actor LateInterrupts: ActionExecutor {
    nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private let inner: any ActionExecutor
    private let forwarder: Task<Void, Never>

    init(inner: any ActionExecutor, delay: Duration) {
        self.inner = inner
        let (stream, cont) = AsyncStream<UserInterrupt>.makeStream()
        userInterrupts = stream
        let source = inner.userInterrupts
        forwarder = Task {
            for await i in source {
                try? await Task.sleep(for: delay)
                cont.yield(i)
            }
        }
    }

    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt { await inner.execute(command, mapper: mapper) }
    func abortAll(reason: String) async { await inner.abortAll(reason: reason) }
    func shutOff(reason: String) async { await inner.shutOff(reason: reason) }
}
