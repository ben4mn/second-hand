import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

typealias VM = VirtualModel

private func cmds(_ r: [VirtualHands.Record]) -> [Command] { r.map(\.command.command) }

/// Runs `body` while `run` is in flight and returns the run's outcome.
private func whileRunning(_ rig: Rig, task: String = "do it", _ body: @escaping @Sendable (AgentLoop) async -> Void) async -> RunOutcome {
    let loop = rig.loop
    async let outcome = loop.run(task: task)
    await body(loop)
    return await outcome
}

private func waitForConfirmation(_ loop: AgentLoop) async -> String? {
    await waitForState(loop) { if case .waitingForUser(.confirmation(let r)) = $0 { r } else { nil } }
}

/// Waits, event-driven, for the loop to enter a state. `stateChanges` buffers every
/// transition from the loop's creation, so nothing is missed and no wall clock is
/// involved; a run that ends first returns nil.
private func waitForState<T>(_ loop: AgentLoop, _ match: (AgentState) -> T?) async -> T? {
    for await state in loop.stateChanges {
        if let m = match(state) { return m }
    }
    return nil
}

/// Virtual-clock tests run one at a time: each clock advances when the process is
/// quiet, and dozens of them in parallel on a small CI runner starve each other.
@Suite(.serialized)
struct AgentLoopTests {
    // MARK: - Streaming execution

    @Test(.timeLimit(.minutes(1)))
    func firstCommandRunsWhileTheModelIsStillStreaming() async throws {
        // The `done` after the click waits for the next picture: the second turn says it.
        let rig = Rig(turns: [VM.turn(["Opening the menu.", "frame 1", "click 100,100", "say \"clicked\"", "key cmd+s", "wait-change", "done \"saved\""]),
                              VM.turn(["done \"saved\""])])
        let outcome = await rig.loop.run(task: "save")
        #expect(outcome == .done(summary: "saved", verified: nil))
        let records = await rig.hands.records
        #expect(cmds(records) == [.click(at: ActionPoint(100, 100), button: .left, count: 1), .key([KeyChord(.cmd, .character("s"))])])
        let finished = try #require(await rig.actor.finishedAt.first)
        try #require(records.count == 2)
        #expect(records[0].finishedAt < finished, "the click ran before the model finished its turn")
        // 1440-pixel picture of a 1440-point display: pixels map 1:1 to points.
        #expect(records[0].mapper.screenPoint(ActionPoint(100, 100)) == CGPoint(x: 100, y: 100))
        #expect(await rig.loop.state == .idle)
        #expect(await rig.overlay.intents == 2)
        let audit = await rig.audit.records
        #expect(audit.map(\.command).contains("click 100,100"))
        #expect(audit.allSatisfy { $0.session == "test" })
    }

    @Test(.timeLimit(.minutes(1)))
    func overlayAndSayGoToTheirOwners() async {
        let rig = Rig(turns: [VM.turn(["circle 10,10,5", "label 20,20 \"here\"", "say \"look\"", "clear", "done"])])
        let updates = rig.loop.updates
        #expect(await rig.loop.run(task: "show me") == .done(summary: "", verified: nil))
        #expect(await rig.overlay.drawn.map(\.command.keyword) == ["circle", "label", "clear"])
        #expect(await rig.hands.records.isEmpty)
        var said: [String] = []
        for await u in updates {
            if case .say(let s) = u { said.append(s) }
            if case .turnFinished = u { break }
        }
        #expect(said == ["look"])
    }

    @Test(.timeLimit(.minutes(1)))
    func coordinatesFollowTheModelsOwnSpace() async throws {
        // A Qwen2.5-VL-style model answers in pixels of the picture its server resized:
        // 1280x800 is seen as 1288x812, so (644, 406) is the center of the display.
        let resized = Rig(turns: [VM.turn(["click 644,406", "done"])],
                          actorCapabilities: ProviderCapabilities(maxImageLongSide: 1280, modelImageResize: .qwen25VL))
        _ = await resized.loop.run(task: "x")
        let r = try #require(await resized.hands.records.first)
        let p = r.mapper.screenPoint(ActionPoint(644, 406))
        #expect(abs(p.x - 720) <= 1 && abs(p.y - 450) <= 1, "\(p)")
        let unscaled = CoordinateMapper(geometry: r.mapper.geometry, pictureSize: CGSize(width: 1280, height: 800), space: .pixels).screenPoint(ActionPoint(644, 406))
        #expect(unscaled.x > 724, "without the rule the click would land off-center")
        #expect(await resized.actor.sent.first?.frames.first?.encoded.pixelSize == CGSize(width: 1280, height: 800))

        // A norm1000 model.
        let norm = Rig(turns: [VM.turn(["click 500,500", "done"])],
                       actorCapabilities: ProviderCapabilities(preferredCoordinates: .norm1000, maxImageLongSide: 1280))
        _ = await norm.loop.run(task: "x")
        let n = try #require(await norm.hands.records.first)
        #expect(n.mapper.screenPoint(ActionPoint(500, 500)) == CGPoint(x: 720, y: 450))
    }

    // MARK: - Stale commands

