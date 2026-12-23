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

/// A frame source whose `waitForSettle` waits on the virtual clock until no frame has come
/// for the quiet period (the fake's own answers at once).
private final class SettlingFrames: FrameSource {
    let inner: FakeFrameSource
    let clock: VirtualClock
    init(inner: FakeFrameSource, clock: VirtualClock) {
        self.inner = inner
        self.clock = clock
    }
    var frames: AsyncStream<FrameInfo> { inner.frames }
    func latest() -> FrameInfo? { inner.latest() }
    func frameInfo(_ id: FrameID) -> FrameInfo? { inner.frameInfo(id) }
    func encode(_ id: FrameID, as encoding: ImageEncoding, maxLongSide: Int?) async throws -> EncodedFrame {
        try await inner.encode(id, as: encoding, maxLongSide: maxLongSide)
    }
    func hasChanged(since: FrameID, near: CGPoint?, radius: CGFloat) -> Bool { inner.hasChanged(since: since, near: near, radius: radius) }
    func hasChanged(since: FrameID, until: FrameID?, near: CGPoint?, radius: CGFloat) -> Bool {
        inner.hasChanged(since: since, until: until, near: near, radius: radius)
    }
    func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int) async -> SettleResult {
        let start = clock.now()
        var last = inner.latest()?.id
        var quietSince = start
        while true {
            try? await clock.sleep(ms: 10)
            let now = inner.latest()?.id
            if now != last { last = now; quietSince = clock.now() }
            if clock.ms(since: quietSince) >= Double(minQuietMs) { return SettleResult(frameID: last, changed: true, timedOut: false) }
            if clock.ms(since: start) >= Double(timeoutMs) { return SettleResult(frameID: last, changed: true, timedOut: true) }
        }
    }
}

private let editorPID: Int32 = 100
private let terminalPID: Int32 = 200
private let ownPID: Int32 = 300

/// An element by identity: in app `pid`, with `frontmost` in front.
private func element(_ name: String, pid: Int32 = editorPID, frontmost: Int32 = editorPID) -> TargetIdentity {
    TargetIdentity(pid: pid, frontmostPID: frontmost, element: TargetToken(name), window: TargetToken("window-\(pid)"), isOwnProcess: pid == ownPID)
}

/// Element identities the test changes as it goes (`TargetIdentifying`).
private final class FakeTargets: TargetIdentifying {
    private let answer: Mutex<@Sendable (CGPoint?) -> TargetIdentity?>
    private let calls = Mutex(0)
    init(_ answer: @escaping @Sendable (CGPoint?) -> TargetIdentity?) { self.answer = Mutex(answer) }
    func set(_ answer: @escaping @Sendable (CGPoint?) -> TargetIdentity?) { self.answer.withLock { $0 = answer } }
    var lookups: Int { calls.withLock { $0 } }
    func identity(at point: CGPoint?) async -> TargetIdentity? {
        calls.withLock { $0 += 1 }
        return answer.withLock { $0 }(point)
    }
}

/// Confirms every click, and also every key and typing command when asked to.
private struct ConfirmPolicy: SafetyPolicy {
    var keys = false
    var clicks = true
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        switch command.command {
        case .click, .drag: clicks ? .confirm(reason: "Click Send to email Pat?") : .allow
        case .key, .type, .typeDelta: keys ? .confirm(reason: "Press it?") : .allow
        default: .allow
        }
    }
}

/// A model that looks: it picks each turn from what it is sent (and the turn's number).
private struct Responder {
    let pick: @Sendable (TurnInput, Int) -> [VirtualModel.Step]
}

private struct WindowRig {
    let clock: VirtualClock
    let arbiter = InputArbiter()
    let tap: VirtualTap
    let sink: RecordingEventSink
    let executor: InputExecutor
    let actor: VirtualModel
    let frames = FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)])
    let loop: AgentLoop

    init(turns: [[VirtualModel.Step]], clock: VirtualClock = VirtualClock(), policy: any SafetyPolicy = ConfirmPolicy(),
         context: (any ActionContextProvider)? = nil,
         targets: (any TargetIdentifying)? = nil, slowLookupMs: Int? = nil, lateEventsMs: Int? = nil,
         settling: Bool = false, watcher watcherTurns: [[VirtualModel.Step]]? = nil,
         respond: Responder? = nil, launcher: (any AppLauncher)? = nil, handsLookupMs: Int? = nil,
         configure: (inout AgentSettings) -> Void = { _ in }) {
        self.clock = clock
        sink = RecordingEventSink(clock: clock)
        tap = VirtualTap(arbiter: arbiter, clock: clock)
        tap.watch(sink)
        var c = InputExecutor.Configuration()
        c.defaultSpeed = .instant
        // With `handsLookupMs`, Hands' own gate looks up the context first, taking that long.
        var handsGate: InputGate?
        var handsContext: (any ActionContextProvider)?
        if let ms = handsLookupMs {
            handsGate = { _, _ in InputGateVerdict.allow }
            handsContext = SlowContext(clock: clock, ms: ms)
        }
        executor = InputExecutor(sink: sink, arbiter: arbiter, clock: clock, pointer: FixedPointerLocator(CGPoint(x: 10, y: 10)),
                                 gate: handsGate, contextProvider: handsContext, configuration: c)
        actor = VirtualModel(clock: clock, turns: turns, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440),
                             respond: respond?.pick)
        let safety = VirtualModel(clock: clock, turns: Array(repeating: VM.reply("CONFIRM\nsends it"), count: 8))
        let watcher = VirtualModel(clock: clock, turns: watcherTurns ?? Array(repeating: VM.reply("YES\nthe screen shows it"), count: 20))
        var settings = testAgentSettings()
        settings.interruptEventGraceMs = 2000
        // These suites check the focus rules and the window around prompts, with flows
        // written as one turn that ends with `done` after keyboard input. The `done` rule
        // (a `done` waits for the picture after input) has its own tests (SpeedLoopTests,
        // ElementLoopTests, and below where a test sets this off), so here `done` is taken
        // at once after keys, as before.
        settings.doneUnseen = true
        configure(&settings)
        let clock = self.clock
        let source: any FrameSource = settling ? SettlingFrames(inner: frames, clock: clock) : frames
        let lookups: (any ActionContextProvider)? = slowLookupMs.map { SlowContext(clock: clock, ms: $0) } ?? context
        let executor = self.executor
        let hands: any ActionExecutor = lateEventsMs.map { DelayedInterrupts(inner: executor, clock: clock, ms: $0) } ?? executor
        loop = AgentLoop(dependencies: AgentDependencies(frames: source, executor: hands, overlay: RecordingOverlay(), model: actor, safety: policy,
                                                         context: lookups,
                                                         clock: clock, roles: [.safety: safety, .watcher: watcher],
                                                         latch: InputExecutorLatch(executor), targets: targets, launcher: launcher),
                         settings: settings)
        clock.startAutoAdvance()
    }

    /// Real input as the tap reports it, stamped now (or at `stamp`).
    func user(_ kind: TapEvent.Kind, at p: CGPoint = CGPoint(x: 700, y: 40), key: Int64 = 0, stamp: MonotonicInstant? = nil,
              repeats: Bool = false, flags: CGEventFlags = []) {
        tap.send(TapEvent(kind: kind, location: p, keyCode: key, flagsRaw: flags.rawValue, isAutorepeat: repeats, at: stamp ?? clock.now()))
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
/// The turn after it: a `done` in the same reply as a click waits for the next picture, which shows it sent.
private let sentTurn: [VM.Step] = VM.turn(["done \"sent\""])
private let replanned: [VM.Step] = VM.turn(["done \"replanned\""])

private func notes(_ input: TurnInput) -> [String] { input.notes.compactMap { if case .text(let t) = $0 { t } else { nil } } }

/// `approveTurn` ran as planned: its key and the approved click in the first turn (no re-plan),
/// and a second turn only because its `done` waited for the picture after the click.
private func ranAsApproved(_ sent: [TurnInput]) -> Bool {
    sent.count == 2 && sent[1].receipts.prefix(2).map(\.outcome) == [.ok, .ok] && sent[1].receipts.last?.isHeldBack == true
}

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
    await rig.sleep(120)
    rig.clickAllow() // the second click of a double-click, before the app answered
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

/// Review 3, item 5: the approved command waits a short fixed hold after the answer
/// (`answerHoldMs`, 400 ms), then runs if the pointer is still.
@Test(.timeLimit(.minutes(1)))
func allowWithAStillPointerRunsTheApprovedCommandAfterTheHold() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    let click = try #require(rig.agentClicks.first)
    #expect(ms(answeredAt, click.time) >= 400, "held after the answer (took \(ms(answeredAt, click.time)) ms)")
    #expect(ms(answeredAt, click.time) < 500, "no click quiet period after Allow (took \(ms(answeredAt, click.time)) ms)")
}

@Test(.timeLimit(.minutes(1)))
func pointerMovementAfterAllowDelaysThroughThePointerQuietPeriod() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn])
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
    let rig = WindowRig(turns: [approveTurn, sentTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.user(.keyDown, key: 36) // Return presses Allow
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(650)
    rig.user(.keyUp, key: 36)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks.count == 1)
    #expect(ranAsApproved(await rig.actor.sent), "no re-plan")
}

/// The tap lags 100 ms: Return's event arrives after the answer. Hands syncs with the tap
/// before judging the answer, so it is the gesture.
@Test(.timeLimit(.minutes(1)))
func anAnsweringKeyDownDeliveredLateStillRunsTheApprovedCommand() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.tap.lagMs = 100
    rig.user(.keyDown, key: 36) // Return presses Allow; the app answers before the tap reports it
    await rig.sleep(5)
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    await rig.sleep(600)
    rig.user(.keyUp, key: 36)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks.count == 1)
    #expect(ranAsApproved(await rig.actor.sent), "no re-plan")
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
    let rig = WindowRig(turns: [VM.turn(["key a", "hold shift", "click 100,100", "done \"sent\""]), sentTurn], slowLookupMs: 200)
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
    #expect(notes(sent[1]).contains { $0.contains("What you held (shift) was let go") })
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
    let rig = WindowRig(turns: [approveTurn, sentTurn], context: context)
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
    let rig = WindowRig(turns: [approveTurn, sentTurn])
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
    let rig = WindowRig(turns: [approveTurn, sentTurn])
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
    let rig = WindowRig(turns: [approveTurn, sentTurn])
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
    let rig = WindowRig(turns: [approveTurn, sentTurn])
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
    let rig = WindowRig(turns: [VM.turn(["hold shift", "key b"]), approveTurn, sentTurn])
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

// MARK: - Review 3, item 1: a double-click over two prompts

/// The model asks twice in a row. The double-click's first click answers the first prompt;
/// the second prompt may not open until the window after that answer has passed, so the
/// second click lands in that window and re-plans: it never approves the second prompt.
@Test(.timeLimit(.minutes(1)))
func aDoubleClickNeverApprovesTheNextPrompt() async throws {
    let rig = WindowRig(turns: [VM.turn(["confirm \"Send to Pat?\"", "confirm \"Also delete the draft folder?\"", "key b"]), replanned],
                        policy: AllowAllPolicy())
    let prompts = Mutex<[String]>([])
    let watcher = Task {
        for await u in rig.loop.updates { if case .confirmationNeeded(let reason, _) = u { prompts.withLock { $0.append(reason) } } }
    }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    await rig.sleep(150)
    rig.clickAllow() // the second click of the double-click
    if await rig.loop.pendingPromptID != nil { await rig.loop.confirmPending(true, source: .userInterface) }
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    watcher.cancel()
    #expect(!rig.agentKeyDowns.contains(11), "key b never ran")
    #expect(prompts.withLock { $0 } == ["Send to Pat?"], "the second prompt was never shown")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("The user clicked, typed or scrolled after answering") })
}

/// The loop's own layer on top of the app's debounce: an answer in the app whose press came
/// within 500 ms of the previous answer is refused and the prompt stays up.
@Test(.timeLimit(.minutes(1)))
func anAnswerPressedRightAfterThePreviousOneIsRefused() async throws {
    let rig = WindowRig(turns: [VM.turn(["confirm \"Send to Pat?\"", "confirm \"Also delete the draft folder?\"", "key b", "done \"both\""])],
                        policy: AllowAllPolicy()) { $0.answerHoldMs = 100 }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await rig.waitFor(isConfirmation), "the second prompt, after the hold")
    let pressed = rig.clock.now()
    rig.clickAllow() // within 500 ms of the first answer
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .tooSoon)
    #expect(await rig.loop.pendingPromptID != nil, "the prompt is still up")
    #expect(rig.agentKeyDowns.isEmpty)
    await rig.sleep(1500)
    rig.clickAllow() // a deliberate answer
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "both", verified: nil), "the refused press does not count against the real answer")
    #expect(rig.agentKeyDowns == [11])
    #expect(ms(pressed, rig.clock.now().nanoseconds) >= 1500)
}

// MARK: - Review 3, item 2: a lagging tap

/// A click elsewhere and the Allow click are delivered after the answer. With a 150 ms lag
/// the sync catches up and sees both; with 1 s the sync gives up (and without it the
/// approved click would begin before the late events arrived).
@Test(.timeLimit(.minutes(1)), arguments: [150, 1000])
func aLaggingTapNeverTurnsAClickElsewhereIntoTheAnswer(lagMs: Int) async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.tap.lagMs = lagMs
    await rig.sleep(1000)
    rig.clickElsewhere()
    await rig.sleep(300)
    rig.clickAllow()
    await rig.sleep(80)
    await rig.loop.confirmPending(true, source: .userInterface) // the app answered; the tap has not caught up
    let result = await outcome
    #expect(result == .done(summary: "replanned", verified: nil) || result == .paused(.userInterrupt(.mouse)), "re-plan or pause, got \(result)")
    #expect(rig.agentClicks.isEmpty, "never the approved click (lag \(lagMs) ms)")
}

