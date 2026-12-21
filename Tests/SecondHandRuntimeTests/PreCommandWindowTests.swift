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

private struct WindowRig {
    let clock = VirtualClock()
    let arbiter = InputArbiter()
    let tap: VirtualTap
    let sink: RecordingEventSink
    let executor: InputExecutor
    let actor: VirtualModel
    let frames = FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)])
    let loop: AgentLoop

    init(turns: [[VirtualModel.Step]], policy: any SafetyPolicy = ConfirmPolicy(), context: (any ActionContextProvider)? = nil,
         targets: (any TargetIdentifying)? = nil, slowLookupMs: Int? = nil, lateEventsMs: Int? = nil,
         settling: Bool = false, watcher watcherTurns: [[VirtualModel.Step]]? = nil, configure: (inout AgentSettings) -> Void = { _ in }) {
        sink = RecordingEventSink(clock: clock)
        tap = VirtualTap(arbiter: arbiter, clock: clock)
        tap.watch(sink)
        var c = InputExecutor.Configuration()
        c.defaultSpeed = .instant
        executor = InputExecutor(sink: sink, arbiter: arbiter, clock: clock, pointer: FixedPointerLocator(CGPoint(x: 10, y: 10)), configuration: c)
        actor = VirtualModel(clock: clock, turns: turns, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
        let safety = VirtualModel(clock: clock, turns: Array(repeating: VM.reply("CONFIRM\nsends it"), count: 8))
        let watcher = VirtualModel(clock: clock, turns: watcherTurns ?? Array(repeating: VM.reply("YES\nthe screen shows it"), count: 20))
        var settings = testAgentSettings()
        settings.interruptEventGraceMs = 2000
        configure(&settings)
        let clock = self.clock
        let source: any FrameSource = settling ? SettlingFrames(inner: frames, clock: clock) : frames
        let lookups: (any ActionContextProvider)? = slowLookupMs.map { SlowContext(clock: clock, ms: $0) } ?? context
        let executor = self.executor
        let hands: any ActionExecutor = lateEventsMs.map { DelayedInterrupts(inner: executor, clock: clock, ms: $0) } ?? executor
        loop = AgentLoop(dependencies: AgentDependencies(frames: source, executor: hands, overlay: RecordingOverlay(), model: actor, safety: policy,
                                                         context: lookups,
                                                         clock: clock, roles: [.safety: safety, .watcher: watcher],
                                                         latch: InputExecutorLatch(executor), targets: targets),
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
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "sent", verified: true))
    let click = try #require(rig.agentClicks.first)
    #expect(ms(answeredAt, click.time) >= 400, "held after the answer (took \(ms(answeredAt, click.time)) ms)")
    #expect(ms(answeredAt, click.time) < 500, "no click quiet period after Allow (took \(ms(answeredAt, click.time)) ms)")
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
    #expect(await outcome == .done(summary: "sent", verified: true), "no pause")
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
    #expect(await outcome == .done(summary: "sent", verified: true))
    #expect(rig.agentClicks.count == 1)
    #expect(await rig.actor.sent.count == 1, "no re-plan")
}

