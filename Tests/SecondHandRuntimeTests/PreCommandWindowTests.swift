import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Synchronization
import Testing
@testable import SecondHandRuntime

// The person's input around a prompt, and the last-moment check of an approved command
// (docs/agent-loop.md, "Answers and the user's input"). The real arbiter and executor with
// the default quiet periods (pointer 600 ms, click 1.2 s, keyboard 800 ms), the loop, Hands
// and the model on one virtual clock.

private typealias VM = VirtualModel

/// A context provider whose answer the test changes (focus moving to another app).
private final class SwitchableContext: ActionContextProvider {
    private let current: Mutex<ActionContext>
    init(_ c: ActionContext) { current = Mutex(c) }
    func set(_ c: ActionContext) { current.withLock { $0 = c } }
    func context(at screenPoint: CGPoint?) async -> ActionContext { current.withLock { $0 } }
}

private let textEdit = ActionContext(frontmostBundleID: "com.apple.TextEdit", targetAXRole: "AXTextArea")

/// An Accessibility lookup that takes `ms` (a slow app), on the virtual clock.
private struct SlowContext: ActionContextProvider {
    let clock: VirtualClock
    let ms: Int
    func context(at screenPoint: CGPoint?) async -> ActionContext {
        try? await clock.sleep(ms: ms)
        return textEdit
    }
}

/// Confirms every click, and also every key and typing command when asked to.
private struct ConfirmPolicy: SafetyPolicy {
    var keys = false
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        switch command.command {
        case .click: .confirm(reason: "Click Send to email Pat?")
        case .key, .type, .typeDelta: keys ? .confirm(reason: "Press it?") : .allow
        default: .allow
        }
    }
}

private struct WindowRig {
    let clock = VirtualClock()
    let arbiter = InputArbiter()
    let sink: RecordingEventSink
    let executor: InputExecutor
    let actor: VirtualModel
    let frames = FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)])
    let loop: AgentLoop

    init(turns: [[VirtualModel.Step]], policy: any SafetyPolicy = ConfirmPolicy(), context: (any ActionContextProvider)? = nil,
         slowLookupMs: Int? = nil, lateEventsMs: Int? = nil) {
        sink = RecordingEventSink(clock: clock)
        var c = InputExecutor.Configuration()
        c.defaultSpeed = .instant
        executor = InputExecutor(sink: sink, arbiter: arbiter, clock: clock, pointer: FixedPointerLocator(CGPoint(x: 10, y: 10)), configuration: c)
        actor = VirtualModel(clock: clock, turns: turns, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
        let safety = VirtualModel(clock: clock, turns: Array(repeating: VM.reply("CONFIRM\nsends it"), count: 8))
        var settings = testAgentSettings()
        settings.interruptEventGraceMs = 2000
        let clock = self.clock
        let lookups: (any ActionContextProvider)? = slowLookupMs.map { SlowContext(clock: clock, ms: $0) } ?? context
        let executor = self.executor
        let hands: any ActionExecutor = lateEventsMs.map { DelayedInterrupts(inner: executor, clock: clock, ms: $0) } ?? executor
        loop = AgentLoop(dependencies: AgentDependencies(frames: frames, executor: hands, overlay: RecordingOverlay(), model: actor, safety: policy,
                                                         context: lookups,
                                                         clock: clock, roles: [.safety: safety],
                                                         latch: InputExecutorLatch(executor)),
                         settings: settings)
        clock.startAutoAdvance()
    }

    /// Real input as the tap reports it, stamped now (or at `stamp`).
    func user(_ kind: TapEvent.Kind, at p: CGPoint = CGPoint(x: 700, y: 40), key: Int64 = 0, stamp: MonotonicInstant? = nil) {
        arbiter.observe(TapEvent(kind: kind, location: p, keyCode: key, at: stamp ?? clock.now()))
    }

    /// Input just after the answer, before the approved command could begin: stamped 1 ms
    /// after now, given before the answer is applied (virtual time stands still meanwhile).
    func justAfterTheAnswer(_ kind: TapEvent.Kind, at p: CGPoint = CGPoint(x: 400, y: 300), key: Int64 = 0) {
        user(kind, at: p, key: key, stamp: MonotonicInstant(nanoseconds: clock.now().nanoseconds &+ 1_000_000))
    }

    func clickAllow() {
        user(.mouseDown)
        user(.mouseUp)
    }

    func clickElsewhere() {
        user(.mouseDown, at: CGPoint(x: 400, y: 300))
        user(.mouseUp, at: CGPoint(x: 400, y: 300))
    }

    func type(_ key: Int64) {
        user(.keyDown, key: key)
        user(.keyUp, key: key)
    }

    func waitFor(_ match: (AgentState) -> Bool) async -> Bool {
        for await s in loop.stateChanges where match(s) { return true }
        return false
    }

    func sleep(_ ms: Int) async { try? await clock.sleep(ms: ms) }

    var agentClicks: [EventSnapshot] { sink.events.filter { $0.type == .leftMouseDown && $0.isTagged } }
    var agentKeyDowns: [Int64] { sink.events.filter { $0.type == .keyDown && $0.isTagged }.map(\.keyCode) }
    var agentTyped: String { sink.events.filter { $0.isTagged && $0.type == .keyDown }.map(\.unicode).joined() }
}