/// An answer with no press at all (an Accessibility press on the button) is legitimate:
/// nothing is excused.
@Test(.timeLimit(.minutes(1)))
func anAccessibilityPressAnswersWithoutAGesture() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func anAccessibilityPressAfterAClickElsewhereReplans() async throws {
    let rig = WindowRig(turns: [approveTurn, replanned])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickElsewhere()
    await rig.sleep(3000)
    await rig.loop.confirmPending(true, source: .userInterface) // no press gave it
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty, "the click elsewhere is not excused as the answer")
}

/// Once the approved command has begun, the gesture is never reassigned: a press stamped
/// before the answer that arrives now is a takeover.
@Test(.timeLimit(.minutes(1)))
func aLatePressFromBeforeTheAnswerAfterTheCommandBeganPauses() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "click 100,100", "wait 2000", "key c", "done \"sent\""])])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    let before = MonotonicInstant(nanoseconds: rig.clock.now().nanoseconds &+ 50_000_000)
    await rig.sleep(100)
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await eventually { rig.agentClicks.count == 1 })
    rig.user(.keyDown, key: 0, stamp: before) // during the prompt, delivered only now
    #expect(await outcome == .paused(.userInterrupt(.keyboard)))
    #expect(rig.agentKeyDowns == [0], "key c, after the takeover, never ran")
}

// MARK: - Review 3, item 3: commands after the model's own confirm

/// CLI `--on-confirm ask`: the person answers in a terminal pane, which now has focus. The
/// `type` after the model's `confirm` is held to where focus was when the prompt was raised.
@Test(.timeLimit(.minutes(1)))
func aTypeAfterTheModelsConfirmDoesNotGoToTheTerminal() async throws {
    let targets = FakeTargets { _ in element("form-field") }
    let rig = WindowRig(turns: [VM.turn(["confirm \"Fill in the form?\"", "type \"hello\"", "done \"filled\""]), replanned],
                        policy: AllowAllPolicy(), targets: targets)
    async let outcome = rig.loop.run(task: "fill it in")
    #expect(await rig.waitFor(isConfirmation))
    targets.set { _ in element("terminal-pane", pid: terminalPID, frontmost: terminalPID) }
    rig.type(16) // y
    rig.type(36) // Return
    await rig.loop.confirmPending(true, source: .terminal)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentTyped.isEmpty, "hello was not typed into the terminal")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.contains { $0.seq == 2 && $0.outcome == .failed(reason: "not run: the screen or focus changed after it was approved") })
}

@Test(.timeLimit(.minutes(1)))
func aTypeAfterTheModelsConfirmRunsWhenFocusIsUnchanged() async throws {
    let targets = FakeTargets { _ in element("form-field") }
    let rig = WindowRig(turns: [VM.turn(["confirm \"Fill in the form?\"", "type \"hello\"", "done \"filled\""])], policy: AllowAllPolicy(), targets: targets)
    async let outcome = rig.loop.run(task: "fill it in")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "filled", verified: nil))
    #expect(rig.agentTyped == "hello")
}

// MARK: - Review 3, item 4: identity, our own UI, liveness

@Test(.timeLimit(.minutes(1)))
func anApprovedDragWhoseDropPointChangedDoesNotRun() async throws {
    let targets = FakeTargets { p in element(p.map { "at-\(Int($0.x))" } ?? "focus") }
    let rig = WindowRig(turns: [VM.turn(["drag 100,100 -> 300,300", "done \"moved\""]), replanned], targets: targets)
    async let outcome = rig.loop.run(task: "move it")
    #expect(await rig.waitFor(isConfirmation))
    targets.set { p in
        guard let p else { return element("focus") }
        return element(p.x > 200 ? "something-else" : "at-\(Int(p.x))") // another element at the drop point
    }
    await rig.loop.confirmPending(true, source: .programmatic)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.sink.events.filter { $0.type == .leftMouseDown && $0.isTagged }.isEmpty, "the drag did not start")
}

/// The HUD grows during a prompt: the hit-test at the target finds Second Hand's own window.
/// That is never the target, so the screen check decides (unchanged here): it runs.
@Test(.timeLimit(.minutes(1)))
func ourOwnWindowUnderTheTargetFallsBackToTheScreenCheck() async throws {
    let targets = FakeTargets { p in element(p == nil ? "focus" : "send-button") }
    let rig = WindowRig(turns: [approveTurn, sentTurn], targets: targets)
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    targets.set { p in p == nil ? element("focus") : element("hud-pill", pid: ownPID) }
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(rig.agentClicks.count == 1)
}

/// Focus sits in Second Hand's own panel for 300 ms after the answer, then returns: the
/// keyboard check waits for it (up to 500 ms) and runs.
@Test(.timeLimit(.minutes(1)))
func focusInOurOwnPanelForAMomentIsWaitedOut() async throws {
    let clock = Mutex<VirtualClock?>(nil)
    let ownUntil = Mutex<UInt64>(0)
    let targets = FakeTargets { _ in
        let now = clock.withLock { $0?.now().nanoseconds ?? 0 }
        return now < ownUntil.withLock { $0 } ? element("hud-field", pid: ownPID) : element("doc")
    }
    let rig = WindowRig(turns: [VM.turn(["key cmd+s", "done \"saved\""]), replanned], policy: ConfirmPolicy(keys: true), targets: targets) {
        $0.answerHoldMs = 0
    }
    clock.withLock { $0 = rig.clock }
    async let outcome = rig.loop.run(task: "save")
    #expect(await rig.waitFor(isConfirmation))
    ownUntil.withLock { $0 = rig.clock.now().nanoseconds &+ 300_000_000 }
    await rig.loop.confirmPending(true, source: .programmatic)
    #expect(await outcome == .done(summary: "saved", verified: nil))
    #expect(rig.agentKeyDowns == [1], "cmd+s went to the document")
}

/// The same command refused by the last-moment check twice in a row: the run pauses with
/// words for the user instead of asking a third time. Each time the model brings the app
/// forward first (a click, which runs), and each time the answer at the terminal takes the
/// focus away again.
@Test(.timeLimit(.minutes(1)))
func theSameCommandRefusedTwicePausesWithAReason() async throws {
    let targets = FakeTargets { _ in element("doc") }
    let rig = WindowRig(turns: [VM.turn(["key cmd+s", "done \"saved\""]), VM.turn(["click 50,50", "key cmd+s", "done \"saved\""])],
                        policy: ConfirmPolicy(keys: true, clicks: false), targets: targets)
    rig.sink.onPost { e in if e.type == .leftMouseDown, e.isTagged { targets.set { _ in element("doc") } } } // the app comes forward
    async let outcome = rig.loop.run(task: "save")
    #expect(await rig.waitFor(isConfirmation))
    targets.set { _ in element("terminal-pane", pid: terminalPID, frontmost: terminalPID) }
    await rig.loop.confirmPending(true, source: .terminal)
    #expect(await rig.waitFor(isConfirmation), "asked again after the re-plan")
    targets.set { _ in element("terminal-pane", pid: terminalPID, frontmost: terminalPID) }
    await rig.loop.confirmPending(true, source: .terminal)
    #expect(await outcome == .paused(.targetChanged("The target app is not in front. Click it, then Resume.")))
    #expect(rig.agentKeyDowns.isEmpty, "cmd+s never went to the terminal")
    #expect(rig.agentClicks.count == 1)
    #expect(await rig.actor.sent.count == 2, "not asked a third time")
}

/// Held keys are pressed again only where they were held: the same check, first.
@Test(.timeLimit(.minutes(1)))
func aHeldKeyIsNotPressedAgainWhenTheFocusMoved() async throws {
    let targets = FakeTargets { p in element(p == nil ? "doc" : "send-button") }
    let rig = WindowRig(turns: [VM.turn(["hold shift", "click 100,100", "done \"sent\""]), replanned], targets: targets)
    async let outcome = rig.loop.run(task: "shift-click")
    #expect(await rig.waitFor(isConfirmation))
    targets.set { p in p == nil ? element("terminal-pane", pid: terminalPID, frontmost: terminalPID) : element("send-button") }
    rig.type(16)
    await rig.loop.confirmPending(true, source: .terminal)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    let shiftDowns = rig.sink.events.filter { $0.isTagged && $0.type == .flagsChanged && $0.flags.contains(.maskShift) }
    #expect(shiftDowns.count == 1, "shift was not pressed again into the terminal")
    #expect(rig.agentClicks.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.contains("What you held (shift) was let go") })
}

// MARK: - Review 3, item 5: a hand that moves just after Allow

/// A 2 pt move 30 ms after Allow, with a 20 ms lookup: the hold keeps the command from
/// beginning, the move only delays it through the pointer quiet period, and it runs.
@Test(.timeLimit(.minutes(1)))
func aSmallMoveJustAfterAllowDelaysTheClickAndDoesNotPause() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn], slowLookupMs: 20)
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    await rig.loop.confirmPending(true, source: .userInterface)
    let moved = Task {
        try? await rig.clock.sleep(nanoseconds: answeredAt.nanoseconds &+ 30_000_000 &- rig.clock.now().nanoseconds)
        rig.user(.mouseMoved, at: CGPoint(x: 702, y: 40)) // 2 pt: more than jitter
    }
    #expect(await outcome == .done(summary: "sent", verified: nil), "not a pause")
    _ = await moved.value
    let click = try #require(rig.agentClicks.first)
    #expect(ms(answeredAt, click.time) >= 630, "after the pointer quiet period from the move (took \(ms(answeredAt, click.time)) ms)")
}

// MARK: - Review 3, item 6: input around a question

/// A drag that starts before a question's answer and drops after it: the drop is the
/// person acting after the answer.
@Test(.timeLimit(.minutes(1)))
func aDropAfterAQuestionsAnswerReplans() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\""]), VM.turn(["done \"fresh\""])], policy: AllowAllPolicy())
    async let outcome = rig.loop.run(task: "open it")
    #expect(await rig.waitFor(isQuestion))
    rig.user(.mouseDown, at: CGPoint(x: 400, y: 300)) // picks something up
    await rig.sleep(100)
    rig.user(.mouseDragged, at: CGPoint(x: 420, y: 320))
    await rig.sleep(100)
    rig.type(36) // and answers with Return in the HUD
    await rig.loop.answerPending("notes", source: .userInterface)
    await rig.sleep(200)
    rig.user(.mouseDragged, at: CGPoint(x: 500, y: 400))
    rig.user(.mouseUp, at: CGPoint(x: 500, y: 400)) // drops it
    let droppedAt = rig.clock.now()
    #expect(await outcome == .done(summary: "fresh", verified: nil))
    let sent = await rig.actor.sent, sentAt = await rig.actor.sentAt
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("The user clicked, typed or scrolled after answering") })
    #expect(sentAt[1] >= droppedAt, "the next frame was taken after the drop")
}

/// A key held from before the prompt (pressed while the safety check ran, before Hands
/// was in control) keeps repeating during it: the person is typing.
@Test(.timeLimit(.minutes(1)))
func aKeyRepeatingDuringThePromptMeansThePersonActed() async throws {
    let rig = WindowRig(turns: [VM.turn(["click 100,100", "done \"sent\""]), replanned])
    async let outcome = rig.loop.run(task: "send it")
    await rig.sleep(800) // the click is parsed (700 ms) and under review
    rig.user(.keyDown, key: 0)
    #expect(await rig.waitFor(isConfirmation))
    for _ in 0..<3 {
        await rig.sleep(50)
        rig.user(.keyDown, key: 0, repeats: true)
    }
    rig.user(.keyUp, key: 0)
    await rig.sleep(1000)
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(rig.agentClicks.isEmpty)
}

/// After a question's answer the screen is still changing from the person's last action:
/// the next turn's frame is taken once it settled.
@Test(.timeLimit(.minutes(1)))
func theFrameAfterAQuestionsAnswerIsTakenOnceTheScreenSettled() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\""]), VM.turn(["done \"fresh\""])], policy: AllowAllPolicy(), settling: true) {
        $0.turnSettleTimeoutMs = 1500 // long, so the screen settles (the tests' settings shorten it)
    }
    async let outcome = rig.loop.run(task: "open it")
    #expect(await rig.waitFor(isQuestion))
    await rig.loop.answerPending("notes", source: .voice)
    let changing = Task {
        for id in UInt64(2)...6 {
            rig.frames.push(FakeFrameSource.makeFrame(id, changeScore: 0.3))
            try? await rig.clock.sleep(ms: 60)
        }
    }
    #expect(await outcome == .done(summary: "fresh", verified: nil))
    _ = await changing.value
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].frames.last?.info.id == FrameID(6), "the settled frame, not one from while it changed")
}

// MARK: - Review 3, item 7: held keys are named when they are let go

@Test(.timeLimit(.minutes(1)))
func aReplanAfterAHeldKeyWasLetGoForThePromptSaysSo() async throws {
    let rig = WindowRig(turns: [VM.turn(["hold shift", "click 100,100", "done \"sent\""]), replanned])
    async let outcome = rig.loop.run(task: "shift-click")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickElsewhere() // using the Mac while the prompt is open
    await rig.sleep(1500)
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.contains("What you held (shift) was let go") })
}

@Test(.timeLimit(.minutes(1)))
func aFailedCommandThatLetGoOfHeldKeysSaysSo() async throws {
    let rig = WindowRig(turns: [VM.turn(["hold shift", "key b"]), VM.turn(["done \"ok\""])], policy: AllowAllPolicy())
    let once = Mutex(true)
    rig.sink.onPost { [rig] e in
        if e.type == .flagsChanged, e.flags.contains(.maskShift), once.withLock({ let first = $0; $0 = false; return first }) {
            rig.sink.failNextPosts(1)
        }
    }
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.contains("Second Hand let go of what you held (shift)") })
}

// MARK: - Review 3 and 4, item 9: see before you type