/// The tap lags 100 ms: Return's event arrives after the answer. Hands syncs with the tap
/// before judging the answer, so it is the gesture.
@Test(.timeLimit(.minutes(1)))
func anAnsweringKeyDownDeliveredLateStillRunsTheApprovedCommand() async throws {
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.tap.lagMs = 100
    rig.user(.keyDown, key: 36) // Return presses Allow; the app answers before the tap reports it
    await rig.sleep(5)
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    await rig.sleep(600)
    rig.user(.keyUp, key: 36)
    #expect(await outcome == .done(summary: "sent", verified: true))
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
    #expect(await outcome == .done(summary: "replanned", verified: true))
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
    #expect(await outcome == .done(summary: "sent", verified: true), "re-pressing shift is not the next command: movement only delays")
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
    #expect(await outcome == .done(summary: "opened", verified: true), "input before the answer does not count")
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
    #expect(await outcome == .done(summary: "sent", verified: true), "typing the answer is the answering act")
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
    #expect(await rig.loop.run(task: "two") == .done(summary: "two", verified: true))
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
    #expect(await outcome == .done(summary: "sent", verified: true))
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
    #expect(await outcome == .done(summary: "both", verified: true), "the refused press does not count against the real answer")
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
    let rig = WindowRig(turns: [approveTurn])
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    #expect(await rig.loop.confirmPending(true, source: .userInterface) == .accepted)
    #expect(await outcome == .done(summary: "sent", verified: true))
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
    #expect(await outcome == .done(summary: "filled", verified: true))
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
    let rig = WindowRig(turns: [approveTurn], targets: targets)
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    targets.set { p in p == nil ? element("focus") : element("hud-pill", pid: ownPID) }
    rig.clickAllow()
    await rig.loop.confirmPending(true, source: .userInterface)
    #expect(await outcome == .done(summary: "sent", verified: true))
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
    #expect(await outcome == .done(summary: "saved", verified: true))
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
    let rig = WindowRig(turns: [approveTurn], slowLookupMs: 20)
    async let outcome = rig.loop.run(task: "send it")
    #expect(await rig.waitFor(isConfirmation))
    rig.clickAllow()
    let answeredAt = rig.clock.now()
    await rig.loop.confirmPending(true, source: .userInterface)
    let moved = Task {
        try? await rig.clock.sleep(nanoseconds: answeredAt.nanoseconds &+ 30_000_000 &- rig.clock.now().nanoseconds)
        rig.user(.mouseMoved, at: CGPoint(x: 702, y: 40)) // 2 pt: more than jitter
    }
    #expect(await outcome == .done(summary: "sent", verified: true), "not a pause")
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
        $0.turnSettleTimeoutMs = 1500 // as by default (the tests' settings shorten it)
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

// MARK: - Review 3, item 9: see before you type

/// A desktop for the keyboard-focus rules: where keyboard focus is, moved by the agent's
/// own keys and clicks as `react` says, and what was typed into which app. It answers the
/// loop's identity lookups (the fake Accessibility backend).
private final class Desktop: TargetIdentifying, @unchecked Sendable {
    struct Typed: Equatable { var app: String; var text: String }
    private let lock = NSLock()
    private var focus: TargetIdentity
    private var under: @Sendable (CGPoint) -> TargetIdentity
    private var typedLog: [Typed] = []
    private var returnsIn: [String] = []
    /// Called for each key down Hands posts (key code, flags), before it is logged.
    var react: (@Sendable (Desktop, Int64, CGEventFlags) -> Void)?
    /// Called for each click Hands posts (at its point).
    var clicked: (@Sendable (Desktop, CGPoint) -> Void)?

    init(focus: TargetIdentity, under: @escaping @Sendable (CGPoint) -> TargetIdentity) {
        self.focus = focus
        self.under = under
    }

    func setFocus(_ t: TargetIdentity) { lock.withLock { focus = t } }
    var focused: TargetIdentity { lock.withLock { focus } }
    /// What was typed, per app, in order (runs of one app joined).
    var typed: [Typed] { lock.withLock { typedLog } }
    func typed(in app: String) -> String { typed.filter { $0.app == app }.map(\.text).joined() }
    var returns: [String] { lock.withLock { returnsIn } }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        lock.withLock { point.map(under) ?? focus }
    }

    /// Follows what Hands posts.
    func watch(_ sink: RecordingEventSink) {
        sink.onPost { [self] e in
            guard e.isTagged else { return }
            if e.type == .leftMouseDown { clicked?(self, e.location); return }
            guard e.type == .keyDown else { return }
            let app = focused.appName ?? "?"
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

private func app(_ name: String, pid: Int32, window: String = "main", element: String, role: String = "text field", title: String? = nil) -> TargetIdentity {
    TargetIdentity(pid: pid, frontmostPID: pid, element: TargetToken("\(pid)-\(element)"), window: TargetToken("\(pid)-\(window)"),
                   appName: name, roleDescription: role, title: title)
}

private let chatPrompt = app("Claude", pid: 10, element: "prompt", role: "text area", title: "Prompt")
private let spotlightField = app("Spotlight", pid: 20, window: "panel", element: "search", title: "Spotlight Search")
private let calculator = app("Calculator", pid: 30, element: "display", role: "group")

private func noLook(_ s: inout AgentSettings) {
    s.turnSettleTimeoutMs = 1500 // as by default: the screen settles before the next turn's frame
}

/// The live run that typed into a chat app: one turn opened Spotlight, typed the app's name,
/// pressed Return and typed the sum before Calculator was in front.
@Test(.timeLimit(.minutes(1)))
func theSpotlightRunTypesNothingIntoTheChatAppAndTheSumOnlyIntoCalculator() async throws {
    let desktop = Desktop(focus: chatPrompt) { _ in chatPrompt }
    let done = "done \"Calculator is open with 17 × 23 = 391 shown on the display.\""
    let rig = WindowRig(turns: [
        VM.turn(["key cmd+space", "wait-change", "type \"Calculator\"", "wait-change 2000", "key return", "wait-change 2000",
                 "type \"17*23\"", "key return", "wait-change", done]),
        VM.turn(["type \"Calculator\"", "wait-change 2000", "key return", "wait-change 2000", "type \"17*23\"", "key return", "wait-change", done]),
        VM.turn(["type \"17*23\"", "key return", "wait-change", done]),
    ], policy: AllowAllPolicy(), targets: desktop, settling: true, configure: noLook)
    desktop.watch(rig.sink)
    desktop.react = { [rig] d, code, flags in
        if code == 49, flags.contains(.maskCommand) { // Spotlight opens
            d.setFocus(spotlightField)
            rig.frames.push(FakeFrameSource.makeFrame(rig.frames.latest()!.id.rawValue + 1, changeScore: 0.4))
        } else if code == 36, d.focused == spotlightField { // Spotlight closes; Calculator starts and comes forward a moment later
            d.setFocus(chatPrompt)
            Task {
                for step in 1...3 {
                    rig.frames.push(FakeFrameSource.makeFrame(rig.frames.latest()!.id.rawValue + 1, changeScore: 0.4))
                    try? await rig.clock.sleep(ms: 150)
                    if step == 2 { d.setFocus(calculator) }
                }
            }
        }
    }
    let outcome = await rig.loop.run(task: "Open the Calculator app and work out 17 times 23.")
    #expect(outcome == .done(summary: "Calculator is open with 17 × 23 = 391 shown on the display.", verified: true))
    #expect(desktop.typed(in: "Claude").isEmpty, "nothing typed into the chat app")
    #expect(!desktop.returns.contains("Claude"), "and nothing sent there")
    #expect(desktop.typed == [.init(app: "Spotlight", text: "Calculator"), .init(app: "Calculator", text: "17*23")], "the sum typed once, into Calculator")
    let sent = await rig.actor.sent
    try #require(sent.count == 3, "re-planned after cmd+space and again after Return")
    #expect(sent[0].focus == "Claude, text area \"Prompt\"", "the model is shown the keyboard focus")
    #expect(sent[1].focus == "Spotlight, text field \"Spotlight Search\"")
    #expect(sent[1].receipts.contains { $0.seq == 3 && $0.outcome == .failed(reason: "not run: keyboard focus moved to Spotlight, text field \"Spotlight Search\", which you have not seen; look at the new frame first") })
    #expect(sent[2].focus == "Calculator, group")
    #expect(sent[2].receipts.contains { $0.seq == 5 && $0.outcome == .failed(reason: "not run: Return was pressed earlier in this turn, and what it did is not on the frame you planned from; look at the new frame first") })
}

@Test(.timeLimit(.minutes(1)))
func clickAFieldThenTypeThenReturnRunsInOneTurn() async throws {
    let field = app("Notes", pid: 40, element: "title")
    let desktop = Desktop(focus: chatPrompt) { _ in field }
    desktop.clicked = { d, _ in d.setFocus(field) }
    let rig = WindowRig(turns: [VM.turn(["click 300,300", "type \"hello\"", "key return", "done \"typed\""])], policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "type hello") == .done(summary: "typed", verified: true))
    #expect(desktop.typed == [.init(app: "Notes", text: "hello")])
    #expect(desktop.returns == ["Notes"])
    #expect(await rig.actor.sent.count == 1, "one turn")
}

@Test(.timeLimit(.minutes(1)))
func selectAllThenTypeInTheSameFieldRuns() async throws {
    let field = app("TextEdit", pid: 41, element: "doc", role: "text area")
    let desktop = Desktop(focus: field) { _ in field }
    let rig = WindowRig(turns: [VM.turn(["key cmd+a", "type \"new text\"", "done \"replaced\""])], policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "replace it") == .done(summary: "replaced", verified: true))
    #expect(desktop.typed(in: "TextEdit") == "new text")
}

@Test(.timeLimit(.minutes(1)))
func tabBetweenFieldsOfOneWindowRuns() async throws {
    let first = app("Contacts", pid: 42, element: "first"), last = app("Contacts", pid: 42, element: "last")
    let desktop = Desktop(focus: first) { _ in first }
    desktop.react = { d, code, _ in if code == 48 { d.setFocus(d.focused == first ? last : first) } }
    let rig = WindowRig(turns: [VM.turn(["type \"Ada\"", "key tab", "type \"Lovelace\"", "done \"filled\""])], policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "fill it") == .done(summary: "filled", verified: true))
    #expect(desktop.typed(in: "Contacts") == "AdaLovelace")
    #expect(await rig.actor.sent.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aSheetThatOpensBeforeTypeDropsIt() async throws {
    let doc = app("TextEdit", pid: 43, element: "doc", role: "text area")
    let sheet = app("TextEdit", pid: 43, window: "save-sheet", element: "name", title: "Save As")
    let desktop = Desktop(focus: doc) { _ in doc }
    desktop.react = { d, code, flags in if code == 1, flags.contains(.maskCommand) { d.setFocus(sheet) } } // cmd+s
    let rig = WindowRig(turns: [VM.turn(["key cmd+s", "type \"report\"", "key return", "done \"saved\""]),
                                VM.turn(["type \"report\"", "done \"named\""])], policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "save it as report") == .done(summary: "named", verified: true))
    #expect(desktop.typed == [.init(app: "TextEdit", text: "report")], "typed once, after the sheet was seen")
    #expect(desktop.returns.isEmpty)
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].focus == "TextEdit, text field \"Save As\"")
}

