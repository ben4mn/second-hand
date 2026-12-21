import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Testing

// The window between an answer given in the app's own UI and the start of the next
// command. The user's input there delays the next command; pointer movement changes
// nothing else; a click, key press or scroll (after the 500 ms the answering gesture gets)
// drops what was planned and starts a fresh turn; once the next command runs, any input is
// a takeover. The real arbiter and executor, the default quiet periods (pointer 600 ms,
// click 1.2 s, keyboard 800 ms), all on one virtual clock.

private typealias VM = VirtualModel

private struct WindowRig {
    let clock = VirtualClock()
    let arbiter = InputArbiter()
    let sink: RecordingEventSink
    let executor: InputExecutor
    let actor: VirtualModel
    let loop: AgentLoop

    init(turns: [[VirtualModel.Step]], policy: any SafetyPolicy = ConfirmClicksPolicy()) {
        sink = RecordingEventSink(clock: clock)
        var c = InputExecutor.Configuration()
        c.defaultSpeed = .instant
        let executor = InputExecutor(sink: sink, arbiter: arbiter, clock: clock, pointer: FixedPointerLocator(CGPoint(x: 10, y: 10)), configuration: c)
        self.executor = executor
        actor = VirtualModel(clock: clock, turns: turns, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
        let safety = VirtualModel(clock: clock, turns: [VM.reply("CONFIRM\nsends it")])
        var settings = testAgentSettings()
        settings.interruptEventGraceMs = 2000
        let latch = InterruptLatch(watch: { await executor.watchForUserInput() },
                                   openWindow: { await executor.openPreCommandWindow(ignoringInputBefore: $0) },
                                   inWindow: { await executor.isInPreCommandWindow },
                                   waitForQuiet: { await executor.waitForUserQuiet() })
        loop = AgentLoop(dependencies: AgentDependencies(frames: FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)]), executor: executor,
                                                         overlay: RecordingOverlay(), model: actor, safety: policy, clock: clock,
                                                         roles: [.safety: safety], latch: latch),
                         settings: settings)
        clock.startAutoAdvance()
    }

    /// Real input as the tap reports it, now.
    func user(_ kind: TapEvent.Kind, at p: CGPoint = CGPoint(x: 700, y: 40), key: Int64 = 0) {
        arbiter.observe(TapEvent(kind: kind, location: p, keyCode: key, at: clock.now()))
    }

    func clickInTheHUD() {
        user(.mouseMoved)
        user(.mouseDown)
        user(.mouseUp)
    }

    func typeInTheHUD() {
        for key: Int64 in [3, 31, 31] { user(.keyDown, key: key); user(.keyUp, key: key) }
    }

    func waitFor(_ match: (AgentState) -> Bool) async -> Bool {
        for await s in loop.stateChanges where match(s) { return true }
        return false
    }

    var agentClicks: [EventSnapshot] { sink.events.filter { $0.type == .leftMouseDown && $0.isTagged } }
    var agentKeyDowns: Int { sink.events.filter { $0.type == .keyDown && $0.isTagged }.count }
}

private func isConfirmation(_ s: AgentState) -> Bool { if case .waitingForUser(.confirmation) = s { true } else { false } }
private func isQuestion(_ s: AgentState) -> Bool { if case .waitingForUser(.question) = s { true } else { false } }
private let usedTheMacNote = "The user clicked, typed or scrolled after answering"

/// key a engages Hands; the click needs the user's approval.
private let approveTurn: [VM.Step] = VM.turn(["key a", "click 100,100", "done \"sent\""])

@Test(.timeLimit(.minutes(1)))
func pointerMovementAfterAllowOnlyDelaysTheApprovedCommand() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    let answeredAt = rig.clock.now()
    await rig.loop.confirmPending(true, source: .userInterface)
    try await rig.clock.sleep(ms: 700)
    rig.user(.mouseMoved, at: CGPoint(x: 400, y: 300)) // the hand moves the pointer away
    let result = await outcome
    #expect(result == .done(summary: "sent", verified: nil), "no pause")
    let click = try #require(rig.agentClicks.first)
    #expect(Double(click.time - answeredAt.nanoseconds) / 1_000_000 >= 700 + 600, "the approved click waited until the pointer was quiet")
}