/// A desktop for the keyboard-focus rules, as the loop's Accessibility lookups see it
/// (`TargetIdentifying`). Keyboard focus changes only when a test schedules it, some
/// milliseconds after the agent's key or click (`later`), never at the moment of the post.
/// It logs what was typed into which app (the app that had focus when the key was posted).
private final class Desktop: TargetIdentifying, @unchecked Sendable {
    struct Typed: Equatable { var app: String; var text: String }
    private let lock = NSLock()
    private let clock: VirtualClock
    private var focus: TargetIdentity?
    private var under: @Sendable (CGPoint) -> TargetIdentity?
    private var typedLog: [Typed] = []
    private var returnsIn: [String] = []
    private var moveOnNextRead: TargetIdentity?
    /// Called for each key down Hands posts (key code, flags), before it is logged.
    var react: (@Sendable (Desktop, Int64, CGEventFlags) -> Void)?
    /// Called for each click Hands posts.
    var clicked: (@Sendable (Desktop, CGPoint) -> Void)?

    init(clock: VirtualClock, focus: TargetIdentity?, under: @escaping @Sendable (CGPoint) -> TargetIdentity? = { _ in nil }) {
        self.clock = clock
        self.focus = focus
        self.under = under
    }

    func setFocus(_ t: TargetIdentity?) { lock.withLock { focus = t } }
    /// The next focus read answers as now, then the focus is `t`: a move right after a check,
    /// the worst moment for it (the key Hands posts next goes to `t`).
    func moveAfterNextRead(to t: TargetIdentity) { lock.withLock { moveOnNextRead = t } }
    /// Changes something at virtual time `instant` (not relative to when the task starts).
    func at(_ instant: MonotonicInstant, _ change: @escaping @Sendable (Desktop) -> Void) {
        Task { [self] in
            let now = clock.now().nanoseconds
            if instant.nanoseconds > now { try? await clock.sleep(nanoseconds: instant.nanoseconds - now) }
            change(self)
        }
    }
    var focused: TargetIdentity? { lock.withLock { focus } }
    /// Changes something `ms` from now (on the virtual clock).
    func later(_ ms: Int, _ change: @escaping @Sendable (Desktop) -> Void) {
        Task { [self] in
            try? await clock.sleep(ms: ms)
            change(self)
        }
    }
    var typed: [Typed] { lock.withLock { typedLog } }
    func typed(in app: String) -> String { typed.filter { $0.app == app }.map(\.text).joined() }
    var returns: [String] { lock.withLock { returnsIn } }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        lock.withLock {
            if let point { return under(point) }
            let now = focus
            if let m = moveOnNextRead {
                moveOnNextRead = nil
                focus = m
            }
            return now
        }
    }

    /// Follows what Hands posts.
    func watch(_ sink: RecordingEventSink) {
        sink.onPost { [self] e in
            guard e.isTagged else { return }
            if e.type == .leftMouseDown { clicked?(self, e.location); return }
            guard e.type == .keyDown else { return }
            let app = focused?.appName ?? "nowhere"
            if e.keyCode == 36 { lock.withLock { returnsIn.append(app) } }
            react?(self, e.keyCode, e.flags)
            let text = e.unicode.filter { !$0.isNewline && $0 != "\t" && !($0.asciiValue.map { $0 < 32 } ?? false) }
            guard !text.isEmpty, e.flags.intersection([.maskCommand, .maskControl]).isEmpty else { return }
            lock.withLock {
                if let last = typedLog.last, last.app == app { typedLog[typedLog.count - 1].text += text } else { typedLog.append(Typed(app: app, text: text)) }
            }
        }
    }
}

/// A focused element: in app `pid` (`bundle`), window `window`, element `element` (nil: an app
/// without element data, known only by its window).
private func focus(_ name: String, pid: Int32, bundle: String, window: String = "main", element: String?, role: String = "AXTextField",
                   says: String = "text field", title: String? = nil) -> TargetIdentity {
    TargetIdentity(pid: pid, frontmostPID: pid, element: element.map { TargetToken("\(pid)-\($0)") }, window: TargetToken("\(pid)-\(window)"),
                   appName: name, roleDescription: element == nil ? nil : says, title: title, bundleID: bundle, role: element == nil ? nil : role,
                   windowTitle: window, parent: element.map { _ in TargetToken("\(pid)-\(window)-content") },
                   takesText: element == nil ? nil : ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"].contains(role))
}

private let chatPrompt = focus("Claude", pid: 10, bundle: "com.anthropic.claudefordesktop", element: "prompt", role: "AXTextArea", says: "text area", title: "Prompt")
private let spotlightField = focus("Spotlight", pid: 20, bundle: "com.apple.Spotlight", window: "panel", element: "search", title: "Spotlight Search")
private let calculator = focus("Calculator", pid: 30, bundle: "com.apple.calculator", element: "display", role: "AXGroup", says: "group")
private let document = focus("TextEdit", pid: 41, bundle: "com.apple.TextEdit", element: "doc", role: "AXTextArea", says: "text area")

private func newFrame(_ rig: WindowRig) { rig.frames.push(FakeFrameSource.makeFrame(rig.frames.latest()!.id.rawValue + 1, changeScore: 0.4)) }

/// The receipt of a command held back after `what` (L2: not a failure; the model sends it again).
private func heldBack(after what: String) -> ReceiptOutcome {
    .failed(reason: "not run: \(what) ended this turn; you now see the screen after it. Send this again if it still applies.")
}

private func looksFirst(_ s: inout AgentSettings) {
    s.turnSettleTimeoutMs = 1500 // long, so the screen settles before the next turn's frame
    s.maxTurns = 12
}

/// p1: the live run that typed into a chat app. A model that looks: from the chat app it opens
/// Spotlight (and writes its whole plan); once the focus line says Spotlight it types the app's
/// name and Return; once it says Calculator, the sum. The panel takes focus `panelMs` after
/// cmd+space; the screen changes at once (so `wait-change` returns before the focus moves).
@Test(.timeLimit(.minutes(1)), arguments: [100, 1500])
func theSpotlightRunTypesNothingIntoTheChatApp(panelMs: Int) async throws {
    let done = "done \"Calculator is open with 17 × 23 = 391 shown on the display.\""
    let model = Responder { input, turn in
        let f = input.focus ?? ""
        if f.hasPrefix("Calculator") { return VM.turn(["type \"17*23\"", "key return", "wait-change", done]) }
        if f.hasPrefix("Spotlight") {
            return VM.turn(["type \"Calculator\"", "key return", "wait-change 2000", "type \"17*23\"", "key return", "wait-change", done])
        }
        if turn == 1 {
            return VM.turn(["key cmd+space", "wait-change", "type \"Calculator\"", "wait-change 2000", "key return", "wait-change 2000",
                            "type \"17*23\"", "key return", "wait-change", done])
        }
        return VM.turn(["wait-change 3000"]) // the panel is not in focus yet: look again
    }
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let wired = WindowRig(turns: [], clock: clock, policy: AllowAllPolicy(), targets: desktop, settling: true, respond: model, configure: looksFirst)
    desktop.watch(wired.sink)
    desktop.react = { [wired] d, code, flags in
        if code == 49, flags.contains(.maskCommand) { // Spotlight opens; it takes focus a moment later
            newFrame(wired)
            d.later(panelMs) { d in d.setFocus(spotlightField); newFrame(wired) }
        } else if code == 36, d.focused == spotlightField { // Spotlight closes; Calculator comes forward later
            d.later(30) { d in d.setFocus(chatPrompt); newFrame(wired) }
            d.later(400) { d in d.setFocus(calculator); newFrame(wired) }
        }
    }
    let outcome = await wired.loop.run(task: "Open the Calculator app and work out 17 times 23.")
    #expect(outcome == .done(summary: "Calculator is open with 17 × 23 = 391 shown on the display.", verified: nil))
    #expect(desktop.typed(in: "Claude").isEmpty, "nothing typed into the chat app")
    #expect(!desktop.returns.contains("Claude"), "and nothing sent there")
    #expect(desktop.typed == [.init(app: "Spotlight", text: "Calculator"), .init(app: "Calculator", text: "17*23")], "the sum once, into Calculator")
    let sent = await wired.actor.sent
    #expect(sent.first?.focus == "Claude, text area \"Prompt\"", "the model is shown the keyboard focus")
    #expect(sent.first.map { _ in true } == true)
    #expect(sent.dropFirst().first?.receipts.contains { $0.seq == 3 && $0.outcome == heldBack(after: "key cmd+space") } == true,
            "type after cmd+space waited for a new frame")
    print("[see before you type] Spotlight flow, panel after \(panelMs) ms: \(sent.count) actor turns")
}