/// Accessibility gives no window: the app's process id decides.
@Test(.timeLimit(.minutes(1)))
func withoutAWindowTheAppDecides() async throws {
    func noWindow(_ name: String, pid: Int32, _ element: String) -> TargetIdentity {
        TargetIdentity(pid: pid, frontmostPID: pid, element: TargetToken("\(pid)-\(element)"), window: nil, appName: name, roleDescription: "text field")
    }
    let a1 = noWindow("Forms", pid: 44, "a1"), a2 = noWindow("Forms", pid: 44, "a2"), other = noWindow("Chat", pid: 45, "box")
    let desktop = Desktop(focus: a1) { _ in a1 }
    desktop.react = { d, code, _ in
        if code == 48 { d.setFocus(a2) } // tab: another field of the same app
        if code == 36 { d.setFocus(other) }
    }
    let rig = WindowRig(turns: [VM.turn(["key tab", "type \"x\"", "key return"]), VM.turn(["done \"ok\""])], policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Forms") == "x", "the same app, no window to compare")
    // Another app takes the focus (still no window): its process id differs, so `type` waits.
    let rig2 = WindowRig(turns: [VM.turn(["key f5", "type \"y\""]), VM.turn(["done \"ok\""])], policy: AllowAllPolicy(), targets: desktop)
    desktop.setFocus(a1)
    desktop.react = { d, code, _ in if code == 96 { d.setFocus(other) } } // f5
    desktop.watch(rig2.sink)
    #expect(await rig2.loop.run(task: "y") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Chat").isEmpty, "not typed into the other app")
    let sent = await rig2.actor.sent
    try #require(sent.count == 2)
    #expect(sent[1].receipts.contains { $0.seq == 2 && $0.outcome == .failed(reason: "not run: keyboard focus moved to Chat, text field, which you have not seen; look at the new frame first") })
}

/// A line break in `type` is a Return: what comes after it waits for a new frame.
@Test(.timeLimit(.minutes(1)))
func aLineBreakInTypeIsAReturn() async throws {
    let doc = app("TextEdit", pid: 46, element: "doc", role: "text area")
    let desktop = Desktop(focus: doc) { _ in doc }
    let rig = WindowRig(turns: [VM.turn(["type \"first line\\nsecond line\"", "type \"more\""]), VM.turn(["done \"ok\""])],
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "write two lines") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "TextEdit") == "first line", "nothing after the line break")
    #expect(desktop.returns == ["TextEdit"])
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("Command #1 ran up to its first return") })
}