@Test(.timeLimit(.minutes(1)))
func aClickAfterAllowDropsTheApprovedCommandAndStartsAFreshTurn() async throws {
    let rig = WindowRig(turns: [approveTurn, VM.turn(["done \"replanned\""])])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    let answeredAt = rig.clock.now()
    await rig.loop.confirmPending(true, source: .userInterface)
    try await rig.clock.sleep(ms: 700)
    rig.user(.mouseDown, at: CGPoint(x: 400, y: 300)) // the user clicks into another place
    rig.user(.mouseUp, at: CGPoint(x: 400, y: 300))
    let result = await outcome
    #expect(result == .done(summary: "replanned", verified: nil), "the run goes on without a Resume click")
    #expect(rig.agentClicks.isEmpty, "the approved click, planned from the old screen, never ran")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].notes.contains { if case .text(let t) = $0 { t.hasPrefix(usedTheMacNote) } else { false } })
    #expect(!sent[1].notes.contains(.confirmation(approved: true)), "the approval is not carried over")
    let receipt = try #require(sent[1].receipts.first { $0.seq == 2 })
    #expect(receipt.outcome == .failed(reason: "not run: the user clicked, typed or scrolled after answering"))
    let restartAt = try #require(await rig.actor.sentAt.last)
    #expect(Double(restartAt.nanoseconds - answeredAt.nanoseconds) / 1_000_000 >= 700 + 1200, "the fresh frame waited for the click to go quiet")
}

@Test(.timeLimit(.minutes(1)))
func typingDuringTheModelCallAfterAnAnswerDropsThatTurn() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\""]), VM.turn(ttftMs: 2000, ["key b", "done \"stale\""]),
                                VM.turn(["done \"fresh\""])], policy: AllowAllPolicy())
    async let outcome = rig.loop.run(task: "open it")
    #expect(await rig.waitFor(isQuestion))
    rig.typeInTheHUD()
    await rig.loop.answerPending("notes", source: .userInterface)
    try await rig.clock.sleep(ms: 1000) // the next turn is with the model
    rig.user(.keyDown, key: 0)
    rig.user(.keyUp, key: 0)
    let result = await outcome
    #expect(result == .done(summary: "fresh", verified: nil))
    #expect(rig.agentKeyDowns == 1, "the turn in flight was planned from the old screen: its key never ran")
    #expect(await rig.actor.interrupts >= 1)
    let sent = await rig.actor.sent
    try #require(sent.count == 3)
    #expect(sent[2].notes.contains { if case .text(let t) = $0 { t.hasPrefix(usedTheMacNote) } else { false } })
}

@Test(.timeLimit(.minutes(1)))
func inputThatNeverGoesQuietPausesAfterTheGiveUpTime() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    let answeredAt = rig.clock.now()
    await rig.loop.confirmPending(true, source: .userInterface)
    let mover = Task {
        for i in 0..<60 {
            try? await rig.clock.sleep(ms: 200)
            rig.user(.mouseMoved, at: CGPoint(x: 400 + i, y: 300))
        }
    }
    let result = await outcome
    mover.cancel()
    #expect(result == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentClicks.isEmpty)
    #expect(Double(rig.clock.now().nanoseconds - answeredAt.nanoseconds) / 1_000_000 >= 3000, "only after the give-up time")
}

@Test(.timeLimit(.minutes(1)))
func aRealClickWhileTheApprovedCommandRunsPauses() async throws {
    let rig = WindowRig(turns: [approveTurn])
    rig.sink.onPost { [rig] e in
        if e.type == .leftMouseDown, e.isTagged { rig.user(.mouseDown, at: CGPoint(x: 400, y: 300)) }
    }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    await rig.loop.confirmPending(true, source: .userInterface)
    let result = await outcome
    #expect(result == .paused(.userInterrupt(.mouse)), "once the command runs, any input is a takeover")
}

@Test(.timeLimit(.minutes(1)))
func doubleEscapeInTheWindowStops() async throws {
    let rig = WindowRig(turns: [approveTurn, VM.turn(["done \"replanned\""])])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickInTheHUD()
    await rig.loop.confirmPending(true, source: .userInterface)
    try await rig.clock.sleep(ms: 700)
    rig.user(.keyDown, key: 53) // Escape
    rig.user(.keyUp, key: 53)
    try await rig.clock.sleep(ms: 200)
    rig.user(.keyDown, key: 53)
    rig.user(.keyUp, key: 53)
    #expect(await outcome == .stopped)
    #expect(rig.agentClicks.isEmpty)
}