/// p2: a focus lookup that returns nothing is unknown, and unknown equals nothing.
@Test(.timeLimit(.minutes(1)))
func anUnknownFocusRefusesTyping() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: nil)
    let rig = WindowRig(turns: [VM.turn(["type \"hello\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[0].focus == "unknown")
    #expect(sent[1].receipts.contains {
        $0.seq == 1 && $0.outcome == .failed(reason: "not run: nothing that takes typing had keyboard focus; click the field first, then type, in the same turn.")
    })
}

/// p3: an app without element data is known by its window from the window list: typing goes
/// only into the window seen in the frame.
@Test(.timeLimit(.minutes(1)))
func anAppWithoutElementDataTypesOnlyIntoTheSeenWindow() async throws {
    let first = focus("Game", pid: 50, bundle: "com.example.game", window: "w1", element: nil)
    let second = focus("Game", pid: 50, bundle: "com.example.game", window: "w2", element: nil)
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: first)
    let rig = WindowRig(turns: [VM.turn(["type \"hi\"", "wait 200", "type \"there\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    let opened = Mutex(false)
    desktop.react = { d, _, _ in if opened.withLock({ let o = $0; $0 = true; return !o }) { d.later(100) { $0.setFocus(second) } } } // the app opens a window by itself
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed == [.init(app: "Game", text: "hi")], "not into the new window")
    #expect(await rig.actor.sent.first?.focus == "Game (no focused element reported)")
}

/// p4: a click on something that does not take focus (a Dock icon), then typing: the focus
/// never arrives there, so the typing waits for a new frame.
@Test(.timeLimit(.minutes(1)))
func aClickOnADockIconThenTypeAndReturnDoesNotGoToTheChatApp() async throws {
    let dockIcon = TargetIdentity(pid: 60, frontmostPID: 10, element: TargetToken("dock-calculator"), window: TargetToken("dock-window"),
                                  appName: "Dock", roleDescription: "application dock item", bundleID: "com.apple.dock", role: "AXDockItem")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt) { _ in dockIcon }
    let rig = WindowRig(turns: [VM.turn(["click 40,1780", "type \"17*23\"", "key return"]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "work it out") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty, "nothing typed into the chat app")
    #expect(desktop.returns.isEmpty, "nothing sent")
}

/// p5: the focus moves between two streamed pieces of one `type`: typing stops at that piece.
@Test(.timeLimit(.minutes(1)))
func aFocusMoveMidTypeStopsAtThePieceBoundary() async throws {
    let other = focus("Chat", pid: 99, bundle: "com.example.chat", element: "box", role: "AXTextArea", says: "text area")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let text = "hello world, this is a longer sentence"
    // On the turn's second line, so its two halves stream 200 ms apart.
    let rig = WindowRig(turns: [VM.turn(msPerLine: 400, ["say \"typing\"", "type \"\(text)\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    let moved = Mutex(false)
    desktop.react = { d, _, _ in if moved.withLock({ let o = $0; $0 = true; return !o }) { d.later(20) { $0.setFocus(other) } } } // another app takes focus
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    let typed = desktop.typed(in: "TextEdit")
    #expect(!typed.isEmpty && typed.count < text.count && text.hasPrefix(typed), "the first piece only (\(typed))")
    #expect(desktop.typed(in: "Chat").isEmpty)
}

/// p6: U+0003 (what keypad Enter produces) in typed text is a Return; other control
/// characters are never typed.
@Test(.timeLimit(.minutes(1)))
func keypadEnterInTypedTextIsAReturn() async throws {
    let field = focus("Forms", pid: 43, bundle: "com.example.forms", element: "name")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: field)
    let rig = WindowRig(turns: [VM.turn(["type \"hi\\u0003\"", "type \"more\""]), VM.turn(["type \"a\\u0007b\"", "done \"ok\""]),
                                VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    // The focus stays in the field after the Return, so "more" follows (rule 1). Streamed, the
    // text before the control character may already be typed; the character itself and what
    // follows never are.
    #expect(desktop.typed(in: "Forms") == "himorea", "never the bell character or what follows it")
    #expect(desktop.returns == ["Forms"], "U+0003 was posted as Return")
    let sent = await rig.actor.sent
    try #require(sent.count == 3)
    #expect(sent[2].receipts.contains {
        $0.seq == 1 && $0.outcome == .failed(reason: "not run: the text has a control character that Second Hand does not type; send the text without it.")
    })
}

/// p8: three lines into a document's text area, in one turn: Return there is a line break
/// while the same element keeps focus.
@Test(.timeLimit(.minutes(1)))
func threeLinesIntoADocumentInOneTurn() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let rig = WindowRig(turns: [VM.turn(["type \"one\\ntwo\\nthree\"", "done \"written\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "write three lines") == .done(summary: "written", verified: nil))
    #expect(desktop.typed(in: "TextEdit") == "onetwothree")
    #expect(desktop.returns == ["TextEdit", "TextEdit"])
    #expect(await rig.actor.sent.count == 1, "one turn")
}

/// Rule 1: the focus is still in the same field after the Return, so the turn goes on.
@Test(.timeLimit(.minutes(1)))
func returnInASingleLineFieldGoesOnWhileTheFocusStays() async throws {
    let field = focus("Forms", pid: 43, bundle: "com.example.forms", element: "name")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: field)
    let rig = WindowRig(turns: [VM.turn(["type \"a\\nb\"", "type \"c\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Forms") == "abc")
    #expect(desktop.returns == ["Forms"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == [.ok, .ok], "both ran in the first turn")
}

@Test(.timeLimit(.minutes(1)))
func clickAFieldThenTypeThenReturnRunsInOneTurn() async throws {
    let field = focus("Notes", pid: 40, bundle: "com.apple.Notes", element: "title")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt) { _ in field }
    desktop.clicked = { d, _ in d.later(250) { $0.setFocus(field) } } // the field takes focus after `type` arrived (100 ms)
    let rig = WindowRig(turns: [VM.turn(["click 300,300", "type \"hello\"", "key return", "done \"typed\""]), VM.turn(["done \"typed\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "type hello") == .done(summary: "typed", verified: nil))
    #expect(desktop.typed == [.init(app: "Notes", text: "hello")], "nothing went to the chat app before the focus arrived")
    #expect(desktop.returns == ["Notes"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2, "the input in one turn; the done after the click waits for the next picture")
    #expect(sent[1].receipts.prefix(3).map(\.outcome) == [.ok, .ok, .ok])
}

@Test(.timeLimit(.minutes(1)))
func clickAFieldSelectAllAndReplaceRunsInOneTurn() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt) { _ in document }
    desktop.clicked = { d, _ in d.later(60) { $0.setFocus(document) } }
    let rig = WindowRig(turns: [VM.turn(["click 500,500", "key cmd+a", "type \"new text\"", "done \"replaced\""]), VM.turn(["done \"replaced\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "replace it") == .done(summary: "replaced", verified: nil))
    #expect(desktop.typed == [.init(app: "TextEdit", text: "new text")])
    let sent = await rig.actor.sent
    try #require(sent.count == 2, "the input in one turn; the done after the click waits for the next picture")
    #expect(sent[1].receipts.prefix(3).map(\.outcome) == [.ok, .ok, .ok])
}

@Test(.timeLimit(.minutes(1)))
func aFormFilledWithTabRunsInOneTurn() async throws {
    let fields = ["first", "last", "year"].map { focus("Contacts", pid: 42, bundle: "com.apple.AddressBook", element: $0) }
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: fields[0])
    desktop.react = { d, code, _ in
        guard code == 48, let i = fields.firstIndex(where: { $0 == d.focused }) else { return }
        d.later(40) { $0.setFocus(fields[min(i + 1, 2)]) } // Tab: the next field, a moment later
    }
    let rig = WindowRig(turns: [VM.turn(["type \"Ada\"", "key tab", "type \"Lovelace\\t1815\"", "done \"filled\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "fill it") == .done(summary: "filled", verified: nil))
    #expect(desktop.typed(in: "Contacts") == "AdaLovelace1815")
    #expect(await rig.actor.sent.count == 1, "one turn")
}

@Test(.timeLimit(.minutes(1)))
func aSheetThatOpensBeforeTypeDropsIt() async throws {
    let doc = focus("TextEdit", pid: 44, bundle: "com.apple.TextEdit", element: "doc", role: "AXTextArea", says: "text area")
    let sheet = focus("TextEdit", pid: 44, bundle: "com.apple.TextEdit", window: "save-sheet", element: "name", title: "Save As")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: doc)
    let rig = WindowRig(turns: [VM.turn(["type \"draft\"", "wait 300", "type \"report\"", "key return", "done \"saved\""]),
                                VM.turn(["type \"report\"", "done \"named\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    let opened = Mutex(false)
    // A sheet appears by itself, after "draft" (five keys, 20 ms apart) and before "report".
    desktop.react = { d, _, _ in if opened.withLock({ let o = $0; $0 = true; return !o }) { d.later(200) { $0.setFocus(sheet) } } }
    #expect(await rig.loop.run(task: "save it as report") == .done(summary: "named", verified: nil))
    #expect(desktop.typed == [.init(app: "TextEdit", text: "draftreport")], "report typed once, after the sheet was seen")
    #expect(desktop.returns.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].focus == "TextEdit, text field \"Save As\"")
}

/// Change 2: without `verifyDone` (the default, `--verify-done never`) no watcher call is made.
/// A `done` written in the same turn as input waits for the next picture (live, a `done` taken
/// at once after keys reported wrong results); with `doneUnseen` it is taken at once.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aBlindDoneHasNoWatcherCallWithVerificationOff(doneUnseen: Bool) async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let rig = WindowRig(turns: [VM.turn(["type \"milk\"", "done \"wrote milk\""]), VM.turn(["done \"wrote milk\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop, watcher: []) {
        $0.verifyDone = false
        $0.doneUnseen = doneUnseen
    }
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "write milk") == .done(summary: "wrote milk", verified: nil), "taken as given")
    #expect(await rig.actor.sent.count == (doneUnseen ? 1 : 2), doneUnseen ? "no extra actor turn" : "one more turn, with the picture after the typing")
    #expect(desktop.typed == [.init(app: "TextEdit", text: "milk")], "typed once")
}

/// With `verifyDone` (`--verify-done always` or `unseen`) a blind `done` is still always checked.
@Test(.timeLimit(.minutes(1)))
func aBlindDoneIsCheckedWhenVerificationIsOn() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let rig = WindowRig(turns: [VM.turn(["type \"milk\"", "done \"wrote milk\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop) {
        $0.verifyDone = true
        $0.verifyDoneOnlyWhenUnseen = true
    }
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "write milk") == .done(summary: "wrote milk", verified: true), "the blind one was checked by the watcher")
}

@Test(.timeLimit(.minutes(1)))
func aBlindDoneTheWatcherCannotCheckIsNotTaken() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "done \"blind\""]), VM.turn(["done \"seen\""])], policy: AllowAllPolicy(), watcher: []) {
        $0.verifyDone = true
    }
    #expect(await rig.loop.run(task: "x") == .done(summary: "seen", verified: nil), "the next turn, with a fresh frame, said done")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("Your done came in the same turn as input") })
}

/// Rule 1: Return commits (here: sends) while the focus stays where it was, so the turn goes on
/// in the same window. The safety policy still asks before every send in a messaging app
/// (`returnInAMessagingAppAsksFirstAndADenyIsRefused`); this policy allows all.
@Test(.timeLimit(.minutes(1)))
func typeAfterReturnInTheSameWindowGoesOn() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let rig = WindowRig(turns: [VM.turn(["type \"hello\"", "key return", "type \"and more\"", "key return"]), VM.turn(["done \"ok\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "say hello") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Claude") == "helloand more")
    #expect(desktop.returns == ["Claude", "Claude"])
    #expect(await rig.actor.sent.count == 2, "both lines in the first turn")
}

// MARK: Sending needs a yes

private struct FocusContext: ActionContextProvider {
    let context: ActionContext
    func context(at screenPoint: CGPoint?) async -> ActionContext { context }
}

@Test(.timeLimit(.minutes(1)))
func returnInAMessagingAppAsksFirstAndADenyIsRefused() async throws {
    let slackBox = focus("Slack", pid: 48, bundle: "com.tinyspeck.slackmacgap", element: "composer", role: "AXTextArea", says: "text area",
                         title: "Message #general")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: slackBox)
    let context = FocusContext(context: ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXTitle: "Message #general",
                                                      targetAXRole: "AXTextArea"))
    let rig = WindowRig(turns: [VM.turn(["type \"see you at 5\"", "key return", "done \"sent\""]), VM.turn(["done \"not sent\""])],
                        clock: clock, policy: DefaultSafetyPolicy(), context: context, targets: desktop)
    desktop.watch(rig.sink)
    let reasons = Mutex<[String]>([])
    let watcher = Task { for await u in rig.loop.updates { if case .confirmationNeeded(let r, _) = u { reasons.withLock { $0.append(r) } } } }
    // No send verb in the request (one would approve the send: RequestApprovalLoopTests).
    async let outcome = rig.loop.run(task: "write see you at 5 in general")
    #expect(await rig.waitFor(isConfirmation))
    await rig.loop.confirmPending(false, source: .programmatic) // `--on-confirm deny`
    #expect(await outcome == .done(summary: "not sent", verified: nil))
    watcher.cancel()
    #expect(reasons.withLock { $0 }.first?.hasPrefix("This would send what is typed in Slack.") == true)
    #expect(desktop.typed(in: "Slack") == "see you at 5")
    #expect(desktop.returns.isEmpty, "Return was never pressed")
}

/// p7: a browser box with an unusual role is a message box by its placeholder.
@Test(.timeLimit(.minutes(1)))
func returnInABrowserPostBoxAsksFirst() async throws {
    let box = TargetIdentity(pid: 70, frontmostPID: 70, element: TargetToken("post-box"), window: TargetToken("70-main"), appName: "Chrome Canary",
                             roleDescription: "group", bundleID: "com.google.Chrome.canary", role: "AXGroup", placeholder: "Post text")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: box)
    let context = FocusContext(context: ActionContext(frontmostBundleID: "com.google.Chrome.canary", targetAXRole: "AXGroup"))
    let rig = WindowRig(turns: [VM.turn(["key return", "done \"posted\""]), VM.turn(["done \"not posted\""])], clock: clock, policy: DefaultSafetyPolicy(),
                        context: context, targets: desktop)
    desktop.watch(rig.sink)
    async let outcome = rig.loop.run(task: "finish the post") // "the post" is a noun: it approves nothing
    #expect(await rig.waitFor(isConfirmation), "the placeholder says Post")
    await rig.loop.confirmPending(false, source: .programmatic)
    #expect(await outcome == .done(summary: "not posted", verified: nil))
    #expect(desktop.returns.isEmpty)
}

/// Phase 10: in a chat app's "New message" view the focus is in the recipient picker (a combo
/// box). Return there picks the recipient; it sends nothing, so nothing asks.
@Test(.timeLimit(.minutes(1)))
func returnInAChatAppsRecipientPickerDoesNotAsk() async throws {
    let to = focus("Slack", pid: 48, bundle: "com.tinyspeck.slackmacgap", element: "to", role: "AXComboBox", says: "combo box", title: "To:")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: to)
    let context = FocusContext(context: ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXTitle: "To:", targetAXRole: "AXComboBox"))
    let rig = WindowRig(turns: [VM.turn(["type \"Clay\"", "key return", "done \"picked\""])], clock: clock, policy: DefaultSafetyPolicy(),
                        context: context, targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "start a new message to Clay") == .done(summary: "picked", verified: nil))
    #expect(desktop.typed(in: "Slack") == "Clay")
    #expect(desktop.returns == ["Slack"], "Return was pressed, with no prompt")
}

/// The same for a search field, known by its subrole (the loop reads it with the focus).
@Test(.timeLimit(.minutes(1)))
func returnInAChatAppsSearchFieldDoesNotAsk() async throws {
    let search = TargetIdentity(pid: 48, frontmostPID: 48, element: TargetToken("48-search"), window: TargetToken("48-main"), appName: "Slack",
                                roleDescription: "search text field", title: "Search", bundleID: "com.tinyspeck.slackmacgap", role: "AXTextField",
                                subrole: "AXSearchField", windowTitle: "main", parent: TargetToken("48-main-content"), takesText: true)
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: search)
    // The context's role alone would count it as a message box: the subrole decides.
    let context = FocusContext(context: ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXRole: "AXTextField"))
    let rig = WindowRig(turns: [VM.turn(["type \"budget\"", "key return", "done \"found\""])], clock: clock, policy: DefaultSafetyPolicy(),
                        context: context, targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "find the budget thread") == .done(summary: "found", verified: nil))
    #expect(desktop.returns == ["Slack"])
}

// MARK: Rules B to E, one by one

/// The app moves focus to another field of the same window by itself: not the expected element.
@Test(.timeLimit(.minutes(1)))
func aFocusMoveToAnotherFieldOfTheSameWindowStops() async throws {
    let name = focus("Forms", pid: 45, bundle: "com.example.forms", element: "name"), code = focus("Forms", pid: 45, bundle: "com.example.forms", element: "code")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: name)
    let rig = WindowRig(turns: [VM.turn(["type \"Ada\"", "wait 200", "type \"Lovelace\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    let moved = Mutex(false)
    // After "Ada" (three keys, 20 ms apart), before "Lovelace".
    desktop.react = { d, _, _ in if moved.withLock({ let o = $0; $0 = true; return !o }) { d.later(120) { $0.setFocus(code) } } }
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Forms") == "Ada")
}

/// Some apps rebuild their elements: the same role and frame in the same window counts.
@Test(.timeLimit(.minutes(1)))
func aRebuiltElementWithTheSameRoleAndFrameCounts() async throws {
    func field(_ token: String) -> TargetIdentity {
        TargetIdentity(pid: 46, frontmostPID: 46, element: TargetToken(token), window: TargetToken("46-main"), appName: "Forms",
                       roleDescription: "text field", bundleID: "com.example.forms", role: "AXTextField", frame: CGRect(x: 100, y: 100, width: 200, height: 24),
                       windowTitle: "Sign up", parent: TargetToken("46-form"), takesText: true)
    }
    var moved = field("name-2")
    moved.frame = CGRect(x: 101, y: 100, width: 200, height: 25) // within 2 points
    let rebuilt = moved
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: field("name-1"))
    let rig = WindowRig(turns: [VM.turn(["type \"Ada\"", "wait 200", "type \" Lovelace\"", "done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    let once = Mutex(false)
    desktop.react = { d, _, _ in if once.withLock({ let o = $0; $0 = true; return !o }) { d.later(50) { $0.setFocus(rebuilt) } } }
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Forms") == "Ada Lovelace")
}

@Test(.timeLimit(.minutes(1)))
func aDragThenTypeWaitsForANewFrame() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document) { _ in document }
    let rig = WindowRig(turns: [VM.turn(["drag 100,100 -> 300,300", "type \"x\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty, "after a drag the focus is not known")
}

@Test(.timeLimit(.minutes(1)))
func aTabThatLeavesTheWindowStops() async throws {
    let field = focus("Forms", pid: 47, bundle: "com.example.forms", element: "last")
    let toolbar = focus("Forms", pid: 47, bundle: "com.example.forms", window: "inspector", element: "search")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: field)
    desktop.react = { d, code, _ in if code == 48 { d.later(40) { $0.setFocus(toolbar) } } } // Tab goes to another window
    let rig = WindowRig(turns: [VM.turn(["key tab", "type \"x\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty)
}

/// Rule 1: Return moves the focus to another element of the same window: the turn goes on there.
@Test(.timeLimit(.minutes(1)))
func aReturnThatMovesTheFocusWithinTheWindowGoesOn() async throws {
    let note = focus("Notes", pid: 49, bundle: "com.apple.Notes", element: "title", role: "AXTextArea", says: "text area")
    let body = focus("Notes", pid: 49, bundle: "com.apple.Notes", element: "body", role: "AXTextArea", says: "text area")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: note)
    desktop.react = { d, code, _ in if code == 36 { d.later(60) { $0.setFocus(body) } } } // Return moves focus to the body
    let rig = WindowRig(turns: [VM.turn(["type \"Groceries\\nmilk\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed == [.init(app: "Notes", text: "Groceriesmilk")], "milk went into the body, in the same turn")
    #expect(await rig.actor.sent.count == 2)
}

/// Rule 2: cmd+n opens a window of the same app that takes focus a moment later: the `type`
/// waits for the focus to settle and goes into the new window, in the same turn, never into
/// the old one.
@Test(.timeLimit(.minutes(1)))
func aShortcutThatOpensAWindowTypesIntoTheNewWindow() async throws {
    // Logged under its own name, to tell the windows apart.
    let fresh = focus("TextEdit, Untitled 2", pid: 41, bundle: "com.apple.TextEdit", window: "untitled-2", element: "doc", role: "AXTextArea",
                      says: "text area")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    desktop.react = { d, code, flags in if code == 45, flags.contains(.maskCommand) { d.later(300) { $0.setFocus(fresh) } } } // n
    let rig = WindowRig(turns: [VM.turn(["key cmd+n", "type \"Groceries\"", "done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed == [.init(app: "TextEdit, Untitled 2", text: "Groceries")], "typed once, into the new window, never into the old one")
    #expect(await rig.actor.sent.count == 1, "one turn")
}

// MARK: - open-app

/// The workspace, on the virtual clock: installed apps, which runs, which is in front with a
/// window. An app comes to the front `ms` after `open` (nil: never).
private final class FakeWorkspace: AppLauncher, @unchecked Sendable {
    private let lock = NSLock()
    private let clock: VirtualClock
    private var installed: [LaunchableApp]
    private var frontID: String?
    private var opens: [String] = []
    private var paths: [String] = []
    private var delays: [String: Int?] = [:]
    private var activateDelays: [String: Int] = [:]
    private var activations: [String] = []
    /// Called when an app comes to the front (a test moves the keyboard focus there).
    var cameToFront: (@Sendable (LaunchableApp) -> Void)?

    init(clock: VirtualClock, installed: [LaunchableApp], front: String? = nil) {
        self.clock = clock
        self.installed = installed
        frontID = front
    }

    func comesToFront(_ bundleID: String, afterMs ms: Int?) { lock.withLock { delays[bundleID] = ms } }
    /// The Accessibility fallback brings the app forward `ms` after `activate` (unset: never).
    func comesToFrontOnActivate(_ bundleID: String, afterMs ms: Int) { lock.withLock { activateDelays[bundleID] = ms } }
    var opened: [String] { lock.withLock { opens } }
    var openedPaths: [String] { lock.withLock { paths } }
    var activated: [String] { lock.withLock { activations } }

    func activate(_ app: LaunchableApp) async -> Bool {
        guard let id = app.bundleID else { return false }
        let delay: Int? = lock.withLock {
            activations.append(id)
            return activateDelays[id]
        }
        if let delay {
            Task { [self] in
                try? await clock.sleep(ms: delay)
                lock.withLock { frontID = id }
                cameToFront?(app)
            }
        }
        return true
    }

    func apps(named name: String) async -> [LaunchableApp] {
        lock.withLock {
            installed.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.bundleID?.caseInsensitiveCompare(name) == .orderedSame }
                .sorted { ($0.refusal == nil && $1.refusal != nil) || ($0.isRunning && !$1.isRunning) }
        }
    }

    func open(_ app: LaunchableApp) async -> Bool {
        guard let id = app.bundleID else { return false }
        let delay: Int? = lock.withLock {
            opens.append(id)
            paths.append(app.path ?? "")
            return delays[id] ?? (app.isRunning ? 80 : 600)
        }
        if let delay {
            Task { [self] in
                try? await clock.sleep(ms: delay)
                lock.withLock { frontID = id }
                cameToFront?(app)
            }
        }
        return true
    }

    func isInFront(_ app: LaunchableApp) async -> Bool { lock.withLock { frontID != nil && frontID == app.bundleID } }
}

private let calculatorApp = LaunchableApp(name: "Calculator", bundleID: "com.apple.calculator", path: "/System/Applications/Calculator.app")

/// Open an app, then type: two actor turns. The `type` in the first turn does not run (rule 3:
/// Calculator's display takes no typing); the next turn sees Calculator in front and types.
@Test(.timeLimit(.minutes(1)))
func openAnAppThenTypeTakesTwoTurns() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp], front: "com.anthropic.claudefordesktop")
    workspace.cameToFront = { _ in desktop.setFocus(calculator) }
    let done = "done \"Calculator shows 391.\""
    let model = Responder { input, _ in
        (input.focus ?? "").hasPrefix("Calculator") ? VM.turn(["type \"17*23\"", "key return", "wait-change", done])
            : VM.turn(["open-app \"Calculator\"", "type \"17*23\"", "key return"])
    }
    let rig = WindowRig(turns: [], clock: clock, policy: AllowAllPolicy(), targets: desktop, respond: model, launcher: workspace, configure: looksFirst)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "Open Calculator and work out 17 times 23.") == .done(summary: "Calculator shows 391.", verified: nil))
    #expect(workspace.opened == ["com.apple.calculator"])
    #expect(desktop.typed == [.init(app: "Calculator", text: "17*23")], "nothing typed into the chat app")
    let sent = await rig.actor.sent
    try #require(sent.count == 2, "two actor turns")
    #expect(sent[1].receipts.first { $0.seq == 1 }?.outcome == .ok)
    #expect(sent[1].receipts.contains { $0.seq == 2 && $0.outcome == heldBack(after: "open-app") }, "the type after open-app waited")
    #expect(notes(sent[1]).contains("Opened Calculator."))
    #expect(sent[1].focus == "Calculator, group")
    print("[see before you type] open an app, then type: \(sent.count) actor turns")
}

/// L2: the live exchange (open-app, then the text, then Return) with a model that re-sends
/// exactly the commands whose receipts say they were held back, and says done once nothing
/// was. The model is told plainly what ran and what to send again, never that it failed.
@Test(.timeLimit(.minutes(1)))
func aModelThatResendsWhatWasHeldBackNeedsTwoWorkingTurns() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp], front: "com.anthropic.claudefordesktop")
    workspace.cameToFront = { _ in desktop.setFocus(calculator) }
    let plan = ["open-app \"Calculator\"", "type \"17*23\"", "key return"]
    let lastTurn = Mutex<[String]>([]) // the lines of the last turn; seq n is line n
    let model = Responder { input, _ in
        let resend = lastTurn.withLock { lines in input.receipts.filter(\.isHeldBack).compactMap { lines.indices.contains($0.seq - 1) ? lines[$0.seq - 1] : nil } }
        let lines = input.receipts.isEmpty ? plan : resend.isEmpty ? ["done \"Calculator shows 391.\""] : resend
        lastTurn.withLock { $0 = lines }
        return VM.turn(lines)
    }
    let rig = WindowRig(turns: [], clock: clock, policy: AllowAllPolicy(), targets: desktop, respond: model, launcher: workspace, configure: looksFirst)
    desktop.watch(rig.sink)
    let outcome = await rig.loop.run(task: "Open Calculator and work out 17 times 23.")
    #expect(outcome == .done(summary: "Calculator shows 391.", verified: nil), "done after it saw the result: not checked")
    #expect(desktop.typed == [.init(app: "Calculator", text: "17*23")] && desktop.returns == ["Calculator"], "typed once, into Calculator")
    let sent = await rig.actor.sent
    try #require(sent.count == 3, "open-app; the text and Return again; done")
    #expect(sent[1].receipts.map(\.modelText) == [
        "#1 ok",
        "#2 not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies.",
        "#3 not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies.",
    ])
    #expect(notes(sent[1]) == ["Opened Calculator.", "#1 ran; #2 and #3 were not run because open-app ended this turn. Send them again if they still apply."])
    #expect(sent[2].receipts.map(\.modelText) == ["#1 ok", "#2 ok"], "re-sent, and both ran")
    print("[held back] open-app, then the text, then Return, re-sent as told: \(sent.count) actor turns (the last only says done)")
}

@Test(.timeLimit(.minutes(1)))
func openAppBringsARunningAppToTheFront() async throws {
    var running = calculatorApp
    running.isRunning = true
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [running], front: "com.apple.finder")
    let rig = WindowRig(turns: [VM.turn(["open-app \"calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened == ["com.apple.calculator"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts == sent[1].receipts.filter { $0.outcome == .ok })
    #expect(notes(sent[1]).contains("Opened Calculator."))
}

/// L1: a running app behind another one, and the workspace does not bring it forward (seen
/// live): after `openAppActivateMs` the Accessibility fallback does, once.
@Test(.timeLimit(.minutes(1)))
func openAppFallsBackToAccessibilityWhenTheWorkspaceDoesNotActivate() async throws {
    var running = calculatorApp
    running.isRunning = true
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [running], front: "com.apple.TextEdit")
    workspace.comesToFront("com.apple.calculator", afterMs: nil)
    workspace.comesToFrontOnActivate("com.apple.calculator", afterMs: 30)
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened == ["com.apple.calculator"], "the workspace is asked first")
    #expect(workspace.activated == ["com.apple.calculator"], "then Accessibility, once")
    let r = try #require(await rig.actor.sent[1].receipts.first)
    let waited = r.finishedAt.seconds(since: r.startedAt) * 1000
    #expect(r.outcome == .ok && waited >= 500 && waited < 700, "ok soon after the fallback, waited \(waited) ms")
    #expect(notes(await rig.actor.sent[1]).contains("Opened Calculator."))
}

/// L1: the session's observing launcher passes the Accessibility fallback on (it is not the
/// protocol's default, which does nothing).
@Test func theObservingLauncherPassesActivateOn() async {
    var running = calculatorApp
    running.isRunning = true
    let workspace = FakeWorkspace(clock: VirtualClock(), installed: [running])
    let observed = ObservingLauncher(inner: workspace, emit: { _ in })
    #expect(await observed.activate(running))
    #expect(workspace.activated == ["com.apple.calculator"])
}

/// A quick request's `open-app` takes the apps its check found (`AppLauncher.reuse`): the
/// session's launcher reports it as the step it reports for a lookup, and the check itself as
/// none.
@Test func theObservingLauncherReportsAReusedLookupAsTheStep() async {
    var running = calculatorApp
    running.isRunning = true
    let workspace = FakeWorkspace(clock: VirtualClock(), installed: [running])
    let steps = StepLines()
    let observed = ObservingLauncher(inner: workspace, emit: { e in if case .command(let c) = e { steps.add(c.sourceLine) } })
    let checked = await observed.candidates(named: "calculator")
    #expect(checked == [running])
    #expect(steps.all.isEmpty, "the check runs nothing: no step line")
    let reused = await observed.reuse(checked, named: "Calculator")
    #expect(reused == [running])
    #expect(steps.all == ["open-app \"Calculator\""], "the same line a lookup gives")
}

/// The step lines a launcher reported.
private final class StepLines: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ s: String) { items.withLock { $0.append(s) } }
    var all: [String] { items.withLock { $0 } }
}

/// L1: neither the workspace nor Accessibility brings it forward: one fallback, then the limit.
@Test(.timeLimit(.minutes(1)))
func openAppThatNeverComesForwardFailsAtTheLimit() async throws {
    var running = calculatorApp
    running.isRunning = true
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [running], front: "com.apple.TextEdit")
    workspace.comesToFront("com.apple.calculator", afterMs: nil)
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.activated == ["com.apple.calculator"], "asked once, not every poll")
    let r = try #require(await rig.actor.sent[1].receipts.first)
    #expect(r.outcome == .failed(reason: "Calculator did not come to the front."))
    #expect(r.finishedAt.seconds(since: r.startedAt) * 1000 >= 5000)
}

/// L1: not running, and slow to start: the fallback waits until it runs (it reports false
/// until then), and the workspace's own activation still wins.
@Test(.timeLimit(.minutes(1)))
func openAppOnAnAppThatDoesNotRunUsesTheWorkspace() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp], front: "com.apple.TextEdit")
    workspace.comesToFront("com.apple.calculator", afterMs: 300)
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.activated.isEmpty, "in front before the fallback was due")
    #expect(await rig.actor.sent[1].receipts.first?.outcome == .ok)
}

/// Already in front: nothing to open or wait for. Its focus is not seen (rule 3): the display
/// takes no typing, so the `type` waits for the next frame.
@Test(.timeLimit(.minutes(1)))
func openAppOnTheAppInFrontDoesNotWait() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp], front: "com.apple.calculator")
    let desktop = Desktop(clock: clock, focus: calculator)
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\"", "type \"1+1\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened.isEmpty && workspace.activated.isEmpty, "nothing to open or activate")
    #expect(desktop.typed.isEmpty, "success or not, typing waits for the next frame")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    let r = try #require(sent[1].receipts.first)
    #expect(r.outcome == .ok && r.finishedAt.seconds(since: r.startedAt) < 0.05)
    #expect(notes(sent[1]).contains("Calculator was already in front."))
}

@Test(.timeLimit(.minutes(1)))
func openAppWithAnUnknownNameDoesNotRun() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calcuator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened.isEmpty)
    #expect(await rig.actor.sent[1].receipts == [Receipt(seq: 1, outcome: .failed(reason: "No app named Calcuator is installed."),
                                                        startedAt: rig.actor.sent[1].receipts[0].startedAt, finishedAt: rig.actor.sent[1].receipts[0].finishedAt,
                                                        frameAfter: rig.actor.sent[1].receipts[0].frameAfter)])
}