/// `--verify-done never`: a `done` written in the same turn as input is still checked.
@Test(.timeLimit(.minutes(1)))
func aBlindDoneIsCheckedEvenWithVerificationOff() async throws {
    let doc = app("TextEdit", pid: 47, element: "doc", role: "text area")
    let desktop = Desktop(focus: doc) { _ in doc }
    let rig = WindowRig(turns: [VM.turn(["type \"milk\"", "done \"wrote milk\""]), VM.turn(["done \"wrote milk\""])],
                        policy: AllowAllPolicy(), targets: desktop) { $0.verifyDone = false }
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "write milk") == .done(summary: "wrote milk", verified: true), "the blind one was checked by the watcher")
    #expect(await rig.actor.sent.count == 1, "no extra actor turn: the watcher looked")
}

@Test(.timeLimit(.minutes(1)))
func aBlindDoneTheWatcherCannotCheckIsNotTaken() async throws {
    let rig = WindowRig(turns: [VM.turn(["key a", "done \"blind\""]), VM.turn(["done \"seen\""])], policy: AllowAllPolicy(), watcher: []) {
        $0.verifyDone = false
    }
    #expect(await rig.loop.run(task: "x") == .done(summary: "seen", verified: nil), "the next turn, with a fresh frame, said done")
    let sent = await rig.actor.sent
    try #require(sent.count == 2)
    #expect(notes(sent[1]).contains { $0.hasPrefix("Your done came in the same turn as input") })
}