private func isConfirmation(_ s: AgentState) -> Bool { if case .waitingForUser(.confirmation) = s { true } else { false } }
private func isQuestion(_ s: AgentState) -> Bool { if case .waitingForUser(.question) = s { true } else { false } }
private func ms(_ a: MonotonicInstant, _ b: UInt64) -> Double { Double(Int64(bitPattern: b &- a.nanoseconds)) / 1_000_000 }

/// key a engages Hands; the click needs approval; then done.
private let approveTurn: [VM.Step] = VM.turn(["key a", "click 100,100", "done \"sent\""])
private let replanned: [VM.Step] = VM.turn(["done \"replanned\""])

private func notes(_ input: TurnInput) -> [String] { input.notes.compactMap { if case .text(let t) = $0 { t } else { nil } } }

// MARK: - Input during the prompt

@Test(.timeLimit(.minutes(1)))
func usingTheMacDuringThePromptThenAllowReplans() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickElsewhere()        // into another app
    rig.type(0)                 // types there
    rig.user(.scroll, at: CGPoint(x: 400, y: 300))
    await rig.sleep(3000)
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "replanned", verified: nil), "no pause")
    #expect(rig.agentClicks.isEmpty, "the approved click, planned before the person used the Mac, did not run")
    let sent = await rig.actor.sent
    try #require(sent.count == 2, "one new turn")
    #expect(notes(sent[1]).contains { $0.hasPrefix("The user clicked, typed or scrolled while the prompt was open") })
    #expect(!sent[1].notes.contains(.confirmation(approved: true)), "the approval is not carried over")
}

@Test(.timeLimit(.minutes(1)))
func aDoubleClickOnAllowReplans() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.clickAllow() // the second click of a double-click
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(!sent[1].notes.contains(.confirmation(approved: true)))
}

// MARK: - Check A: the approval is bound to what was reviewed

@Test(.timeLimit(.minutes(1)))
func aScreenChangeUnderTheTargetDuringThePromptStopsTheApprovedClick() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.frames.push(FakeFrameSource.makeFrame(2, changeScore: 0.5)) // something else is under the target now
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.contains { $0.seq == 2 && $0.outcome == .failed(reason: "not run: the screen or focus changed after it was approved") })
    #expect(notes(sent[1]).contains { $0.hasPrefix("The screen or focus changed after the user approved") })
}

@Test(.timeLimit(.minutes(1)))
func aClickElsewhere300msAfterAllowReplans() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "hold shift", "click 100,100", "done \"sent\""]), replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.mouseMoved) // on the way to another place
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(300)
    rig.clickElsewhere()
    rig.frames.push(FakeFrameSource.makeFrame(2, changeScore: 0.5))
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty, "no grace: a click after the answer always re-plans")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("The user clicked, typed or scrolled after answering") })
}

@Test(.timeLimit(.minutes(1)))
func anApprovedTypeAfterFocusMovedToAnotherAppDoesNotRun() async throws {
    let context = SwitchableContext(textEdit)
    let rig = WindowRig(turns: [VM.turn(["key a", "type \"hello\"", "done \"typed\""]), replanned], policy: ConfirmPolicy(keys: true), context: context)
    async let outcome = rig.loop.run(task: "type hello")
    #expect(await rig.waitFor(isConfirmation))
    #expect(await rig.loop.pendingPromptID != nil)
    await rig.loop.confirmPending(true, source: .userInterface) // the first prompt: for key a
    #expect(await rig.waitFor(isConfirmation))
    context.set(ActionContext(frontmostBundleID: "com.apple.mail", targetAXRole: "AXTextField")) // focus moved to Mail
    await rig.loop.confirmPending(true, source: .programmatic)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentTyped.isEmpty, "nothing was typed into Mail")
}

// MARK: - The answering gesture