@Test(.timeLimit(.minutes(1)))
func openAppRefusesABlockedApp() async throws {
    let terminal = LaunchableApp(name: "Terminal", bundleID: "com.apple.Terminal", path: "/System/Applications/Utilities/Terminal.app")
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [terminal])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Terminal\""]), VM.turn(["done \"ok\""])], clock: clock, policy: DefaultSafetyPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened.isEmpty)
    #expect(await rig.actor.sent[1].receipts.first?.outcome == .blocked(reason: "com.apple.Terminal is protected; Second Hand does not operate it"))
}

@Test(.timeLimit(.minutes(1)))
func openAppRefusesSecondHandItself() async throws {
    let own = LaunchableApp(name: "Second Hand", bundleID: "org.example.secondhand", path: "/Applications/Second Hand.app", isRunning: true, isOwn: true)
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [own])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Second Hand\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened.isEmpty)
    #expect(await rig.actor.sent[1].receipts.first?.outcome == .blocked(reason: "org.example.secondhand is protected; Second Hand does not operate it"))
}

@Test(.timeLimit(.minutes(1)), arguments: [(4000, true), (6000, false)])
func openAppWaitsForTheAppUpToTheLimit(launchMs: Int, inTime: Bool) async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp])
    workspace.comesToFront("com.apple.calculator", afterMs: launchMs)
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    let r = try #require(sent[1].receipts.first)
    let waited = r.finishedAt.seconds(since: r.startedAt) * 1000
    if inTime {
        #expect(r.outcome == .ok && waited >= Double(launchMs) && waited < Double(launchMs) + 100, "waited \(waited) ms")
        #expect(notes(sent[1]).contains("Opened Calculator."))
    } else {
        #expect(r.outcome == .failed(reason: "Calculator did not come to the front."))
        #expect(waited >= 5000 && waited < 5100, "the limit (openAppWaitMs), waited \(waited) ms")
    }
}