// MARK: Sending needs a yes

private struct FocusContext: ActionContextProvider {
    let context: ActionContext
    func context(at screenPoint: CGPoint?) async -> ActionContext { context }
}

@Test(.timeLimit(.minutes(1)))
func returnInAMessagingAppAsksFirstAndADenyIsRefused() async throws {
    let slackBox = app("Slack", pid: 48, element: "composer", role: "text area", title: "Message #general")
    let desktop = Desktop(focus: slackBox) { _ in slackBox }
    let context = FocusContext(context: ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXTitle: "Message #general",
                                                      targetAXRole: "AXTextArea"))
    let rig = WindowRig(turns: [VM.turn(["type \"see you at 5\"", "key return", "done \"sent\""]), VM.turn(["done \"not sent\""])],
                        policy: DefaultSafetyPolicy(), context: context, targets: desktop)
    desktop.watch(rig.sink)
    let reasons = Mutex<[String]>([])
    let watcher = Task { for await u in rig.loop.updates { if case .confirmationNeeded(let r, _) = u { reasons.withLock { $0.append(r) } } } }
    async let outcome = rig.loop.run(task: "tell them")
    #expect(await rig.waitFor(isConfirmation))
    await rig.loop.confirmPending(false, source: .programmatic) // `--on-confirm deny`
    #expect(await outcome == .done(summary: "not sent", verified: nil))
    watcher.cancel()
    #expect(reasons.withLock { $0 }.first?.hasPrefix("This would send what is typed in Slack.") == true)
    #expect(desktop.typed(in: "Slack") == "see you at 5")
    #expect(desktop.returns.isEmpty, "Return was never pressed")
}

/// Return commits (here: sends) while the focus stays where it was, so the focus rule alone
/// cannot see it: nothing more is typed in the turn.
@Test(.timeLimit(.minutes(1)))
func typeAfterReturnInTheSameAppWaits() async throws {
    let desktop = Desktop(focus: chatPrompt) { _ in chatPrompt }
    let rig = WindowRig(turns: [VM.turn(["type \"hello\"", "key return", "type \"and more\"", "key return"]), VM.turn(["done \"ok\""])],
                        policy: AllowAllPolicy(), targets: desktop)
    desktop.watch(rig.sink)
    #expect(await rig.loop.run(task: "say hello") == .done(summary: "ok", verified: nil))
    #expect(desktop.typed(in: "Claude") == "hello")
    #expect(desktop.returns == ["Claude"], "one Return")
}