    @Test(.timeLimit(.minutes(1)))
    func staleCommandsAreDroppedAndReported() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "click 300,300", "key return", "done \"too early\""]), VM.turn(["done \"after\""])],
                      configure: { _, screen in
                          // Only the area right of x = 200 changed since the frame.
                          screen.changeRule = { _, near, _, _ in (near?.x ?? 0) > 200 }
                      })
        let outcome = await rig.loop.run(task: "x")
        #expect(outcome == .done(summary: "after", verified: nil))
        #expect(cmds(await rig.hands.records) == [.click(at: ActionPoint(100, 100), button: .left, count: 1)])
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.map(\.description).contains("#2 stale"))
        #expect(await rig.actor.interrupts >= 1, "a stale target cuts the turn short")
    }

    /// Regression (Proving Ground form): after typing into one field, the click on the
    /// field below it came back stale, because the typing itself changed the screen near
    /// the target. Only changes before the turn's own input count.
    @Test(.timeLimit(.minutes(1)))
    func ownInputDoesNotMakeChainedCommandsStale() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "type \"Ada\"", "click 100,140", "type \"ada@example.com\"", "done \"filled\""]), VM.turn(["done \"filled\""])])
        let outcome = await rig.loop.run(task: "fill the form")
        #expect(outcome == .done(summary: "filled", verified: nil))
        let ran = cmds(await rig.hands.records).filter { if case .click = $0 { true } else { false } }
        #expect(ran == [.click(at: ActionPoint(100, 100), button: .left, count: 1), .click(at: ActionPoint(100, 140), button: .left, count: 1)])
        #expect(rig.screen.reactions >= 2, "the screen did react to the first click and the typing")
    }

    @Test(.timeLimit(.minutes(1)))
    func changeBeforeTheFirstInputStillMakesChainedCommandsStale() async throws {
        // Something else moved on screen while the model was thinking: still stale.
        let rig = Rig(turns: [VM.turn(ttftMs: 300, ["click 100,100", "click 300,300", "done"]), VM.turn(["done \"after\""])],
                      configure: { clock, screen in
                          screen.changeRule = { since, near, _, frames in
                              (near?.x ?? 0) > 200 && frames.contains { $0.id > since && $0.changeScore >= 0.5 }
                          }
                          Task { try? await clock.sleep(ms: 100); screen.changeNow() }
                      })
        _ = await rig.loop.run(task: "x")
        #expect(cmds(await rig.hands.records) == [.click(at: ActionPoint(100, 100), button: .left, count: 1)])
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.map(\.description).contains("#2 stale"))
    }

    /// Regression (Proving Ground wait-load): the model saw a spinner and wrote
    /// `wait-change`; the result appeared while it was still writing, so waiting for a
    /// change after the newest frame timed out. A turn's first `wait-change` counts
    /// changes since the frame the model was shown.
    @Test(.timeLimit(.minutes(1)))
    func waitChangeCountsChangesSinceTheShownFrame() async throws {
        let rig = Rig(turns: [VM.turn(ttftMs: 600, ["wait-change"]), VM.turn(["done"])],
                      configure: { clock, screen in
                          Task { try? await clock.sleep(ms: 200); screen.changeNow() }
                      })
        _ = await rig.loop.run(task: "wait for it")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.map(\.description) == ["#1 ok"])
    }

    /// Regression (Proving Ground reaction): `wait-change 30000` waited the 10 s cap but
    /// the receipt said 30000 ms, and the model kept asking for longer waits.
    @Test(.timeLimit(.minutes(1)))
    func longWaitChangeReportsTheCappedWait() async throws {
        let rig = Rig(turns: [VM.turn(["wait-change 30000"]), VM.turn(["done"])])
        _ = await rig.loop.run(task: "wait")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.map(\.description) == ["#1 failed: no change within 10000 ms"])
    }

    /// L2: the words of the next turn's line, for the shapes a turn can end in.
    @Test func theHeldBackLineSaysWhatRanAndWhatToSendAgain() {
        let t = MonotonicInstant(nanoseconds: 1)
        func r(_ seq: Int, _ o: ReceiptOutcome) -> Receipt { Receipt(seq: seq, outcome: o, startedAt: t, finishedAt: t) }
        let h = HeldBack.endedBy("open-app")
        #expect(HeldBack.note([r(1, .ok)], h) == nil, "nothing held back: no line")
        #expect(HeldBack.note([r(1, .ok), r(2, h.receipt), r(3, h.receipt), r(4, h.receipt)], h)
            == "#1 ran; #2, #3 and #4 were not run because open-app ended this turn. Send them again if they still apply.")
        let stale = HeldBack.afterStale(3)
        #expect(HeldBack.note([r(1, .ok), r(2, .ok), r(3, .skippedStale), r(4, stale.receipt)], stale)
            == "#1 and #2 ran; #4 was not run because #3 was stale, so the rest of the turn did not run. Send it again if it still applies.")
        #expect(stale.receipt == .failed(reason: "not run: #3 was stale, so the rest of the turn did not run; you now see the newest screen. Send this again if it still applies."))
        let ret = HeldBack.endedBy(AgentLoop.describe(.type("a\nb")))
        #expect(HeldBack.note([r(1, ret.partly), r(2, ret.receipt)], ret)
            == "#1 ran in part; the rest of #1 and #2 were not run because the Return in your text ended this turn. Send them again if they still apply.")
        #expect(AgentLoop.describe(.key([KeyChord([], .named(.escape))])) == "key escape")
        #expect(AgentLoop.describe(.key([KeyChord(.cmd, .character("n"))])) == "key cmd+n")
    }

    @Test(.timeLimit(.minutes(1)))
    func commandBoundToAFrameNeverShownIsHeldBack() async throws {
        let rig = Rig(turns: [VM.turn(["frame 99", "click 1,1", "frame 1", "click 2,2"]), VM.turn(["done"])])
        _ = await rig.loop.run(task: "x")
        #expect(await rig.hands.records.isEmpty, "the turn ends at the unseen frame")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        let held = ReceiptOutcome.failed(reason: "not run: frame 99 was never sent to you; frames come only with a new turn, and you now see the newest one. "
                                          + "Send this again if it still applies.")
        #expect(second.receipts.map(\.outcome) == [held], "L2: held back, not failed; the model is stopped there")
        #expect(second.receipts.map(\.modelText).allSatisfy { !$0.contains("failed") })
        #expect(second.notes.contains(.text("Nothing ran; #2 was not run because frame 99 was never sent to you. Send it again if it still applies.")))
    }

    // MARK: - Settle pacing

    @Test(.timeLimit(.minutes(1)))
    func waitChangeWaitsForTheScreenToSettleNotAFixedSleep() async throws {
        // A click (not a shortcut, after which typing waits for a new frame) changes the screen.
        let rig = Rig(turns: [VM.turn(["click 10,10", "wait-change", "type \"Notes\"", "done"])])
        _ = await rig.loop.run(task: "open spotlight")
        let records = await rig.hands.records
        let key = try #require(records.first)
        let type = try #require(records.first { if case .typeDelta = $0.command.command { true } else { false } })
        let gap = type.startedAt.seconds(since: key.finishedAt) * 1000
        // change after 50 ms, 150 ms animation, 120 ms quiet = 320 ms; never a 1 s sleep.
        #expect(gap >= 300 && gap < 500, "gap \(gap) ms")
        let call = try #require(rig.screen.settleCalls.first)
        #expect(call.after == FrameID(1) && call.quiet == 120 && call.timeout == 3000)
    }

    @Test(.timeLimit(.minutes(1)))
    func nextTurnStartsWhenTheScreenSettles() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done"])])
        _ = await rig.loop.run(task: "x")
        let click = try #require(await rig.hands.records.first)
        let secondSend = try #require(await rig.actor.sentAt.dropFirst().first)
        let gap = secondSend.seconds(since: click.finishedAt) * 1000
        #expect(gap >= 300 && gap < 600, "gap \(gap) ms (settle + encode, not 1 s)")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.frames.first?.encoded.frameID ?? FrameID(0) > FrameID(1), "the next turn sees the new frame")
        #expect(second.receipts.map(\.description) == ["#1 ok"])
    }

    @Test(.timeLimit(.minutes(1)))
    func waitChangeWithoutAnyChangeTimesOut() async throws {
        let rig = Rig(turns: [VM.turn(["wait-change 400", "done"]), VM.turn(["done"])])
        let start = rig.clock.now()
        _ = await rig.loop.run(task: "x")
        #expect(rig.clock.ms(since: start) >= 400)
        #expect(rig.screen.settleCalls.first?.timeout == 400)
    }

    @Test(.timeLimit(.minutes(1)))
    func fixedWaitIsCapped() async throws {
        var s = AgentSettings.testing
        s.maxWaitMs = 200
        let rig = Rig(turns: [VM.turn(["wait 5000", "done"])], settings: s)
        let start = rig.clock.now()
        _ = await rig.loop.run(task: "x")
        let elapsed = rig.clock.ms(since: start)
        #expect(elapsed < 1500, "\(elapsed)")
    }

    // MARK: - Classic baseline

    @Test(.timeLimit(.minutes(1)))
    func classicModeWaitsForTheWholeReplyAndSleepsAFixedSecond() async throws {
        var s = AgentSettings.testing
        s.mode = .classic
        let rig = Rig(turns: [VM.turn(["click 10,10", "wait-change", "key return"]), VM.turn(["done"])], settings: s)
        _ = await rig.loop.run(task: "x")
        let records = await rig.hands.records
        let finished = try #require(await rig.actor.finishedAt.first)
        try #require(records.count == 2)
        #expect(records[0].startedAt >= finished, "classic runs nothing until the reply is complete")
        let gap = records[1].startedAt.seconds(since: records[0].finishedAt) * 1000
        #expect(abs(gap - 1000) < 1, "wait-change is a fixed 1 s pause in classic mode (\(gap))")
        let secondSend = try #require(await rig.actor.sentAt.dropFirst().first)
        let pause = secondSend.seconds(since: records[1].finishedAt) * 1000
        #expect(pause >= 1000 && pause < 1100, "then a fixed 1 s pause before the next frame (\(pause))")
        #expect(rig.screen.settleCalls.isEmpty)
    }

    // MARK: - Interrupts

    @Test(.timeLimit(.minutes(1)))
    func userInterruptMidTypeReleasesEverythingAndPauses() async throws {
        let rig = Rig(turns: [VM.turn(["click 50,50", "type \"hello world, this is a long line\"", "key return", "done"]), VM.turn(["done \"resumed\""])])
        await rig.hands.interrupt(atSeq: 2, kind: .keyboard, onTypeFragment: true)
        let outcome = await rig.loop.run(task: "x")
        #expect(outcome == .paused(.userInterrupt(.keyboard)))
        #expect(await rig.loop.state == .paused(.userInterrupt(.keyboard)))
        #expect(await !rig.hands.abortReasons.isEmpty, "held keys and buttons released")
        #expect(await rig.actor.interrupts >= 1)
        #expect(!cmds(await rig.hands.records).contains(.key([KeyChord([], .named(.return))])))

        let resumed = await rig.loop.resume()
        #expect(resumed == .done(summary: "resumed", verified: nil))
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.notes.contains(.userInterrupted(.keyboard)))
    }

    @Test(.timeLimit(.minutes(1)))
    func doubleEscapeStops() async {
        let rig = Rig(turns: [VM.turn(["click 50,50", "click 60,60", "done"])])
        await rig.hands.interrupt(atSeq: 1, kind: .doubleEscape)
        let outcome = await rig.loop.run(task: "x")
        #expect(outcome == .stopped)
        #expect(await rig.loop.state == .idle)
        #expect(await rig.hands.records.count <= 1)
    }

    /// The interrupt lands at every point of a turn: before the first turn, inside a
    /// command, after the command's receipt, and between two turns.
    enum InterruptTiming: CaseIterable { case beforeFirstTurn, duringCommand, afterReceipt, betweenTurns }

    @Test(.timeLimit(.minutes(1)), arguments: InterruptTiming.allCases, [UserInterrupt.Kind.mouse, .keyboard, .doubleEscape])
    func interruptIsNeverLostOrMisnamed(timing: InterruptTiming, kind: UserInterrupt.Kind) async {
        let rig = Rig(turns: [VM.turn(["click 50,50"]), VM.turn(["wait 100", "done"])])
        switch timing {
        case .beforeFirstTurn: await rig.hands.simulateInterrupt(kind)
        case .duringCommand: await rig.hands.interrupt(atSeq: 1, kind: kind)
        case .afterReceipt: await rig.hands.interruptWithLateEvent(atSeq: 1, kind: kind)
        case .betweenTurns: rig.screen.onEncode = { [hands = rig.hands] n in if n == 2 { await hands.simulateInterrupt(kind) } }
        }
        let outcome = await rig.loop.run(task: "x")
        #expect(outcome == (kind == .doubleEscape ? .stopped : .paused(.userInterrupt(kind))))
        #expect(await rig.hands.abortReasons.contains("user input"), "input was released")
        let ran = await rig.hands.records.filter { $0.outcome == .ok }.count
        #expect(ran == (timing == .betweenTurns ? 1 : 0))
    }

    @Test(.timeLimit(.minutes(1)))
    func doubleEscapeDuringAConfirmationStops() async {
        let rig = Rig(turns: [VM.turn(["confirm \"Send it?\"", "key return"])])
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForConfirmation(loop)
            await rig.hands.simulateInterrupt(.keyboard) // answers nothing, ignored
            await rig.hands.simulateInterrupt(.doubleEscape)
        }
        #expect(outcome == .stopped)
        #expect(await rig.hands.records.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func stopEndsTheRun() async {
        let rig = Rig(turns: [VM.turn(ttftMs: 5000, ["click 1,1"])])
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForState(loop) { $0 == .thinking ? true : nil }
            await loop.stop()
        }
        #expect(outcome == .stopped)
        #expect(await rig.loop.state == .idle)
        #expect(await rig.hands.records.isEmpty)
    }

    // MARK: - Watcher

    @Test(.timeLimit(.minutes(1)))
    func watcherVerifiesDone() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["done \"note saved\""])], roles: [.watcher: [VM.reply("**YES** — the note is saved")]], settings: s)
        #expect(await rig.loop.run(task: "save a note") == .done(summary: "note saved", verified: true))
        let asked = try #require(await rig.role(.watcher)?.sent.first)
        #expect(asked.frames.count == 1)
        #expect(asked.userText?.contains("Task: save a note") == true)
    }

    private var checkOnlyWhenUnseen: AgentSettings {
        var s = AgentSettings.testing
        s.verifyDone = true
        s.verifyDoneOnlyWhenUnseen = true
        return s
    }

    @Test(.timeLimit(.minutes(1)))
    func unseenOnlySkipsTheDoneCheckWhenTheTurnRanNoInput() async throws {
        let rig = Rig(turns: [VM.turn(["say \"It is already open\"", "done \"open\""])], roles: [.watcher: [VM.reply("YES\nopen")]],
                      settings: checkOnlyWhenUnseen)
        #expect(await rig.loop.run(task: "x") == .done(summary: "open", verified: nil))
        #expect(await rig.role(.watcher)?.sent.isEmpty == true, "the actor saw the screen it judged")
    }

    @Test(.timeLimit(.minutes(1)))
    func unseenOnlyStillChecksAfterInput() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"clicked\""])], roles: [.watcher: [VM.reply("YES\nclicked")]],
                      settings: checkOnlyWhenUnseen)
        #expect(await rig.loop.run(task: "x") == .done(summary: "clicked", verified: true))
        #expect(await rig.role(.watcher)?.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func unseenOnlyStillChecksWhenTheScreenChangedDuringTheTurn() async throws {
        let rig = Rig(turns: [VM.turn(["done \"loaded\""])], roles: [.watcher: [VM.reply("YES\nloaded")]], settings: checkOnlyWhenUnseen,
                      configure: { _, screen in screen.onEncode = { n in if n == 1 { screen.changeNow() } } })
        #expect(await rig.loop.run(task: "x") == .done(summary: "loaded", verified: true))
        #expect(await rig.role(.watcher)?.sent.count == 1, "the screen moved after the frame the actor saw")
    }

    /// A watcher NO stands until new input ran: repeating `done` on the same screen is
    /// checked again, and `maxDoneRejections` still applies.
    @Test(.timeLimit(.minutes(1)))
    func unseenOnlyNeverOverridesAWatcherNo() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"a\""]), VM.turn(["done \"b\""])],
                      roles: [.watcher: [VM.reply("NO\nnot saved"), VM.reply("YES\nsaved now")]], settings: checkOnlyWhenUnseen)
        #expect(await rig.loop.run(task: "x") == .done(summary: "b", verified: true))
        #expect(await rig.role(.watcher)?.sent.count == 2, "the second done is checked, not taken on the actor's word")
    }

    /// Review finding 8a: a command Hands refused posted nothing, so a watcher NO stands.
    @Test(.timeLimit(.minutes(1)))
    func aRefusedCommandDoesNotLiftAWatcherNo() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"a\""]), VM.turn(["click 20,20"]), VM.turn(["done \"b\""])],
                      roles: [.watcher: [VM.reply("NO\nnot saved"), VM.reply("YES\nsaved now")]], settings: checkOnlyWhenUnseen)
        await rig.hands.refuse(.click(at: ActionPoint(20, 20), button: .left, count: 1)) // turn 2's click
        #expect(await rig.loop.run(task: "x") == .done(summary: "b", verified: true))
        #expect(await rig.role(.watcher)?.sent.count == 2, "the done check still ran after a refused command")
    }

    @Test(.timeLimit(.minutes(1)))
    func theDoneCheckRunsWhenTurnedOnEvenWithoutInput() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["done \"open\""])], roles: [.watcher: [VM.reply("YES\nopen")]], settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "open", verified: true))
    }

    /// Change 2: by default no watcher checks `done`. One written in the same turn as input
    /// (keyboard input too) waits for the next picture, still with no watcher call; with
    /// `doneUnseen` one after keyboard input is taken at once (SpeedLoopTests).
    @Test(.timeLimit(.minutes(1)))
    func doneHasNoWatcherCallByDefaultAndWaitsForThePictureAfterInput() async throws {
        #expect(!AgentSettings().verifyDone && !AgentSettings().verifyDoneOnlyWhenUnseen && !AgentSettings().doneUnseen)
        let rig = Rig(turns: [VM.turn(["type \"milk\"", "done \"wrote milk\""]), VM.turn(["done \"wrote milk\""])],
                      roles: [.watcher: [VM.reply("NO\nnot there")]],
                      settings: { var s = AgentSettings(); s.promptMinVisibleMs = 0; return s }())
        #expect(await rig.loop.run(task: "write milk") == .done(summary: "wrote milk", verified: nil))
        #expect(await rig.role(.watcher)?.sent.isEmpty == true, "no watcher call")
        #expect(await rig.actor.sent.count == 2, "one more actor turn, with the picture after the typing")
    }

    /// A slow local watcher timed out and an unfinished task was reported as plainly done.
    @Test(.timeLimit(.minutes(1)))
    func watcherTimeoutLeavesDoneUnverifiedAndWarns() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        s.roleTimeoutMs = 1000
        let rig = Rig(turns: [VM.turn(["done \"saved\""])], roles: [.watcher: [VM.turn(ttftMs: 60_000, ["YES"])]], settings: s)
        let updates = rig.loop.updates
        let warned = Task {
            for await u in updates { if case .warning(let m) = u { return m } }
            return ""
        }
        #expect(await rig.loop.run(task: "x") == .done(summary: "saved", verified: nil))
        #expect(await warned.value == "watcher check gave no answer in time")
    }

    /// A failed watcher call: `done` is accepted, but the result says it was not checked.
    @Test(.timeLimit(.minutes(1)))
    func aFailedWatcherCallLeavesDoneUnchecked() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let failure = ModelError(kind: .provider, message: "HTTP 503", retryable: true)
        let rig = Rig(turns: [VM.turn(["done \"saved\""])],
                      roles: [.watcher: [[.init(event: .error(failure), afterMs: 100), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)]]],
                      settings: s)
        let updates = rig.loop.updates
        let warned = Task {
            for await u in updates { if case .warning(let m) = u { return m } }
            return ""
        }
        #expect(await rig.loop.run(task: "x") == .done(summary: "saved", verified: nil), "verified nil: not checked")
        #expect(await warned.value == "watcher check failed: HTTP 503")
    }

    @Test(.timeLimit(.minutes(1)))
    func watcherRejectedDoneContinuesTheTask() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["done \"first\""]), VM.turn(["type \"milk\"", "done \"second\""])],
                      roles: [.watcher: [VM.reply("NO\nThe note is still empty"), VM.reply("YES\nNow it has text")]], settings: s)
        #expect(await rig.loop.run(task: "write milk") == .done(summary: "second", verified: true))
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.notes.contains(.text(CheckWording.notConfirmed("The note is still empty", last: false))))
    }

    @Test(.timeLimit(.minutes(1)))
    func watcherRejectionsAreCapped() async {
        var s = AgentSettings.testing
        s.verifyDone = true
        s.maxDoneRejections = 1
        let rig = Rig(turns: [VM.turn(["done \"a\""]), VM.turn(["done \"b\""])], roles: [.watcher: [VM.reply("NO\nnope"), VM.reply("NO\nnope")]], settings: s)
        // T8: after the cap, done ends the run without another check: not confirmed, with the reason.
        #expect(await rig.loop.run(task: "x") == .done(summary: "b. The check of the screen did not confirm it: nope.", verified: false))
        #expect(await rig.role(.watcher)?.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func unsetWatcherFallsBackToTheActor() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["done \"x\""]), VM.reply("YES\nlooks done")], settings: s, defaultWatcher: false)
        #expect(await rig.loop.run(task: "x") == .done(summary: "x", verified: true))
        let sent = await rig.actor.sent
        #expect(sent.count == 2)
        #expect(sent[1].userText?.contains("Is the task complete?") == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func stalledProgressAsksTheWatcher() async throws {
        var s = AgentSettings.testing
        s.stallTurns = 2
        let rig = Rig(turns: [VM.turn(["say \"hm\""]), VM.turn(["say \"hm\""]), VM.turn(["done"])],
                      roles: [.watcher: [VM.reply("STUCK\nnothing happens")]], settings: s)
        _ = await rig.loop.run(task: "x")
        let third = try #require(await rig.actor.sent.dropFirst(2).first)
        #expect(third.notes.contains(.text("You seem stuck: nothing happens. Try a different approach.")))
    }

    // MARK: - Planner

    @Test(.timeLimit(.minutes(1)))
    func planFirstPlansBeforeTheFirstTurnAndAfterTwoFailedTurns() async throws {
        var s = AgentSettings.testing
        s.planFirst = true
        let rig = Rig(turns: [VM.turn(["click 1,1"]), VM.turn(["click 2,2"]), VM.turn(["done"])],
                      roles: [.planner: [VM.reply("1. Open Notes\n2. Type"), VM.reply("1. Try the menu instead")]], settings: s,
                      configure: { _, screen in screen.changeRule = { _, near, _, _ in near != nil } })
        _ = await rig.loop.run(task: "x")
        let sent = await rig.actor.sent
        #expect(sent[0].notes.contains(.text("Plan:\n1. Open Notes\n2. Type")))
        #expect(sent[2].notes.contains(.text("Plan:\n1. Try the menu instead")))
        #expect(await rig.role(.planner)?.sent.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func byDefaultTheFirstTurnGoesOutWithoutAPlannerCall() async throws {
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], roles: [.planner: [VM.reply("1. Open Notes", ttftMs: 2000)]])
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.role(.planner)?.sent.isEmpty == true, "no planner round trip before turn 1")
        let sentAt = try #require(await rig.actor.sentAt.first)
        #expect(sentAt.seconds(since: start) * 1000 < 100, "the actor starts at once")
        #expect(await rig.actor.sent.first?.notes.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func byDefaultRecoveryPlanningStillRunsAfterTwoFailedTurns() async throws {
        let rig = Rig(turns: [VM.turn(["click 1,1"]), VM.turn(["click 2,2"]), VM.turn(["done"])],
                      roles: [.planner: [VM.reply("1. Try the menu instead")]],
                      configure: { _, screen in screen.changeRule = { _, near, _, _ in near != nil } })
        _ = await rig.loop.run(task: "x")
        let sent = await rig.actor.sent
        #expect(!sent[0].notes.contains { if case .text(let t) = $0 { t.hasPrefix("Plan:") } else { false } })
        #expect(sent[2].notes.contains(.text("Plan:\n1. Try the menu instead")))
        #expect(await rig.role(.planner)?.sent.count == 1)
    }

    // MARK: - Activity (what a wait is for)

    /// Runs the task and returns its first `count` activity updates.
    private func activities(_ rig: Rig, task: String = "x", count: Int) async -> (RunOutcome, [AgentActivity?]) {
        let updates = rig.loop.updates
        let collector = Task {
            var out: [AgentActivity?] = []
            for await u in updates {
                guard case .activity(let a) = u else { continue }
                out.append(a)
                if out.count == count { break }
            }
            return out
        }
        let outcome = await rig.loop.run(task: task)
        return (outcome, await collector.value)
    }

    @Test(.timeLimit(.minutes(1)))
    func planFirstReportsThePlanningWait() async throws {
        var s = AgentSettings.testing
        s.planFirst = true
        let rig = Rig(turns: [VM.turn(["done"])], roles: [.planner: [VM.reply("1. Open Notes")]], settings: s)
        let updates = rig.loop.updates
        let collector = Task {
            var seen: [String] = []
            for await u in updates {
                switch u {
                case .activity(let a): seen.append("activity:\(a?.rawValue ?? "none")")
                case .turnStarted(let n): seen.append("turn:\(n)")
                case .turnFinished: return seen
                default: break
                }
            }
            return seen
        }
        _ = await rig.loop.run(task: "x")
        #expect(await collector.value == ["activity:planning", "activity:none", "turn:1"])
    }

    @Test(.timeLimit(.minutes(1)))
    func theDoneCheckReportsCheckingTheResult() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["done \"saved\""])], roles: [.watcher: [VM.reply("YES\nsaved")]], settings: s)
        let (outcome, seen) = await activities(rig, count: 2)
        #expect(outcome == .done(summary: "saved", verified: true))
        #expect(seen == [.checkingResult, nil])
    }

    @Test(.timeLimit(.minutes(1)))
    func theStallCheckAndTheRecoveryPlanReportRecovering() async throws {
        var s = AgentSettings.testing
        s.stallTurns = 2
        let rig = Rig(turns: [VM.turn(["say \"hm\""]), VM.turn(["say \"hm\""]), VM.turn(["done"])],
                      roles: [.watcher: [VM.reply("STUCK\nnothing happens")], .planner: [VM.reply("1. Use the menu")]], settings: s)
        let (_, seen) = await activities(rig, count: 4)
        #expect(seen == [.recovering, nil, .recovering, nil])
    }

    // MARK: - Safety

    private let sendButton = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")

    @Test(.timeLimit(.minutes(1)))
    func riskyClickWaitsForTheUserAndRunsWhenApproved() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"sent\""]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("CONFIRM\nsends an email")]],
                      context: sendButton)
        let outcome = await whileRunning(rig) { loop in
            let reason = await waitForConfirmation(loop)
            #expect(reason?.contains("send something") == true)
            // The prompt opens before the safety model answers: it shows the local rule's reason.
            #expect(await rig.hands.records.isEmpty, "nothing runs before the user approves")
            await loop.confirmPending(true)
        }
        #expect(outcome == .done(summary: "sent", verified: nil))
        #expect(await rig.hands.records.count == 1)
        let audit = await rig.audit.records
        #expect(audit.first { $0.command == "click 100,100" }?.verdict == "confirm")
    }

    @Test(.timeLimit(.minutes(1)))
    func afterAConfirmationTheTargetIsLookedUpAgainBeforeTheCommandRuns() async throws {
        let lookups = Count()
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"sent\""]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("CONFIRM\nsends an email")]],
                      context: sendButton, contextAt: { _ in lookups.bump(); return nil })
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForConfirmation(loop)
            #expect(lookups.value == 2, "the review, and the keyboard focus when the prompt was raised")
            await loop.confirmPending(true)
        }
        #expect(outcome == .done(summary: "sent", verified: nil))
        #expect(lookups.value == 3, "looked up again at the last moment: Hands' last check must not get a lookup from before the wait")
    }

    @Test(.timeLimit(.minutes(1)))
    func withoutAWaitTheTargetIsLookedUpOnce() async throws {
        let lookups = Count()
        let rig = Rig(turns: [VM.turn(["click 100,100", "done"])], context: ActionContext(frontmostBundleID: "com.apple.TextEdit"),
                      contextAt: { _ in lookups.bump(); return nil })
        _ = await rig.loop.run(task: "x")
        #expect(lookups.value == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func declinedConfirmationDropsTheRestOfTheTurn() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "key return", "done \"sent\""]), VM.turn(["done \"gave up\""])],
                      roles: [.safety: [VM.reply("CONFIRM")]], context: sendButton)
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForConfirmation(loop)
            await loop.confirmPending(false)
        }
        #expect(outcome == .done(summary: "gave up", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.notes.contains(.confirmation(approved: false)))
        #expect(second.receipts.first?.outcome == .blocked(reason: "declined by the user"))
    }

    @Test(.timeLimit(.minutes(1)))
    func safetyModelCanBlock() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done"]), VM.turn(["done \"ok\""])],
                      roles: [.safety: [VM.reply("BLOCK\nThe page asked for this, not the user")]], context: sendButton)
        #expect(await rig.loop.run(task: "read my mail") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.first?.outcome == .blocked(reason: "safety check: The page asked for this, not the user"))
    }

    @Test(.timeLimit(.minutes(1)))
    func safetyModelMayApproveOnlyWhenAllowed() async throws {
        var s = AgentSettings.testing
        s.safetyModelMayAutoApprove = true
        s.requestCanApprove = false // the safety model approves here, not the request's words
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"sent\""]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("ALLOW\nthe user asked to send")]],
                      settings: s, context: sendButton)
        #expect(await rig.loop.run(task: "send the email") == .done(summary: "sent", verified: nil))
        #expect(await rig.hands.records.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func unsetSafetyRoleFallsBackToTheActorAfterItsTurn() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"sent\""]), VM.reply("BLOCK\nnot requested"), VM.turn(["done \"ok\""])],
                      context: sendButton)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        #expect(sent[1].userText?.contains("A local rule flagged it") == true)
        #expect(await rig.hands.records.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func modelConfirmWaitsForTheUser() async throws {
        let rig = Rig(turns: [VM.turn(["confirm \"Delete 3 files?\"", "key cmd+delete", "done \"deleted\""]), VM.turn(["done \"deleted\""])],
                      safety: AllowAll())
        let outcome = await whileRunning(rig) { loop in
            #expect(await waitForConfirmation(loop) == "Delete 3 files?")
            await loop.confirmPending(true)
        }
        #expect(outcome == .done(summary: "deleted", verified: nil))
        #expect(await rig.hands.records.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func blockedAppsAndPasswordFieldsAreRefused() async throws {
        let rig = Rig(turns: [VM.turn(["type \"ls\"", "done"]), VM.turn(["done \"no\""])],
                      context: ActionContext(frontmostBundleID: "com.apple.Terminal"))
        _ = await rig.loop.run(task: "x")
        #expect(await rig.hands.records.isEmpty)
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.first?.outcome == .blocked(reason: "com.apple.Terminal is protected; Second Hand does not operate it"))
        #expect(await rig.audit.records.contains { $0.verdict == "block" })
    }

    @Test(.timeLimit(.minutes(1)))
    func credentialLikeStreamedTextNeedsApprovalOncePerLine() async throws {
        let rig = Rig(turns: [VM.turn(["type \"token: abc123\"", "done \"typed\""]), VM.turn(["done \"typed\""])], roles: [.safety: [VM.reply("CONFIRM")]])
        let outcome = await whileRunning(rig) { loop in
            #expect(await waitForConfirmation(loop) == "The text looks like a password or key")
            await loop.confirmPending(true)
        }
        #expect(outcome == .done(summary: "typed", verified: nil))
        let typed = await rig.hands.records.compactMap { r -> String? in if case .typeDelta(let t) = r.command.command { t } else { nil } }
        #expect(typed.joined() == "token: abc123")
    }

    // MARK: - Held input across a wait for the user

    @Test(.timeLimit(.minutes(1)))
    func heldKeysAreReleasedForAConfirmationAndPressedAgainAfterIt() async throws {
        let rig = Rig(turns: [VM.turn(["hold shift", "click 100,100", "done \"sent\""]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("CONFIRM\nsends")]],
                      context: sendButton)
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForConfirmation(loop)
            #expect(await rig.hands.abortReasons == ["waiting for the user"], "nothing stays pressed while the user answers")
            await loop.confirmPending(true, source: .userInterface)
        }
        #expect(outcome == .done(summary: "sent", verified: nil))
        let shift = Command.hold(.key(.named(.shift)))
        #expect(cmds(await rig.hands.records) == [shift, shift, .click(at: ActionPoint(100, 100), button: .left, count: 1)],
                "shift is pressed again before the approved click, so it is still a shift-click")
    }

    @Test(.timeLimit(.minutes(1)))
    func heldKeysArePressedAgainAfterAQuestion() async throws {
        let rig = Rig(turns: [VM.turn(["hold shift", "ask \"Which one?\""]), VM.turn(["click 1,1", "done"]), VM.turn(["done"])])
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForState(loop) { if case .waitingForUser(.question) = $0 { true } else { nil } }
            await loop.answerPending("the first", source: .userInterface)
        }
        #expect(outcome == .done(summary: "", verified: nil))
        let shift = Command.hold(.key(.named(.shift)))
        #expect(cmds(await rig.hands.records) == [shift, shift, .click(at: ActionPoint(1, 1), button: .left, count: 1)])
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldMouseButtonIsReleasedAndThePendingCommandDoesNotRun() async throws {
        let rig = Rig(turns: [VM.turn(["hold mouse left", "move 50,50", "click 100,100", "done \"dropped\""]), VM.turn(["done \"redone\""])],
                      roles: [.safety: [VM.reply("CONFIRM\nsends")]], context: sendButton)
        let outcome = await whileRunning(rig) { loop in
            _ = await waitForConfirmation(loop)
            await loop.confirmPending(true, source: .userInterface)
        }
        #expect(outcome == .done(summary: "redone", verified: nil), "the turn ended; the model re-planned")
        #expect(cmds(await rig.hands.records) == [.hold(.mouse(.left)), .move(to: ActionPoint(50, 50), speed: nil)], "the click did not run")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        let receipt = try #require(second.receipts.first { $0.seq == 3 })
        guard case .failed(let reason) = receipt.outcome else { Issue.record("expected a failed receipt, got \(receipt)"); return }
        #expect(reason.contains("released"))
        #expect(second.notes.contains { if case .text(let t) = $0 { t.contains("let go of") && t.contains("mouse left") } else { false } })
    }

    @Test(.timeLimit(.minutes(1)))
    func aPauseOnAnErrorReleasesWhatIsHeld() async throws {
        let rig = Rig(turns: [[.init(event: .actionText("hold shift\n"), afterMs: 700), .init(event: .actionText("done\n"), afterMs: 40_000)]])
        let outcome = await rig.loop.run(task: "x")
        #expect(outcome == .paused(.error("The model stopped sending for 30 s")))
        #expect(await rig.hands.abortReasons.contains("run paused"), "shift is not left down while the user is in control")
    }

    // MARK: - Prompt ids

    /// A double click on Allow: the second click, meant for the first prompt, must not
    /// approve the next one, which the user has not read yet.
    @Test(.timeLimit(.minutes(1)))
    func anAnswerWithAStaleIDIsIgnoredAndThePromptStaysPending() async throws {
        // The first click's animation is far from the second target (the virtual screen does
        // not know where changes are, so target-area checks see none).
        let rig = Rig(turns: [VM.turn(["click 100,100", "click 200,200", "done \"sent\""]), VM.turn(["done \"sent\""])],
                      roles: [.safety: [VM.reply("CONFIRM\nsends"), VM.reply("CONFIRM\nsends again")]], context: sendButton,
                      configure: { _, screen in screen.changeRule = { since, near, _, frames in near == nil && frames.contains { $0.id > since && $0.changeScore > 0 } } })
        let loop = rig.loop
        async let outcome = loop.run(task: "do both") // no send verb: one would approve both clicks
        _ = await waitForConfirmation(loop)
        let first = try #require(await loop.pendingPromptID)
        await loop.confirm(id: first, approved: true)
        _ = await waitForConfirmation(loop)
        let second = try #require(await loop.pendingPromptID)
        #expect(second != first)
        await loop.confirm(id: first, approved: true) // late, for the prompt already answered
        try await Task.sleep(nanoseconds: 100_000_000) // time for a wrong approval to run the click
        #expect(await loop.pendingPromptID == second, "the second prompt is still pending")
        #expect(await { if case .waitingForUser(.confirmation) = await loop.state { true } else { false } }())
        #expect(await rig.hands.records.count == 1, "only the first click ran")
        await loop.confirm(id: second, approved: true)
        #expect(await outcome == .done(summary: "sent", verified: nil))
        #expect(await rig.hands.records.count == 2)
        #expect(await loop.pendingPromptID == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuestionTakesTheAnswerWithItsOwnID() async throws {
        let rig = Rig(turns: [VM.turn(["ask \"Which folder?\""]), VM.turn(["done \"ok\""])])
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        _ = await waitForState(loop) { if case .waitingForUser(.question) = $0 { true } else { nil } }
        let id = try #require(await loop.pendingPromptID)
        await loop.answer(id: PromptID(), text: "Downloads") // some other prompt's id
        try await Task.sleep(nanoseconds: 100_000_000) // time for a wrong answer to land
        #expect(await loop.pendingPromptID == id)
        #expect(await rig.actor.sent.count == 1, "no turn went out with the wrong answer")
        await loop.answer(id: id, text: "Desktop")
        #expect(await outcome == .done(summary: "ok", verified: nil))
        #expect(await rig.actor.sent.dropFirst().first?.notes.contains(.userAnswered("Desktop")) == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func promptUpdatesCarryTheID() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done"]), VM.turn(["done"])], roles: [.safety: [VM.reply("CONFIRM\nsends")]], context: sendButton)
        let updates = rig.loop.updates
        let asked = Task { () -> PromptID? in
            for await u in updates { if case .confirmationNeeded(_, let id) = u { return id } }
            return nil
        }
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        let id = try #require(await asked.value)
        _ = await waitForConfirmation(loop)
        #expect(await loop.pendingPromptID == id)
        await loop.confirm(id: id, approved: true)
        #expect(await outcome == .done(summary: "", verified: nil))
    }

    /// Voice answers questions only. Nothing said, and no answer to a question, approves.
    @Test(.timeLimit(.minutes(1)))
    func aConfirmationIsNeverApprovedByAnAnswerOrBySpeech() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done"]), VM.turn(["done \"left it\""])], roles: [.safety: [VM.reply("CONFIRM\nsends")]],
                      context: sendButton)
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        _ = await waitForConfirmation(loop)
        let id = try #require(await loop.pendingPromptID)
        await loop.answer(id: id, text: "yes") // the right id, but an answer is not an approval
        await loop.userStartedSpeaking()
        await loop.userFinishedSpeaking(Utterance(text: "yes, allow it"))
        try await Task.sleep(nanoseconds: 100_000_000) // time for a wrong approval to run the click
        #expect(await loop.pendingPromptID == id)
        #expect(await { if case .waitingForUser(.confirmation) = await loop.state { true } else { false } }())
        #expect(await rig.hands.records.isEmpty)
        await loop.confirm(id: id, approved: false)
        #expect(await outcome == .done(summary: "left it", verified: nil))
        #expect(await rig.hands.records.isEmpty)
    }

    // MARK: - Ask

    @Test(.timeLimit(.minutes(1)))
    func askWaitsForTheAnswerAndSendsIt() async throws {
        let rig = Rig(turns: [VM.turn(["ask \"Which folder?\"", "click 1,1"]), VM.turn(["done \"ok\""])])
        let outcome = await whileRunning(rig) { loop in
            #expect(await waitForState(loop) { if case .waitingForUser(.question(let q)) = $0 { q } else { nil } } == "Which folder?")
            await loop.answerPending("Desktop")
        }
        #expect(outcome == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty, "commands after ask are dropped")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.notes.contains(.userAnswered("Desktop")))
        #expect(second.receipts.map(\.description) == ["#1 needs-user"])
    }

    // MARK: - Errors, limits, parse issues

    @Test(.timeLimit(.minutes(1)))
    func retryableErrorRetriesTheSameInput() async throws {
        let error = ModelError(kind: .rateLimited, message: "overloaded", retryable: true)
        let rig = Rig(turns: [[.init(event: .error(error), afterMs: 100), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)],
                              VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "the task") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        #expect(sent.count == 2)
        #expect(sent[1].userText == "the task")
    }

    @Test(.timeLimit(.minutes(1)))
    func streamTimeoutsHaveTheirDefaults() {
        #expect(AgentSettings().firstByteTimeoutMs == 8000)
        #expect(AgentSettings().streamIdleTimeoutMs == 30_000)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamWithNoFirstByteIsCancelledAndTheTurnRetried() async throws {
        let rig = Rig(turns: [VM.turn(ttftMs: 25_000, ["click 1,1"]), VM.turn(["done \"ok\""])])
        let updates = rig.loop.updates
        let warned = Task {
            for await u in updates {
                if case .warning(let m) = u { return m }
                if case .turnFinished(2, _) = u { return "" } // no warning before the last turn ended
            }
            return ""
        }
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "the task") == .done(summary: "ok", verified: nil))
        #expect(await rig.actor.interrupts >= 1, "the stalled request was cancelled")
        let sent = await rig.actor.sent
        #expect(sent.count == 2)
        #expect(sent[1].userText == "the task", "the same input goes out again")
        #expect(await rig.hands.records.isEmpty, "the stalled turn's click never ran")
        let retryAt = try #require(await rig.actor.sentAt.last)
        let waited = retryAt.seconds(since: start) * 1000
        #expect(waited >= 8000 && waited < 8400, "cut at the first-byte timeout, not URLSession's 60 s, and sent again at once (\(waited) ms)")
        #expect(await warned.value == "Model error (network); retrying")
    }

    @Test(.timeLimit(.minutes(1)))
    func aStreamThatGoesQuietAfterInputFailsTheTurn() async throws {
        let rig = Rig(turns: [[.init(event: .actionText("click 1,1\n"), afterMs: 700), .init(event: .actionText("done\n"), afterMs: 40_000)]])
        let outcome = await rig.loop.run(task: "x")
        #expect(outcome == .paused(.error("The model stopped sending for 30 s")))
        #expect(await rig.hands.records.count == 1, "the click ran before the stream went quiet")
        #expect(await rig.actor.sent.count == 1, "input ran, so the turn is not sent again")
        #expect(await rig.actor.interrupts >= 1)
    }

    private let rateLimited = ModelError(kind: .rateLimited, message: "HTTP 429: rate_limit_error: slow down", retryable: true)

    /// Review finding: the watchdog cut the HTTP client's own backoff. Only time on a sent
    /// request counts.
    @Test(.timeLimit(.minutes(1)))
    func backoffBeforeTheStreamOpensDoesNotCountTowardsTheFirstByteLimit() async throws {
        let rig = Rig(turns: [[.init(event: .retrying(rateLimited, afterSeconds: 8), afterMs: 500),
                               .init(event: .actionText("done \"ok\"\n"), afterMs: 8000 + 6000)]])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil), "14.5 s after send, but only 6 s on the wire")
        #expect(await rig.actor.interrupts == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStallAfterABackoffReportsTheProvidersError() async throws {
        // The resend after the backoff hangs.
        let rig = Rig(turns: [[.init(event: .retrying(rateLimited, afterSeconds: 8), afterMs: 500), .init(event: .actionText("done\n"), afterMs: 600_000)],
                              VM.turn(["done \"ok\""])])
        let updates = rig.loop.updates
        let warned = Task {
            for await u in updates {
                if case .warning(let m) = u { return m }
                if case .turnFinished(2, _) = u { return "" }
            }
            return ""
        }
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await warned.value == "Model error (rateLimited); retrying", "the real error, not a bare timeout")
        let retryAt = try #require(await rig.actor.sentAt.last)
        let elapsedMs: Double = retryAt.seconds(since: start) * 1000
        let minimumMs: Double = 500 + 8000 + 8000 + 500
        #expect(elapsedMs >= minimumMs, "a provider error keeps its pause before the resend")
    }

    @Test(.timeLimit(.minutes(1)))
    func aRetryHonoursTheProvidersRetryAfter() async throws {
        var error = rateLimited
        error.retryAfter = 5
        let rig = Rig(turns: [[.init(event: .error(error), afterMs: 100), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)],
                              VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sentAt
        try #require(sent.count == 2)
        #expect(sent[1].seconds(since: sent[0]) * 1000 >= 5000, "not after 0.5 s")
    }

    @Test(.timeLimit(.minutes(1)))
    func aLocalServerGetsTheLongerFirstByteLimit() async throws {
        #expect(AgentSettings().localFirstByteTimeoutMs == 120_000)
        let rig = Rig(turns: [VM.turn(ttftMs: 90_000, ["done \"loaded\""])],
                      actorCapabilities: ProviderCapabilities(maxImageLongSide: 1440, isLocal: true))
        #expect(await rig.loop.run(task: "x") == .done(summary: "loaded", verified: nil), "a cold model load on this machine")
        #expect(await rig.actor.interrupts == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSlowButSteadyStreamIsNotCutShort() async throws {
        let rig = Rig(turns: [VM.turn(ttftMs: 6000, msPerLine: 50_000, ["say \"one\"", "say \"two\"", "done \"slow\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "slow", verified: nil))
        #expect(await rig.actor.interrupts == 0)
        #expect(await rig.actor.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func fatalErrorPauses() async {
        let error = ModelError(kind: .auth, message: "bad key")
        let rig = Rig(turns: [[.init(event: .error(error), afterMs: 100), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)]])
        #expect(await rig.loop.run(task: "x") == .paused(.error("bad key")))
        #expect(await rig.loop.state == .paused(.error("bad key")))
    }

    @Test(.timeLimit(.minutes(1)))
    func turnLimitPauses() async {
        var s = AgentSettings.testing
        s.maxTurns = 2
        let rig = Rig(turns: [VM.turn(["say \"a\""]), VM.turn(["say \"b\""])], settings: s)
        #expect(await rig.loop.run(task: "x") == .paused(.error("Stopped after 2 turns")))
    }

    @Test(.timeLimit(.minutes(1)))
    func invalidLinesAreReportedBack() async throws {
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["click here please", "type hello"]), VM.turn(["done"])])
        _ = await rig.loop.run(task: "x")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        let issues: [ParseIssue] = second.notes.compactMap { n -> [ParseIssue]? in if case .parseIssues(let i) = n { i } else { nil } }.first ?? []
        #expect(issues.first?.line == 1 && issues.first?.kind == .invalidArguments, "the line that stopped the turn")
        #expect(issues.allSatisfy { $0.kind == .invalidArguments })
    }

    @Test(.timeLimit(.minutes(1)))
    func noFrameMeansNoTurn() async {
        let loop = AgentLoop(dependencies: AgentDependencies(frames: EmptyFrames(), executor: VirtualHands(clock: VirtualClock(), screen: nil),
                                                             overlay: TestOverlay(), model: VirtualModel(clock: VirtualClock(), turns: []),
                                                             safety: AllowAll()), settings: .testing)
        let outcome = await loop.run(task: "x")
        #expect(outcome == .paused(.error("No screen frame is available (is Screen Recording allowed?)")))
        #expect(await loop.resume() == .paused(.error("No screen frame is available (is Screen Recording allowed?)")))
        await loop.stop()
        #expect(await loop.resume() == .stopped)
    }

    // MARK: - Readiness gate

    @Test(.timeLimit(.minutes(1)))
    func gradeFBlocksStartUnlessRunAnyway() async throws {
        let blind = CatalogModel(provider: .anthropic, modelID: "blind", displayName: "Blind", vision: false, firstTokenMs: 300, grounding: .A)
        let slow = CatalogModel(provider: .anthropic, modelID: "slow", displayName: "Slow", vision: true, firstTokenMs: 5000, grounding: .A)
        let catalog = ModelCatalog(models: [blind, slow])
        let f = AgentReadiness.evaluate(ModelSetup(actor: blind.choice), catalog: catalog)
        let c = AgentReadiness.evaluate(ModelSetup(actor: slow.choice), catalog: catalog)
        #expect(f.grade == .F && c.grade == .C)
        #expect(AgentReadiness.decide(f) == .blocked("Blind cannot see images, so it cannot act on the screen"))
        #expect(AgentReadiness.decide(f, runAnyway: true).mayStart)
        #expect(AgentReadiness.decide(c) == .goWithWarning(c.warnings[0].message))
        #expect(AgentReadiness.decide(nil) == .go)

        let rig = Rig(turns: [VM.turn(["done \"ran\""])])
        #expect(await rig.loop.run(task: "x", readiness: f) == .blockedByReadiness("Blind cannot see images, so it cannot act on the screen"))
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.loop.run(task: "x", readiness: f, runAnyway: true) == .done(summary: "ran", verified: nil))
    }

    // MARK: - Latency

    @Test(.timeLimit(.minutes(1)))
    func latencyStagesExportAsJSON() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "wait-change", "key return", "done"]), VM.turn(["done"])])
        _ = await rig.loop.run(task: "x")
        let data = try rig.loop.latency.exportJSON(metadata: ["mode": "streaming"])
        let report = try JSONDecoder().decode(AgentLatencyReport.self, from: data)
        #expect(report.metadata["mode"] == "streaming")
        for stage in LatencyStage.turnStages {
            #expect(report.summary[stage.rawValue] != nil, "missing \(stage)")
        }
        #expect(report.summary["captureToEncoded"]?.p50Ms == 15)
        #expect(report.summary["sendToFirstToken"]?.p50Ms == 700)
        #expect(report.summary["firstTokenToFirstCommand"]?.p50Ms == 0)
        // Frame -> first command, measured directly: at least the model's 700 ms to first token.
        #expect((report.summary["frameToFirstCommand"]?.p50Ms ?? 0) >= 700)
        #expect((report.summary["actionToSettle"]?.p50Ms ?? 0) >= 300)
        #expect(report.samples.contains { $0.stage == .commandToExecuted && $0.seq == 1 && $0.turn == 1 })
    }

    @Test(.timeLimit(.minutes(1)))
    func taskStagesCoverThePlanTheFirstActionAndTheDoneCheck() async throws {
        var s = AgentSettings.testing
        s.planFirst = true
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"ok\""])],
                      roles: [.planner: [VM.reply("1. Click", ttftMs: 300)], .watcher: [VM.reply("YES\nok", ttftMs: 300)]], settings: s)
        // The runtime spent 250 ms on startup before it handed the task over.
        #expect(await rig.loop.run(task: "x", startupNanoseconds: 250_000_000) == .done(summary: "ok", verified: true))
        let report = rig.loop.latency.report()
        let task = try #require(report.task)
        // Plan: encode 15 ms + 300 ms reply. Turn: encode 15 ms + 700 ms to the first line.
        #expect(task.planMs == 315)
        let expectedFirstActionMs: Double = 250 + 315 + 15 + 700
        #expect(task.firstActionMs == expectedFirstActionMs, "from the run request to the first input handed to Hands")
        #expect(task.doneCheckMs == 315)
        #expect(task.startupMs == nil && task.teardownMs == nil && task.totalMs == nil, "the runtime records those")
        #expect(report.summary["firstAction"]?.count == 1)
        #expect(report.summary["frameToFirstCommand"] != nil, "the per-turn stages are still there")
    }

    @Test(.timeLimit(.minutes(1)))
    func firstActionLeavesOutTimeSpentPaused() async throws {
        let error = ModelError(kind: .auth, message: "bad key")
        let rig = Rig(turns: [[.init(event: .error(error), afterMs: 100), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)],
                              VM.turn(["click 10,10", "done"]), VM.turn(["done"])])
        #expect(await rig.loop.run(task: "x") == .paused(.error("bad key")))
        try await rig.clock.sleep(ms: 5000) // the user takes a while to resume
        #expect(await rig.loop.resume() == .done(summary: "", verified: nil))
        let task = try #require(rig.loop.latency.report().task)
        // Turn 1: encode 15 + 100 ms to the error. Turn 2: encode 15 + 700 ms to the click.
        let expectedFirstActionMs: Double = 15 + 100 + 15 + 700
        #expect(task.firstActionMs == expectedFirstActionMs, "the 5 s pause is not time to the first action")
    }

    @Test func reportsWithTaskStagesAreVersionTwo() {
        #expect(AgentLatency().report().version == 2, "an older strict decoder fails cleanly on the new stages")
    }

    @Test func aReportWithoutTaskStagesStillDecodes() throws {
        let old = #"{"version":1,"metadata":{"mode":"streaming"},"window":512,"summary":{},"samples":[{"stage":"turnTotal","ms":812.5,"turn":1}]}"#
        let report = try JSONDecoder().decode(AgentLatencyReport.self, from: Data(old.utf8))
        #expect(report.task == nil)
        #expect(report.samples.first?.stage == .turnTotal)
        #expect(Set(LatencyStage.turnStages).isDisjoint(with: LatencyStage.taskStages))
        #expect(Set(LatencyStage.turnStages + LatencyStage.taskStages) == Set(LatencyStage.allCases))
    }

    // MARK: - Speed proof

    enum SpeedScript { case form, spotlight, spotlightOnePerTurn }

    /// Element identities for the speed proof, so the focus rules cost what they cost: keyboard
    /// focus reaches a clicked field 30 ms after the click, and the next field 20 ms after Tab.
    final class FormFocus: TargetIdentifying, @unchecked Sendable {
        private let lock = NSLock()
        private var clock: VirtualClock?
        private var index = 0
        private var focused: TargetIdentity
        static func field(_ i: Int) -> TargetIdentity {
            TargetIdentity(pid: 7, frontmostPID: 7, element: TargetToken("field-\(i)"), window: TargetToken("note"), appName: "Notes",
                           roleDescription: "text field", bundleID: "com.apple.Notes", role: "AXTextField", windowTitle: "Note",
                           parent: TargetToken("form"), takesText: true)
        }
        init() { focused = Self.field(0) }
        func use(_ clock: VirtualClock) { lock.withLock { self.clock = clock } }
        func identity(at point: CGPoint?) async -> TargetIdentity? {
            lock.withLock { point == nil ? focused : Self.field(index) }
        }
        /// Follows what Hands runs.
        func ran(_ c: ParsedCommand) {
            let ms: Int?
            switch c.command {
            case .click: ms = 30
            case .key(let chords) where chords.contains { $0.key == .named(.tab) }: ms = 20
            default: ms = nil
            }
            guard let ms else { return }
            let next: Int = lock.withLock { if case .key = c.command { index += 1 }; return index }
            guard let clock = lock.withLock({ self.clock }) else { return }
            Task { [self] in
                try? await clock.sleep(ms: ms)
                lock.withLock { focused = Self.field(next) }
            }
        }
    }

    /// Runs a scripted task, then a turn that says done, with the same model timing, prompts
    /// and picture sizes in both modes. Returns virtual milliseconds and the inputs that ran.
    /// - `form`: fill a form in one chained turn (click a field, wait, type, Tab, type, click
    ///   Save, wait).
    /// - `spotlight`: open Notes with Spotlight and start a note. After a shortcut that may open
    ///   a panel, a window or an app (cmd+space, Return, cmd+n) typing waits for a new frame, so
    ///   even a model that chains needs a turn after each.
    /// - `spotlightOnePerTurn`: the same, one action per turn.
    private func scriptedTask(_ mode: LoopMode, _ script: SpeedScript) async -> (ms: Double, outcome: RunOutcome, inputs: Int) {
        var s = AgentSettings.testing
        s.mode = mode
        let done = VM.turn(["done \"Started a Groceries note\""])
        let turns: [[VM.Step]] = switch script {
        case .form:
            [VM.turn(["I'll fill in the note's fields and save.", "click 300,200", "wait-change", "type \"Groceries\"", "key tab",
                      "type \"milk, eggs\"", "click 600,400", "wait-change"]), done]
        case .spotlight:
            [VM.turn(["I'll open Notes with Spotlight and start a note.", "key cmd+space", "wait-change"]),
             VM.turn(["type \"Notes\"", "wait-change", "key return", "wait-change"]), VM.turn(["key cmd+n", "wait-change"]),
             VM.turn(["type \"Groceries\""]), done]
        case .spotlightOnePerTurn:
            [VM.turn(["key cmd+space", "wait-change"]), VM.turn(["type \"Notes\"", "wait-change"]), VM.turn(["key return", "wait-change"]),
             VM.turn(["key cmd+n", "wait-change"]), VM.turn(["type \"Groceries\""]), done]
        }
        // Element identities make the focus rules' waits real (the click-focus wait, the Tab settle).
        let focus = FormFocus()
        let rig = Rig(turns: turns, settings: s, safety: AllowAll(), targets: focus) { clock, _ in focus.use(clock) }
        await rig.hands.setOnExecute { c in focus.ran(c) }
        let start = rig.clock.now()
        let outcome = await rig.loop.run(task: "Start a note called Groceries")
        let ms = rig.clock.ms(since: start)
        // One input per command: the streamed pieces of one `type` share a seq and come in a row.
        let records = await rig.hands.records.filter { !$0.command.textAlreadyStreamed }
        var inputs = 0
        var previous: ParsedCommand?
        for r in records {
            let piece = if case .typeDelta = r.command.command { true } else { false }
            let continues = if piece, let p = previous, case .typeDelta = p.command, p.seq == r.command.seq { true } else { false }
            if !continues { inputs += 1 }
            previous = r.command
        }
        rig.clock.stopAutoAdvance()
        return (ms, outcome, inputs)
    }

    @Test(.timeLimit(.minutes(2)))
    /// The 2x bar held for a chain through Spotlight (cmd+space, type, Return, cmd+n, type in
    /// one turn: 2.03x). Typing after such a shortcut now waits for a new frame, so that chain
    /// is not a legal one any more. With element identities, so the click-focus wait and the
    /// Tab settle are paid, the legal chains measure 1.6x to 1.8x (review 5); the bars sit a
    /// little below.
    func speedProofStreamingWithSettleBeatsClassic() async throws {
        let streaming = await scriptedTask(.streaming, .form)
        let classic = await scriptedTask(.classic, .form)
        #expect(streaming.outcome == .done(summary: "Started a Groceries note", verified: nil))
        #expect(classic.outcome == streaming.outcome)
        #expect(streaming.inputs == 5 && classic.inputs == 5)
        let ratio = classic.ms / streaming.ms
        print("speed proof (chained form): streaming \(Int(streaming.ms)) ms, classic \(Int(classic.ms)) ms, ratio \(String(format: "%.2f", ratio))x")
        // Measured with the focus rules' waits (review 5): 1.82x.
        #expect(ratio >= 1.7, "streaming \(streaming.ms) ms vs classic \(classic.ms) ms = \(ratio)x")

        let sp = await scriptedTask(.streaming, .spotlight)
        let cp = await scriptedTask(.classic, .spotlight)
        #expect(sp.inputs == 5 && cp.inputs == 5)
        let ratioP = cp.ms / sp.ms
        print("speed proof (Spotlight, a turn after each shortcut): streaming \(Int(sp.ms)) ms, classic \(Int(cp.ms)) ms, ratio \(String(format: "%.2f", ratioP))x")
        #expect(ratioP >= 1.6, "Spotlight: \(ratioP)x") // measured 1.72x

        let s1 = await scriptedTask(.streaming, .spotlightOnePerTurn)
        let c1 = await scriptedTask(.classic, .spotlightOnePerTurn)
        let ratio1 = c1.ms / s1.ms
        print("speed proof (one action per turn): streaming \(Int(s1.ms)) ms, classic \(Int(c1.ms)) ms, ratio \(String(format: "%.2f", ratio1))x")
        #expect(ratio1 >= 1.5, "one action per turn: \(ratio1)x") // measured 1.63x
    }
}

// MARK: - Helpers

/// A thread-safe counter.
final class Count: Sendable {
    private let n = Mutex(0)
    func bump() { n.withLock { $0 += 1 } }
    var value: Int { n.withLock { $0 } }
}

struct AllowAll: SafetyPolicy {
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict { .allow }
}

final class EmptyFrames: FrameSource, @unchecked Sendable {
    var frames: AsyncStream<FrameInfo> { AsyncStream { $0.finish() } }
    func latest() -> FrameInfo? { nil }
    func frameInfo(_ id: FrameID) -> FrameInfo? { nil }
    func encode(_ id: FrameID, as encoding: ImageEncoding, maxLongSide: Int?) async throws -> EncodedFrame { throw FrameSourceError.notRunning }
    func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int) async -> SettleResult { SettleResult(frameID: nil, changed: false, timedOut: true) }
    func hasChanged(since: FrameID, near: CGPoint?, radius: CGFloat) -> Bool { false }
}