@Test(.timeLimit(.minutes(1)))
func allowWithAStillPointerRunsTheApprovedCommandAtOnce() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    let click = try #require(rig.agentClicks.first)
    #expect(ms(answeredAt, click.time) < 100, "no click quiet period after Allow (took \(ms(answeredAt, click.time)) ms)")
}

@Test(.timeLimit(.minutes(1)))
func pointerMovementAfterAllowDelaysThroughThePointerQuietPeriod() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    rig.justAfterTheAnswer(.mouseMoved) // the hand moves the pointer away
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "sent", verified: nil), "no pause")
    let click = try #require(rig.agentClicks.first)
    #expect(ms(answeredAt, click.time) >= 600)
}

@Test(.timeLimit(.minutes(1)))
func returnAsTheAnswerWithItsUpLaterRunsTheApprovedCommand() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.user(.keyDown, key: 36) // Return presses Allow
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(650)
    rig.user(.keyUp, key: 36)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks.count == 1)
    #expect(await rig.actor.sent.count == 1, "no re-plan")
}

@Test(.timeLimit(.minutes(1)))
func anAnsweringKeyDownDeliveredLateStillRunsTheApprovedCommand() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    let pressed = rig.clock.now()
    await rig.sleep(5)
    rig.justAfterTheAnswer(.mouseMoved) // the command waits for the pointer to rest
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(100)
    rig.user(.keyDown, key: 36, stamp: pressed) // Return's event arrives after the answer
    await rig.sleep(550)
    rig.user(.keyUp, key: 36)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks.count == 1)
    #expect(await rig.actor.sent.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aButtonDownJustAfterTheAnswerReplansOnceAndTheNewTurnRuns() async throws {
    let rig = WindowRig(turns: [approveTurn, VM.turn(["key c", "done \"replanned\""])])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.mouseDown)
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(300)
    rig.user(.mouseUp, at: CGPoint(x: 400, y: 300))
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty)
    #expect(await rig.actor.sent.count == 2, "one re-plan")
    #expect(rig.agentKeyDowns == [0, 8], "key a, then the new turn's key c: nothing is stuck")
}

// MARK: - Held input

/// Review finding 7: pressing shift again used to count as the next command, so the
/// pointer moving during the last-moment lookup (200 ms in a slow app) paused the run.
@Test(.timeLimit(.minutes(1)))
func pointerMovementAfterShiftIsPressedAgainDoesNotPause() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "hold shift", "click 100,100", "done \"sent\""])], slowLookupMs: 200)
    async let outcome = rig.loop.run(task: "shift-click")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(100) // shift is down again; the click's last-moment lookup is under way
    rig.user(.mouseMoved, at: CGPoint(x: 420, y: 300))
    #expect(await outcome == .done(summary: "sent", verified: nil), "re-pressing shift is not the next command: movement only delays")
    let click = try #require(rig.agentClicks.first)
    #expect(click.flags.contains(.maskShift), "still a shift-click")
}

@Test(.timeLimit(.minutes(1)))
func aClickWhileShiftIsPressedAgainReleasesItAndReplans() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "hold shift", "click 100,100", "done \"sent\""]), replanned])
    async let outcome = rig.loop.run(task: "shift-click")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.mouseMoved)
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(200)
    rig.clickElsewhere()
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty)
    #expect(await !rig.executor.isHolding, "shift is not left down")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.contains("What you held was let go") })
}

// MARK: - Questions

@Test(.timeLimit(.minutes(1)))
func noCommandPlannedBeforeAQuestionsAnswerRuns() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\"", "key z"]), VM.turn(["key b", "done \"opened\""])], policy: AllowAllPolicy())
    async let outcome = rig.loop.run(task: "open it")
    #expect(await rig.waitFor(isQuestion))
    rig.clickElsewhere() // the person types in another app first
    rig.type(0)
    await rig.sleep(1000)
    rig.type(3)
    let answeredAt = rig.clock.now()
    await rig.loop.answerPending("notes", source: .userInterface)
    #expect(await outcome == .done(summary: "opened", verified: nil), "input before the answer does not count")
    #expect(rig.agentKeyDowns == [0, 11], "key a and the new turn's key b; key z, planned before the answer, never ran")
    let sentAt = await rig.actor.sentAt
    try #require(sentAt.count == 2)
    #expect(sentAt[1] >= answeredAt, "the next turn's frame was taken after the answer")
}