/// User input wins: the person's input during the wait ends it, and the run pauses.
@Test(.timeLimit(.minutes(1)))
func thePersonsInputDuringTheOpenAppWaitEndsIt() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp])
    workspace.comesToFront("com.apple.calculator", afterMs: 3000)
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\"", "done \"opened\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    async let outcome = rig.loop.run(task: "x")
    #expect(await eventually { workspace.opened.count == 1 })
    let movedAt = rig.clock.now()
    rig.user(.mouseMoved, at: CGPoint(x: 500, y: 500))
    #expect(await outcome == .paused(.userInterrupt(.mouse)))
    #expect(ms(movedAt, rig.clock.now().nanoseconds) < 1000, "the wait ended at once")
}

/// In the window after an answer, open-app is the next command: the person's click re-plans it.
@Test(.timeLimit(.minutes(1)))
func openAppAfterAnAnswerIsHeldToThePersonsInput() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp])
    let rig = WindowRig(turns: [VM.turn(["confirm \"Open Calculator?\"", "open-app \"Calculator\""]), replanned], clock: clock,
                        policy: AllowAllPolicy(), launcher: workspace)
    async let outcome = rig.loop.run(task: "x")
    #expect(await rig.waitFor(isConfirmation))
    #expect(workspace.opened.isEmpty, "nothing runs while the prompt is open")
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    await rig.sleep(100)
    rig.clickElsewhere() // after the answer, before it began
    #expect(await outcome == .done(summary: "replanned", verified: nil))
    #expect(workspace.opened.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func openAppRunsInClassicMode() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace) {
        $0.mode = .classic
    }
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened == ["com.apple.calculator"])
    let finished = try #require(await rig.actor.finishedAt.first)
    let r = try #require(await rig.actor.sent[1].receipts.first)
    #expect(r.startedAt >= finished, "classic runs it after the whole reply")
}


/// L2 and the app: every keyboard command the focus rules hold back still reads "Focus moved,
/// so I looked again." for the person; an unseen frame or a stale drop does not.
@Test func thePersonStillSeesFocusMovedForHeldBackKeys() {
    let t = MonotonicInstant(nanoseconds: 1)
    let focusReasons = [
        "not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies.",
        "not run: key escape ended this turn; you now see the screen after it. Send this again if it still applies.",
        "not run in full: the Return in your text ended this turn; you now see the screen after it. Send the rest again if it still applies.",
        "not run: the keyboard focus moved; you now see where it is. Send this again if it still applies.",
        "not run: the keyboard focus did not go where you clicked; you now see the screen after the click. Send this again if it still applies.",
        "not run: nothing that takes typing had keyboard focus; click the field first, then type, in the same turn.",
        "not run in full: the keyboard focus moved while typing; you now see where it is. Check what was typed, then send the rest again if it still applies.",
    ]
    for reason in focusReasons {
        #expect(LookAgainReason(Receipt(seq: 1, outcome: .failed(reason: reason), startedAt: t, finishedAt: t)) == .focusMoved, "\(reason)")
    }
    for reason in ["not run: frame 2 was never sent to you; frames come only with a new turn, and you now see the newest one. Send this again if it still applies.",
                   "not run: #3 was stale, so the rest of the turn did not run; you now see the newest screen. Send this again if it still applies.",
                   "Calculator did not come to the front."] {
        #expect(LookAgainReason(Receipt(seq: 1, outcome: .failed(reason: reason), startedAt: t, finishedAt: t)) == nil, "\(reason)")
    }
    #expect(LookAgainReason.focusMoved.line == AgentLoop.focusMoved)
}

// MARK: - L3: a target whose pixels keep changing

/// A spinner (or a blinking caret) right next to the target keeps the pixels near it changing:
/// the first click is stale. The model looks again and sends the same click; the element under
/// it is still the same one, so the second time it runs: no third round.
@Test(.timeLimit(.minutes(1)))
func aClickNextToAnAnimationRunsTheSecondTimeOnTheSameElement() async throws {
    let targets = FakeTargets { p in p == nil ? element("doc") : element("button") }
    let rig = WindowRig(turns: [VM.turn(["click 100,100", "type \"x\""]), VM.turn(["click 100,100"]), VM.turn(["done \"ok\""])], clock: VirtualClock(),
                        policy: AllowAllPolicy(), targets: targets)
    rig.frames.setChangeRule { _, near, _, _ in near != nil } // always changing near any point
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(rig.agentClicks.count == 1, "the second click ran")
    let sent = await rig.actor.sent
    try #require(sent.count == 3)
    #expect(sent[1].receipts.map(\.modelText) == ["#1 stale"], "the model was stopped there")
    #expect(sent[2].receipts.map(\.outcome) == [.ok])
}

/// The same, but the element under the point is another one the second time: asking the model
/// a third time would not help, so the run pauses with words for the person.
@Test(.timeLimit(.minutes(1)))
func aClickWhoseTargetKeepsChangingPausesTheSecondTime() async throws {
    let lookups = Mutex(0)
    let targets = FakeTargets { p in
        guard p != nil else { return element("doc") }
        return element(lookups.withLock { $0 += 1; return $0 } == 1 ? "button" : "banner")
    }
    let rig = WindowRig(turns: [VM.turn(["click 100,100"]), VM.turn(["click 100,100"]), VM.turn(["done \"ok\""])], clock: VirtualClock(),
                        policy: AllowAllPolicy(), targets: targets)
    rig.frames.setChangeRule { _, near, _, _ in near != nil }
    #expect(await rig.loop.run(task: "x") == .paused(.targetChanged("What the agent was about to act on has changed. Check the screen, then Resume.")))
    #expect(rig.agentClicks.isEmpty)
}

/// Stale on two different targets in a row is not a repeat: each re-plans as before.
@Test(.timeLimit(.minutes(1)))
func twoStaleClicksOnDifferentTargetsEachReplan() async throws {
    let targets = FakeTargets { p in p == nil ? element("doc") : element("button") }
    let rig = WindowRig(turns: [VM.turn(["click 100,100"]), VM.turn(["click 400,400"]), VM.turn(["done \"ok\""])], clock: VirtualClock(),
                        policy: AllowAllPolicy(), targets: targets)
    rig.frames.setChangeRule { _, near, _, _ in near != nil }
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(rig.agentClicks.isEmpty, "both stale")
    #expect(await rig.actor.sent[2].receipts.map(\.outcome) == [.skippedStale])
}

// MARK: - Review 5: the Return exception, element equality, keys outside text, prompt timing, the read-to-post gap

private let chromeBox = focus("Chrome", pid: 80, bundle: "com.google.Chrome", element: "box", role: "AXTextArea", says: "text area")
private let unlistedChat = focus("Chirp", pid: 81, bundle: "com.example.chirp", element: "composer", role: "AXTextArea", says: "text area")

/// Item 1, now rule 1: typing goes on after a Return in any app while the focus stays in the
/// same window (it was only in a known document editor).
@Test(.timeLimit(.minutes(1)), arguments: ["Chrome", "Chirp"])
func typingGoesOnAfterReturnInTheSameWindow(app: String) async throws {
    let box = app == "Chrome" ? chromeBox : unlistedChat
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: box)
    let rig = WindowRig(turns: [VM.turn(["type \"hello\\nmore\"", "type \"x\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: app) == "hellomorex")
    #expect(desktop.returns == [app])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok"])
}

/// Item 2: a rebuilt element passes only with the same parent and window title.
@Test(.timeLimit(.minutes(1)), arguments: ["new page", "other tab"])
func aLookalikeElementIsNotTheSeenOne(change: String) async throws {
    let frame = CGRect(x: 100, y: 300, width: 600, height: 40)
    let seen = TargetIdentity(pid: 82, frontmostPID: 82, element: TargetToken("field-1"), window: TargetToken("82-w"), appName: "Safari",
                              roleDescription: "text field", bundleID: "com.apple.Safari", role: "AXTextField", frame: frame,
                              windowTitle: "Search - Page 1", parent: TargetToken("web-area-1"), takesText: true)
    var lookalike = seen
    lookalike.element = TargetToken("field-2")
    if change == "new page" { lookalike.parent = TargetToken("web-area-2") } else { lookalike.windowTitle = "Other tab" }
    let moved = lookalike
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: seen)
    let once = Mutex(false)
    desktop.react = { d, _, _ in if once.withLock({ let o = $0; $0 = true; return !o }) { d.later(50) { $0.setFocus(moved) } } }
    let rig = WindowRig(turns: [VM.turn(["type \"a\"", "wait 200", "type \"e\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Safari") == "a", "e did not go into the \(change)")
}

/// Item 3: keys that act outside text end the keyboard part there: Delete as before, and a
/// shortcut with Command (rule 2) lets no `type` into an element that does not take typing.
@Test(.timeLimit(.minutes(1)), arguments: ["key cmd+left", "key delete"])
func keysOutsideTextEndTheKeyboardPart(key: String) async throws {
    let button = focus("Settings", pid: 83, bundle: "com.example.settings", element: "ok", role: "AXButton", says: "button", title: "OK")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: button)
    let rig = WindowRig(turns: [VM.turn([key, "type \"x\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty, "after \(key) on a button the typing waits for a new frame")
    #expect(await rig.actor.sent.count == 2)
}

/// Rule 1: Space presses the button, and the focus stays in the window: the turn goes on.
@Test(.timeLimit(.minutes(1)))
func aSpaceOnAButtonGoesOnWhileTheFocusStays() async throws {
    let button = focus("Settings", pid: 83, bundle: "com.example.settings", element: "ok", role: "AXButton", says: "button", title: "OK")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: button)
    let rig = WindowRig(turns: [VM.turn(["key space", "key tab", "done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(rig.agentKeyDowns == [49, 48], "Space, then Tab, in one turn")
    #expect(await rig.actor.sent.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func keysInTextStayInPlace() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let rig = WindowRig(turns: [VM.turn(["key cmd+left", "key opt+right", "key delete", "key space", "key cmd+a", "type \"x\"", "done \"ok\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "TextEdit").hasSuffix("x"))
    #expect(await rig.actor.sent.count == 1, "one turn")
}

/// Item 4: an answer by pointer, keyboard or terminal sooner than `promptMinVisibleMs` after the
/// prompt appeared is refused; the press is excused, so a deliberate answer later is clean.
@Test(.timeLimit(.minutes(1)))
func aClickRightAfterThePromptAppearsIsRefused() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn]) { $0.promptMinVisibleMs = 500 }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    await rig.sleep(150)
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .tooSoon)
    #expect(await rig.loop.pendingPromptID != nil, "the prompt stays up")
    await rig.sleep(1500)
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "sent", verified: nil), "the early press does not count against the deliberate one")
    #expect(rig.agentClicks.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func anAnswerTypedAheadAtATerminalIsRefused() async throws {
    let rig = WindowRig(turns: [approveTurn, sentTurn]) { $0.promptMinVisibleMs = 500 }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.type(16)
    #expect(await rig.loop.confirmPending(true, source: .terminal) == .tooSoon, "typed ahead at the terminal")
    await rig.sleep(600)
    rig.type(16)
    #expect(await rig.loop.confirmPending(true, source: .terminal) == .accepted)
    #expect(await outcome == .done(summary: "sent", verified: nil))
}

@Test(.timeLimit(.minutes(1)), arguments: [AnswerSource.programmatic, .voice])
func spokenAndProgrammaticAnswersMayComeAtOnce(source: AnswerSource) async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "ask \"Which file?\""]), VM.turn(["done \"ok\""])], policy: AllowAllPolicy()) {
        $0.promptMinVisibleMs = 500
    }
    async let outcome = rig.loop.run(task: "x")
    #expect(await rig.waitFor(isQuestion))
    #expect(await rig.loop.answerPending("notes", source: source) == .accepted)
    #expect(await outcome == .done(summary: "ok", verified: nil))
}

/// Item 5: a 1,000-character run with a 250 ms lookup in Hands. The focus moves while the text
/// goes out, or during Hands' lookup: at most the key in flight lands in the new place, and none
/// after a move during the lookup.
///
/// Deterministic on the virtual clock. With the fixed US layout Hands types these letters as
/// keys, one every 20 ms (12 ms down, 8 ms between), and compares the focus right before each
/// key and right after its lookup. The test used to move the focus 200 ms after the first key:
/// that is key 10's check, at the same virtual instant, so which of the two ran first was up to
/// thread scheduling (0 or 1 key in the new place; the 200 ms move never reached the second
/// piece's lookup either). Each case now moves at a moment that does not coincide with a check.
enum FocusMoveMoment: String, CaseIterable, Sendable {
    /// Between two keys (10 ms into the fourth key): caught at the next check.
    case betweenKeys
    /// Right after a check (before the fifth key): that key goes out, then the next check stops it.
    case rightAfterACheck
    /// During Hands' 250 ms lookup for the second `type`: caught after the lookup, before any post.
    case duringTheLookup
}