@Test(.timeLimit(.minutes(1)))
func typingDuringTheModelCallAfterAnAnswerDropsThatTurn() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\""]), VM.turn(ttftMs: 2000, ["key b", "done \"stale\""]),
                                VM.turn(["done \"fresh\""])], policy: AllowAllPolicy())
    async let outcome = rig.loop.run(task: "open it")
    #expect(await rig.waitFor(isQuestion))
    rig.type(3)
    await rig.loop.answerPending("notes", source: .userInterface)
    await rig.sleep(1000) // the next turn is with the model
    rig.type(0)
    #expect(await outcome == .done(summary: "fresh", verified: nil))
    #expect(rig.agentKeyDowns == [0], "the turn in flight was planned before the person typed: its key never ran")
}

// MARK: - Terminal answers

@Test(.timeLimit(.minutes(1)))
func aTerminalApprovedClickRunsWhenItsRegionIsUnchanged() async throws {
    let context = SwitchableContext(textEdit)
    let rig = WindowRig(turns: [approveTurn], context: context)
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    context.set(ActionContext(frontmostBundleID: "com.apple.Terminal", targetAXRole: "AXTextArea")) // the terminal is in front
    rig.type(16) // y
    rig.type(36) // Return
    await rig.loop.confirmPending(true, source: .terminal)
    #expect(await outcome == .done(summary: "sent", verified: nil), "typing the answer is the answering act")
    #expect(rig.agentClicks.count == 1, "the element under the target is unchanged")
}

@Test(.timeLimit(.minutes(1)))
func aTerminalApprovedKeyDoesNotRunWhenFocusIsOnTheTerminal() async throws {
    let context = SwitchableContext(textEdit)
    let rig = WindowRig(turns: [VM.turn(["key cmd+s", "done \"saved\""]), replanned], policy: ConfirmPolicy(keys: true), context: context)
    async let outcome = rig.loop.run(task: "save")
    #expect(await rig.waitFor(isConfirmation))
    context.set(ActionContext(frontmostBundleID: "com.apple.Terminal", targetAXRole: "AXTextArea"))
    rig.type(16)
    await rig.loop.confirmPending(true, source: .terminal)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentKeyDowns.isEmpty, "cmd+s did not go to the terminal")
}

// MARK: - Takeover, give-up, stop

@Test(.timeLimit(.minutes(1)))
func aRealClickWhileTheApprovedCommandRunsPauses() async throws {
    let rig = WindowRig(turns: [approveTurn])
    rig.sink.onPost { [rig] e in
        if e.type == .leftMouseDown, e.isTagged { rig.user(.mouseDown, at: CGPoint(x: 400, y: 300)) }
    }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .paused(.userInterrupt(.mouse)), "once the command runs, any input is a takeover")
}

@Test(.timeLimit(.minutes(1)))
func inputThatNeverGoesQuietPausesAfterTheGiveUpTime() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    rig.justAfterTheAnswer(.mouseMoved)
    await rig.loop.confirmPending(true, source: .userInterface)
    let mover = Task {
        for i in 0..<60 {
            await rig.sleep(200)
            rig.user(.mouseMoved, at: CGPoint(x: 400 + i, y: 300))
        }
    }
    let result = await outcome
    mover.cancel()
    #expect(result == .paused(.userInterrupt(.mouse)))
    #expect(rig.agentClicks.isEmpty)
    #expect(ms(answeredAt, rig.clock.now().nanoseconds) >= 3000)
}

@Test(.timeLimit(.minutes(1)))
func doubleEscapeStraightAfterAnAnswerStops() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.keyDown, key: 53)
    rig.justAfterTheAnswer(.keyDown, key: 53) // both presses inside the window, before anything ran
    await rig.loop.confirmPending(true, source: .userInterface)
    let stoppedAt = rig.clock.now()
    #expect(await outcome == .stopped)
    #expect(rig.agentClicks.isEmpty)
    #expect(await rig.actor.sent.count == 1, "stopped, not re-planned")
    #expect(ms(stoppedAt, rig.clock.now().nanoseconds) < 100)
}

@Test(.timeLimit(.minutes(1)))
func doubleEscapeDuringAQuietWaitStops() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.mouseMoved) // the approved click waits for the pointer to rest
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(200)
    rig.user(.keyDown, key: 53)
    await rig.sleep(100)
    rig.user(.keyDown, key: 53)
    #expect(await outcome == .stopped)
    #expect(rig.agentClicks.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func doubleEscapeWhilePausedStops() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.mouseMoved)
    await rig.loop.confirmPending(true, source: .userInterface)
    let mover = Task { for i in 0..<40 { await rig.sleep(200); rig.user(.mouseMoved, at: CGPoint(x: 400 + i, y: 300)) } }
    #expect(await outcome == .paused(.userInterrupt(.mouse)))
    mover.cancel()
    rig.user(.keyDown, key: 53)
    rig.user(.keyDown, key: 53)
    #expect(await eventually { await rig.loop.state == .idle }, "a paused run stops on a double Escape")
    #expect(await rig.loop.resume() == .stopped)
}

@Test(.timeLimit(.minutes(1)))
func aStopDuringAReplansQuietWaitReturnsAtOnce() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    rig.justAfterTheAnswer(.mouseDown) // re-plan: it waits for the person to go quiet
    await rig.loop.confirmPending(true, source: .userInterface)
    let mover = Task { for i in 0..<40 { await rig.sleep(100); rig.user(.mouseMoved, at: CGPoint(x: 400 + i, y: 300)) } }
    await rig.sleep(500)
    let stopAt = rig.clock.now()
    await rig.loop.stop()
    #expect(await outcome == .stopped)
    mover.cancel()
    #expect(ms(stopAt, rig.clock.now().nanoseconds) < 100, "the quiet wait ended with the stop")
    #expect(await rig.actor.sent.count == 1)
}

// MARK: - Runs and windows

@Test(.timeLimit(.minutes(1)))
func aSecondRunOnTheSameLoopIsNotRefused() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\""]), VM.turn(["done \"one\""]), VM.turn(["key b", "done \"two\""])],
                        policy: AllowAllPolicy())
    async let first = rig.loop.run(task: "one")
    #expect(await rig.waitFor(isQuestion))
    rig.type(3)
    await rig.loop.answerPending("notes", source: .userInterface)
    #expect(await first == .done(summary: "one", verified: nil))
    #expect(await rig.executor.windowActed == nil, "the window does not outlive the run")
    rig.clickElsewhere() // between the runs
    await rig.sleep(1500)
    #expect(await rig.loop.run(task: "two") == .done(summary: "two", verified: nil))
    #expect(rig.agentKeyDowns == [0, 11], "run 2's first command ran")
}

/// Delivers the executor's interrupt events to the loop `ms` late, on the virtual clock.
private actor DelayedInterrupts: ActionExecutor {
    nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private let inner: any ActionExecutor
    private let forwarder: Task<Void, Never>

    init(inner: any ActionExecutor, clock: VirtualClock, ms: Int) {
        self.inner = inner
        let (stream, cont) = AsyncStream<UserInterrupt>.makeStream()
        userInterrupts = stream
        let source = inner.userInterrupts
        forwarder = Task {
            for await i in source {
                try? await clock.sleep(ms: ms)
                cont.yield(i)
            }
        }
    }

    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt { await inner.execute(command, mapper: mapper) }
    func abortAll(reason: String) async { await inner.abortAll(reason: reason) }
    func shutOff(reason: String) async { await inner.shutOff(reason: reason) }
}

/// Review finding 3: when Hands refuses a command because the person acted, the loop takes
/// the re-plan path itself: the turn is dropped, the model is not told of an approval, and
/// a `done` later in that turn is not accepted.
@Test(.timeLimit(.minutes(1)))
func whenHandsRefusesBecauseThePersonActedTheLoopReplans() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned], slowLookupMs: 200, lateEventsMs: 3000)
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(100) // during the last-moment lookup; the loop hears of it only later
    rig.clickElsewhere()
    #expect(await outcome == .done(summary: "replanned", verified: nil), "the old turn's done was not accepted")
    #expect(rig.agentClicks.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(!sent[1].notes.contains(.confirmation(approved: true)))
    #expect(await rig.executor.windowActed != true, "the window does not stay open with the person marked as acting")
}

/// Review finding 8c: when Hands lets go of everything after a failed command, the loop's
/// record of held input follows, so nothing is pressed again later.
@Test(.timeLimit(.minutes(1)))
func aFailedCommandClearsTheLoopsRecordOfHeldInput() async throws {
    let rig = WindowRig(turns: [VM.turn(["hold shift", "key b"]), approveTurn])
    let once = Mutex(true)
    rig.sink.onPost { [rig] e in
        // Right after shift goes down the first time, the next post (key b) fails.
        if e.type == .flagsChanged, e.flags.contains(.maskShift), once.withLock({ let first = $0; $0 = false; return first }) {
            rig.sink.failNextPosts(1)
        }
    }
    async let outcome = rig.loop.run(task: "x")
    #expect(await rig.waitFor(isConfirmation)) // turn 2's approved click
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    let shiftDowns = rig.sink.events.filter { $0.isTagged && $0.type == .flagsChanged && $0.flags.contains(.maskShift) }
    #expect(shiftDowns.count == 1, "shift was let go when key b failed and is not pressed again")
}