@Test(.timeLimit(.minutes(1)), arguments: FocusMoveMoment.allCases)
func aLongRunStopsWithinAChunkWhenTheFocusMoves(_ moment: FocusMoveMoment) async throws {
    let other = focus("Chirp", pid: 84, bundle: "com.example.chirp", element: "composer", role: "AXTextArea", says: "text area")
    let text = String(repeating: "abcdefghij", count: 100)
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let downs = Mutex<[UInt64]>([])
    desktop.react = { d, _, _ in
        let n = downs.withLock { $0.append(clock.now().nanoseconds); return $0.count }
        switch moment {
        case .betweenKeys:
            // Key 4 is down 60 ms after key 1; its check came before it, the next at 80 ms.
            if n == 4 { d.at(MonotonicInstant(nanoseconds: clock.now().nanoseconds + 10_000_000)) { $0.setFocus(other) } }
        case .rightAfterACheck:
            if n == 4 { d.moveAfterNextRead(to: other) }
        case .duringTheLookup:
            // "ab" is out at 20 ms; the second `type`'s lookup in Hands runs from about 32 to 282 ms.
            if n == 1 { d.at(MonotonicInstant(nanoseconds: clock.now().nanoseconds + 150_000_000)) { $0.setFocus(other) } }
        }
    }
    let lines = moment == .duringTheLookup ? ["type \"ab\"", "type \"\(text)\""] : ["type \"\(text)\""]
    // Whole `type` lines (no streamed pieces), so each `type` is one command with one lookup.
    let rig = WindowRig(turns: [VM.turn(msPerLine: 0, lines), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop, handsLookupMs: 250) { $0.instantTyping = false }
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    let times = downs.withLock { $0 }
    try #require(times.count >= 2)
    #expect(times[1] - times[0] == 20_000_000, "a key every 20 ms, as the moments above assume")
    switch moment {
    case .betweenKeys:
        #expect(desktop.typed(in: "Chirp").isEmpty, "caught at the next check")
        #expect(desktop.typed(in: "TextEdit") == "abcd")
    case .rightAfterACheck:
        #expect(desktop.typed(in: "Chirp") == "e", "at most the key in flight lands in the new place")
        #expect(desktop.typed(in: "TextEdit") == "abcd")
    case .duringTheLookup:
        #expect(desktop.typed(in: "Chirp").isEmpty, "a move during Hands' lookup is caught after it, before any post")
        #expect(desktop.typed(in: "TextEdit") == "ab")
    }
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    // Hands' own check stopped it ("while typing"), not the loop's check before the command.
    #expect(sent[1].receipts.last?.outcome
        == .failed(reason: "not run in full: the keyboard focus moved while typing; you now see where it is. Check what was typed, then send the rest again if it still applies."),
        "\(sent[1].receipts.map(\.modelText))")
}

/// The cost in a browser: three lines take one turn now (rule 1), while the focus stays in the
/// text area after each Return.
@Test(.timeLimit(.minutes(1)))
func threeLinesInABrowserTakeOneTurn() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chromeBox)
    let rig = WindowRig(turns: [VM.turn(["type \"one\\ntwo\\nthree\"", "done \"written\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "write three lines") == .done(summary: "written", verified: nil))
    #expect(desktop.typed(in: "Chrome") == "onetwothree")
    #expect(desktop.returns == ["Chrome", "Chrome"])
    #expect(await rig.actor.sent.count == 1)
}


// MARK: - Review 6

@Test(.timeLimit(.minutes(1)))
func openAppSaysWhenOnlyRefusedCopiesMatch() async throws {
    let downloaded = LaunchableApp(name: "Tool", bundleID: "com.example.tool", path: "/Users/person/Downloads/Tool.app", refusal: .notInApplicationsFolder)
    let quarantined = LaunchableApp(name: "Fresh", bundleID: "com.example.fresh", path: "/Applications/Fresh.app", refusal: .quarantined)
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [downloaded, quarantined])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Tool\""]), VM.turn(["open-app \"Fresh\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 3)
    #expect(sent[1].receipts.first?.outcome == .failed(reason: "Tool is not in an Applications folder, so it was not opened."))
    #expect(sent[2].receipts.first?.outcome == .failed(reason: "Fresh was downloaded and has not been opened by the person yet, so it was not opened."))
}

@Test(.timeLimit(.minutes(1)))
func ofTwoCopiesOpenAppStartsTheAllowedOne() async throws {
    let downloaded = LaunchableApp(name: "Tool", bundleID: "com.example.tool", path: "/Users/person/Downloads/Tool.app", refusal: .notInApplicationsFolder)
    let installed = LaunchableApp(name: "Tool", bundleID: "com.example.tool", path: "/Applications/Tool.app")
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [downloaded, installed])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Tool\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.openedPaths == ["/Applications/Tool.app"])
}

/// A helper inside a protected app's bundle is protected too.
@Test(.timeLimit(.minutes(1)))
func openAppRefusesAHelperOfAProtectedApp() async throws {
    let helper = LaunchableApp(name: "Vault Helper", bundleID: "com.example.vault-helper",
                               path: "/Applications/1Password.app/Contents/Library/LoginItems/Vault Helper.app",
                               enclosingBundleIDs: ["com.1password.1password"])
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [helper])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Vault Helper\""]), VM.turn(["done \"ok\""])], clock: clock,
                        policy: DefaultSafetyPolicy(), launcher: workspace)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(workspace.opened.isEmpty)
    #expect(await rig.actor.sent[1].receipts.first?.outcome == .blocked(reason: "com.1password.1password is protected; Second Hand does not operate it"))
}

/// Item 3: the prompt rules together, with the minimum visible time at its real 500 ms: an
/// answer too soon after the prompt appeared, an answer bound to its prompt's id, the 400 ms
/// hold, and the double-click whose second click re-plans.
@Test(.timeLimit(.minutes(1)))
func thePromptRulesTogetherAtTheirRealTimes() async throws {
    let rig = WindowRig(turns: [VM.turn(["confirm \"Send to Pat?\"", "confirm \"Also delete the draft folder?\"", "key b"]),
                                VM.turn(["confirm \"Also delete the draft folder?\"", "key b", "done \"ok\""])],
                        policy: AllowAllPolicy()) { $0.promptMinVisibleMs = 500 }
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    let first = try #require(await rig.loop.pendingPromptID)
    await rig.sleep(150)
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .tooSoon, "150 ms after the prompt appeared")
    await rig.sleep(650)
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted, "the early press does not count")
    let answeredAt = rig.clock.now()
    await rig.sleep(150)
    rig.clickAllow() // the second click of a double-click, in the first answer's window
    #expect(await rig.waitFor(isConfirmation), "the re-planned turn asks again")
    #expect(await rig.loop.confirm(id: first, approved: true, source: .userInterface) == .notPending, "an answer is bound to its prompt")
    let shownAt = rig.clock.now()
    #expect(ms(answeredAt, shownAt.nanoseconds) >= 400, "the hold before a new prompt")
    await rig.sleep(100)
    rig.clickAllow()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .tooSoon, "the new prompt appeared 100 ms ago")
    await rig.sleep(700)
    rig.clickAllow()
    let approvedAt = rig.clock.now()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "ok", verified: nil))
    #expect(rig.agentKeyDowns == [11], "key b ran once, in the new turn")
    let b = try #require(rig.sink.events.first { $0.type == .keyDown && $0.isTagged })
    #expect(ms(approvedAt, b.time) >= 400, "the hold after the answer")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("The user clicked, typed or scrolled after answering") })
}

// MARK: - Keep the turn going (rules 1 to 4): the sequences that run in one turn

private let safariApp = LaunchableApp(name: "Safari", bundleID: "com.apple.Safari", path: "/Applications/Safari.app")
private let safariPage = focus("Safari", pid: 90, bundle: "com.apple.Safari", element: "web", role: "AXWebArea", says: "HTML content")
private let safariAddress = focus("Safari", pid: 90, bundle: "com.apple.Safari", element: "address", title: "Address and search")

/// Rule 3, then rule 2: open-app, a shortcut, the address and Return, in one turn.
@Test(.timeLimit(.minutes(1)))
func openSafariAndGoToAnAddressInOneTurn() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let workspace = FakeWorkspace(clock: clock, installed: [safariApp], front: "com.anthropic.claudefordesktop")
    workspace.cameToFront = { _ in desktop.setFocus(safariPage) }
    desktop.react = { d, code, flags in
        if code == 37, flags.contains(.maskCommand) { d.later(40) { $0.setFocus(safariAddress) } } // cmd+l
        if code == 36, d.focused == safariAddress { d.later(80) { $0.setFocus(safariPage) } } // the page loads
    }
    let rig = WindowRig(turns: [VM.turn(["open-app \"Safari\"", "key cmd+l", "type \"example.com\"", "key return"]), VM.turn(["done \"opened\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "Open example.com in Safari.") == .done(summary: "opened", verified: nil))
    #expect(desktop.typed == [.init(app: "Safari", text: "example.com")], "into the address bar, never into the chat app")
    #expect(desktop.returns == ["Safari"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok", "#3 ok", "#4 ok"], "all four in the first turn")
}

/// Rule 3 lets a `type` into an element that takes typing; Return is held back while nobody
/// has seen the focus.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func afterOpenAppReturnIsHeldBack(typeFirst: Bool) async throws {
    let notesApp = LaunchableApp(name: "Notes", bundleID: "com.apple.Notes", path: "/System/Applications/Notes.app")
    let body = focus("Notes", pid: 95, bundle: "com.apple.Notes", element: "body", role: "AXTextArea", says: "text area")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let workspace = FakeWorkspace(clock: clock, installed: [notesApp], front: "com.anthropic.claudefordesktop")
    workspace.cameToFront = { _ in desktop.setFocus(body) }
    let lines = ["open-app \"Notes\""] + (typeFirst ? ["type \"milk\""] : []) + ["key return"]
    let rig = WindowRig(turns: [VM.turn(lines), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed == (typeFirst ? [.init(app: "Notes", text: "milk")] : []))
    #expect(desktop.returns.isEmpty, "no Return into a focus nobody has seen")
    let sent = await rig.actor.sent
    try #require(sent.count == 2, "a fresh frame follows")
    #expect(sent[1].receipts.last?.outcome == heldBack(after: "open-app"))
    #expect(sent[1].focus == "Notes, text area")
}

/// Click a field, type, Return and a wait, in one turn.
@Test(.timeLimit(.minutes(1)))
func clickTypeReturnAndAWaitRunInOneTurn() async throws {
    let field = focus("Notes", pid: 40, bundle: "com.apple.Notes", element: "title")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt) { _ in field }
    desktop.clicked = { d, _ in d.later(60) { $0.setFocus(field) } }
    let rig = WindowRig(turns: [VM.turn(["click 300,300", "type \"hello\"", "key return", "wait-change 3000"]), VM.turn(["done \"typed\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "type hello") == .done(summary: "typed", verified: nil))
    #expect(desktop.typed == [.init(app: "Notes", text: "hello")])
    #expect(desktop.returns == ["Notes"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.count == 4 && !sent[1].receipts.contains(where: \.isHeldBack), "all four ran in the first turn")
}

/// Rule 1 on web content with no text field (a word game): the focus does not move, so the
/// next guess follows in the same turn.
@Test(.timeLimit(.minutes(1)))
func typeReturnAndWaitOnWebContentRunInOneTurn() async throws {
    let game = focus("Safari", pid: 91, bundle: "com.apple.Safari", element: "game", role: "AXWebArea", says: "HTML content")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: game)
    let rig = WindowRig(turns: [VM.turn(["type \"crane\"", "key return", "wait-change 3000", "type \"slate\"", "key return"]), VM.turn(["done \"guessed\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "guess") == .done(summary: "guessed", verified: nil))
    #expect(desktop.typed == [.init(app: "Safari", text: "craneslate")])
    #expect(desktop.returns == ["Safari", "Safari"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.count == 5 && !sent[1].receipts.contains(where: \.isHeldBack))
}

/// Select all, copy, a new tab, paste and Return: the paste put text in, so Return runs.
@Test(.timeLimit(.minutes(1)))
func copyIntoANewTabAndGoRunsInOneTurn() async throws {
    let first = focus("Safari", pid: 92, bundle: "com.apple.Safari", element: "address-1", title: "Address and search")
    let second = focus("Safari", pid: 92, bundle: "com.apple.Safari", element: "address-2", title: "Address and search")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: first)
    desktop.react = { d, code, flags in if code == 17, flags.contains(.maskCommand) { d.later(80) { $0.setFocus(second) } } } // cmd+t
    let rig = WindowRig(turns: [VM.turn(["key cmd+a", "key cmd+c", "key cmd+t", "key cmd+v", "key return"]), VM.turn(["done \"ok\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(rig.agentKeyDowns == [0, 8, 17, 9, 36], "a, c, t, v and Return")
    #expect(desktop.returns == ["Safari"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == Array(repeating: .ok, count: 5))
}

/// Tab between fields with typing between, in one turn.
@Test(.timeLimit(.minutes(1)))
func tabTypeTabTypeRunsInOneTurn() async throws {
    let fields = ["first", "last", "year"].map { focus("Contacts", pid: 42, bundle: "com.apple.AddressBook", element: $0) }
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: fields[0])
    desktop.react = { d, code, _ in
        guard code == 48, let i = fields.firstIndex(where: { $0 == d.focused }) else { return }
        d.later(40) { $0.setFocus(fields[min(i + 1, 2)]) }
    }
    let rig = WindowRig(turns: [VM.turn(["key tab", "type \"x\"", "key tab", "type \"y\"", "done \"filled\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "fill it") == .done(summary: "filled", verified: nil))
    #expect(desktop.typed(in: "Contacts") == "xy")
    #expect(await rig.actor.sent.count == 1)
}

// MARK: - ... and the ones held back, with a receipt and a fresh frame

/// Rule 1: a sheet appeared after the first Return (another window): what follows waits.
@Test(.timeLimit(.minutes(1)), arguments: ["type \"report\"", "key return"])
func afterReturnASheetHoldsTheRestBack(next: String) async throws {
    let doc = focus("TextEdit", pid: 44, bundle: "com.apple.TextEdit", element: "doc", role: "AXTextArea", says: "text area")
    let sheet = focus("TextEdit", pid: 44, bundle: "com.apple.TextEdit", window: "save-sheet", element: "name", title: "Save As")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: doc)
    desktop.react = { d, code, _ in if code == 36, d.focused == doc { d.later(40) { $0.setFocus(sheet) } } }
    let rig = WindowRig(turns: [VM.turn(["key return", next]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty && desktop.returns == ["TextEdit"], "only the first Return")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == [.ok, heldBack(after: "key return")])
    #expect(sent[1].focus == "TextEdit, text field \"Save As\"", "the fresh frame shows the sheet")
}

/// cmd+space: another process takes the focus, soon or late. The shortcut always ends the
/// keyboard part, so nothing is typed into the app that had it.
@Test(.timeLimit(.minutes(1)), arguments: [100, 1500])
func afterCmdSpaceTypingWaits(panelMs: Int) async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    desktop.react = { d, code, flags in if code == 49, flags.contains(.maskCommand) { d.later(panelMs) { $0.setFocus(spotlightField) } } }
    let rig = WindowRig(turns: [VM.turn(["key cmd+space", "type \"Calculator\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == [.ok, heldBack(after: "key cmd+space")])
}

/// Rule 4: another app came to the front after a Return or a shortcut: what follows waits.
@Test(.timeLimit(.minutes(1)), arguments: ["key return", "key cmd+t"])
func anotherAppInFrontHoldsTheRestBack(key: String) async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: safariAddress)
    desktop.react = { d, code, _ in if code == 36 || code == 17 { d.later(40) { $0.setFocus(calculator) } } }
    let rig = WindowRig(turns: [VM.turn([key, "type \"x\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == [.ok, heldBack(after: key)])
}

/// Rule 4: the focus reads the same, but another app is in front (the one keys go to).
@Test(.timeLimit(.minutes(1)))
func aKeyWithAnotherAppInFrontIsHeldBack() async throws {
    var behind = document
    behind.frontmostPID = 30
    let elsewhere = behind
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: document)
    let once = Mutex(false)
    desktop.react = { d, _, _ in if once.withLock({ let o = $0; $0 = true; return !o }) { d.later(40) { $0.setFocus(elsewhere) } } }
    let rig = WindowRig(turns: [VM.turn(["type \"a\"", "wait 200", "type \"b\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(),
                        targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "TextEdit") == "a")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.last?.outcome == .failed(reason: "not run: the keyboard focus moved; you now see where it is. Send this again if it still applies."))
}

/// Rule 2: after a shortcut, a `type` needs an element that takes typing.
@Test(.timeLimit(.minutes(1)))
func afterAShortcutTypingNeedsAnElementThatTakesIt() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: safariAddress)
    desktop.react = { d, code, flags in if code == 37, flags.contains(.maskCommand) { d.later(40) { $0.setFocus(safariPage) } } }
    let rig = WindowRig(turns: [VM.turn(["key cmd+l", "type \"x\""]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed.isEmpty)
    #expect(await rig.actor.sent[1].receipts.map(\.outcome) == [.ok, heldBack(after: "key cmd+l")])
}

/// Rule 2: Return after a shortcut needs text put in since, or a text field or text area.
@Test(.timeLimit(.minutes(1)))
func afterAShortcutReturnOnAButtonIsHeldBack() async throws {
    let main = focus("Mail", pid: 96, bundle: "com.example.mailer", element: "list", role: "AXTable", says: "table")
    let send = focus("Mail", pid: 96, bundle: "com.example.mailer", element: "send", role: "AXButton", says: "button", title: "Send")
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: main)
    desktop.react = { d, code, flags in if code == 40, flags.contains(.maskCommand) { d.later(40) { $0.setFocus(send) } } } // cmd+k
    let rig = WindowRig(turns: [VM.turn(["key cmd+k", "key return"]), VM.turn(["done \"ok\""])], clock: clock, policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.returns.isEmpty, "Return would press a button nobody has seen")
    #expect(await rig.actor.sent[1].receipts.map(\.outcome) == [.ok, heldBack(after: "key cmd+k")])
}

// MARK: - Speed B, change 2: a `type` after a shortcut waits for a field that takes it

private let textEditApp = LaunchableApp(name: "TextEdit", bundleID: "com.apple.TextEdit", path: "/System/Applications/TextEdit.app")
/// TextEdit just opened: its open panel has the focus, on a file list that takes no typing.
private let openPanelFiles = focus("TextEdit", pid: 41, bundle: "com.apple.TextEdit", window: "open-panel", element: "files", role: "AXOutline",
                                   says: "outline")
/// The window cmd+n opens: first the window itself has the focus, later its text area.
private let untitledWindow = focus("TextEdit", pid: 41, bundle: "com.apple.TextEdit", window: "untitled", element: "window", role: "AXWindow",
                                   says: "standard window")
private let untitledText = focus("TextEdit, Untitled", pid: 41, bundle: "com.apple.TextEdit", window: "untitled", element: "text", role: "AXTextArea",
                                 says: "text area")

/// Live (22 Dec): Calculator in front; `open-app "TextEdit"`, `key cmd+n`, `type` in one turn.
/// TextEdit's focus was there at once, but the front-app reading still named Calculator for a
/// moment, so Calculator became the working app and the `type` was held back after cmd+n. The
/// loop now waits (inside open-app's focus wait) for the reading to agree, and TextEdit is the
/// working app: all three run in the one turn.
@Test(.timeLimit(.minutes(1)))
func aStaleFrontAppReadingAfterOpenAppDoesNotHoldTheTypeBack() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: calculator)
    let workspace = FakeWorkspace(clock: clock, installed: [LaunchableApp(name: "TextEdit", bundleID: "com.apple.TextEdit", isRunning: true)],
                                  front: "com.apple.calculator")
    // TextEdit's document has the focus at once; the front app reads as Calculator for 150 ms.
    let stale = { var t = document; t.frontmostPID = calculator.pid; return t }()
    workspace.cameToFront = { _ in
        desktop.setFocus(stale)
        desktop.later(150) { $0.setFocus(document) }
    }
    desktop.react = { d, code, flags in if code == 45, flags.contains(.maskCommand) { d.later(300) { $0.setFocus(untitledText) } } } // cmd+n
    let rig = WindowRig(turns: [VM.turn(["open-app \"TextEdit\"", "key cmd+n", "type \"x\""]), VM.turn(["done \"written\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "Write x in a new TextEdit document.") == .done(summary: "written", verified: nil))
    #expect(desktop.typed == [.init(app: "TextEdit, Untitled", text: "x")], "into the new window, in the first turn")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == [.ok, .ok, .ok], "all three ran in the one turn")
}

/// The mirror: when the focus really goes to a third app after cmd+n, the `type` is still
/// held back, and nothing is typed anywhere.
@Test(.timeLimit(.minutes(1)))
func aTypeAfterOpenAppIsStillHeldBackWhenTheFocusGoesToAThirdApp() async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: calculator)
    let workspace = FakeWorkspace(clock: clock, installed: [LaunchableApp(name: "TextEdit", bundleID: "com.apple.TextEdit", isRunning: true)],
                                  front: "com.apple.calculator")
    let stale = { var t = document; t.frontmostPID = calculator.pid; return t }()
    workspace.cameToFront = { _ in
        desktop.setFocus(stale)
        desktop.later(150) { $0.setFocus(document) }
    }
    desktop.react = { d, code, flags in if code == 45, flags.contains(.maskCommand) { d.later(300) { $0.setFocus(chatPrompt) } } } // cmd+n
    let rig = WindowRig(turns: [VM.turn(["open-app \"TextEdit\"", "key cmd+n", "type \"x\""]), VM.turn(["done \"no\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "no", verified: nil))
    #expect(desktop.typed.isEmpty, "nothing typed into the chat app, or anywhere")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.map(\.outcome) == [.ok, .ok, heldBack(after: "key cmd+n")])
}

/// The front app as the live lookup reads it (`FrontAppReader`): the focused app from
/// Accessibility (`accessible`, nil: unreadable), else a workspace reading that never updates
/// (`stuckAt`), as in the command-line tool live.
private struct FrontFromReader: TargetIdentifying {
    let desktop: Desktop
    let stuckAt: Int32
    let accessible: Bool

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        guard var t = await desktop.identity(at: point) else { return nil }
        let focused = desktop.focused?.pid
        let reader = FrontAppReader(accessibility: { [accessible] in accessible ? focused : nil }, workspace: { [stuckAt] in stuckAt })
        t.frontmostPID = reader.pid()
        return t
    }
}

/// Live (22 Dec, fault 1): in the command-line tool the workspace's front app did not catch up
/// after `open-app` within the wait, so every later command was held back. Read from
/// Accessibility, the front app is current: `open-app`, `key cmd+n` and `type` run in one turn.
/// When Accessibility cannot be read, the stuck reading holds the keys back: nothing is typed
/// into an app the loop cannot confirm.
@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func aWorkspaceFrontAppThatNeverUpdatesDoesNotHoldTheTurnBack(accessible: Bool) async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let workspace = FakeWorkspace(clock: clock, installed: [LaunchableApp(name: "TextEdit", bundleID: "com.apple.TextEdit", isRunning: true)],
                                  front: "com.anthropic.claudefordesktop")
    workspace.cameToFront = { _ in desktop.setFocus(document) }
    desktop.react = { d, code, flags in if code == 45, flags.contains(.maskCommand) { d.later(300) { $0.setFocus(untitledText) } } } // cmd+n
    let targets = FrontFromReader(desktop: desktop, stuckAt: chatPrompt.pid ?? 0, accessible: accessible)
    let rig = WindowRig(turns: [VM.turn(["open-app \"TextEdit\"", "key cmd+n", "type \"x\""]), VM.turn(["done \"written\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: targets, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "Write x in a new TextEdit document.") == .done(summary: "written", verified: nil))
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    if accessible {
        #expect(desktop.typed == [.init(app: "TextEdit, Untitled", text: "x")], "into the new window, in the first turn")
        #expect(sent[1].receipts.map(\.outcome) == [.ok, .ok, .ok])
    } else {
        #expect(desktop.typed.isEmpty, "nothing typed anywhere")
        #expect(sent[1].receipts.map(\.outcome) == [.ok, heldBack(after: "open-app"), heldBack(after: "open-app")])
    }
}

/// A `done` after an `open-app` that came to the front is taken at once, in the same reply:
/// the loop saw the app in front itself. (It waited for the next picture before, like a `done`
/// after any input; it still does after keys, typing and clicks: DoneAfterOpenAppTests.)
@Test(.timeLimit(.minutes(1)))
func aDoneAfterOpenAppIsTakenOnceTheAppIsInFront() async throws {
    let clock = VirtualClock()
    let workspace = FakeWorkspace(clock: clock, installed: [calculatorApp])
    let rig = WindowRig(turns: [VM.turn(["open-app \"Calculator\"", "done \"opened\""]), VM.turn(["done \"again\""])], clock: clock,
                        policy: AllowAllPolicy(), launcher: workspace) { $0.doneUnseen = false }
    #expect(await rig.loop.run(task: "x") == .done(summary: "opened", verified: nil))
    let sent = await rig.actor.sent
    #expect(sent.count == 1, "no second turn just to say done")
}

/// Live: `open-app "TextEdit"`, `key cmd+n`, `type`: the new window was there, but its text area
/// had no keyboard focus yet at the first settled focus read, so the text was held back. The
/// `type` now waits for a field that takes typing, up to `shortcutTypeWaitMs` (1000 ms) after
/// the shortcut. With the text area focused 600 ms after cmd+n, all of it runs in one turn;
/// when no such field ever has the focus, the text is held back as before, after that wait.
@Test(.timeLimit(.minutes(1)), arguments: [600, nil])
func aTypeAfterANewWindowShortcutWaitsForItsTextArea(textAreaAfterMs: Int?) async throws {
    let clock = VirtualClock()
    let desktop = Desktop(clock: clock, focus: chatPrompt)
    let workspace = FakeWorkspace(clock: clock, installed: [textEditApp], front: "com.anthropic.claudefordesktop")
    workspace.cameToFront = { _ in desktop.setFocus(openPanelFiles) }
    desktop.react = { d, code, flags in
        guard code == 45, flags.contains(.maskCommand) else { return } // cmd+n
        d.later(40) { $0.setFocus(untitledWindow) }
        if let ms = textAreaAfterMs { d.later(ms) { $0.setFocus(untitledText) } }
    }
    let rig = WindowRig(turns: [VM.turn(["open-app \"TextEdit\"", "key cmd+n", "type \"Groceries\"", "done \"written\""]), VM.turn(["done \"written\""])],
                        clock: clock, policy: AllowAllPolicy(), targets: desktop, launcher: workspace)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "Write Groceries in a new TextEdit document.") == .done(summary: "written", verified: nil))
    let sent = await rig.actor.sent
    if textAreaAfterMs != nil {
        #expect(desktop.typed == [.init(app: "TextEdit, Untitled", text: "Groceries")], "into the new window's text area")
        #expect(sent.count == 1, "one turn")
    } else {
        #expect(desktop.typed.isEmpty)
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.outcome) == [.ok, .ok, heldBack(after: "key cmd+n")])
        let n = try #require(rig.sink.events.first { $0.type == .keyDown && $0.isTagged && $0.keyCode == 45 })
        let held = try #require(sent[1].receipts.last)
        let waited = ms(MonotonicInstant(nanoseconds: n.time), held.startedAt.nanoseconds)
        #expect(waited >= 1000 && waited < 1200, "held back once the 1000 ms after the shortcut had passed (\(waited) ms)")
    }
}
