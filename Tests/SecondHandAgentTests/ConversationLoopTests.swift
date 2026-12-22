import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// A session that stays open after `done` (`AgentSettings.staysOpenAfterDone`): one run is
// one conversation of one or more requests, on virtual time (docs/agent-loop.md, "A session
// that stays open").

private extension AgentSettings {
    static var open: AgentSettings {
        var s = AgentSettings.testing
        s.staysOpenAfterDone = true
        return s
    }
}

/// The conversation's updates, in order, as short words.
private final class Seen: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ s: String) { items.withLock { $0.append(s) } }
    var all: [String] { items.withLock { $0 } }
}

private func follow(_ loop: AgentLoop) -> (Seen, Task<Void, Never>) {
    let seen = Seen()
    let task = Task {
        for await u in loop.updates {
            switch u {
            case .requestFinished(let s, let v): seen.add("finished:\(s):\(v.map { "\($0)" } ?? "nil")")
            case .waitingForNextRequest: seen.add("waiting")
            case .requestStarted(let n, let t, let source): seen.add("started:\(n):\(t):\(source.rawValue)")
            default: break
            }
        }
    }
    return (seen, task)
}

/// Time stands still from the end of each request (when Hands is let go), so the test can act
/// in the waiting state before the idle limit could pass.
private func freezeAtEachRequestEnd(_ rig: Rig) async {
    await rig.hands.setOnAbort { [clock = rig.clock] reason in if reason == AgentLoop.requestDoneReason { clock.freeze() } }
}

private func waitingForNext(_ loop: AgentLoop) async -> Bool {
    await eventually { await loop.state == .waitingForUser(.nextRequest) }
}

/// A policy that asks before every click.
private struct ConfirmClicks: SafetyPolicy {
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        if case .click = command.command { return .confirm(reason: "Click it?") }
        return .allow
    }
}

@Test func theWaitingStateIsNotActiveAndOnlyARequestOrAStopLeavesIt() {
    let waiting = AgentState.waitingForUser(.nextRequest)
    #expect(!waiting.isActive)
    #expect(AgentState.thinking.next(on: .requestDone) == waiting)
    #expect(AgentState.acting.next(on: .requestDone) == waiting)
    #expect(AgentState.idle.next(on: .requestDone) == nil)
    #expect(waiting.next(on: .userMessage("next")) == .thinking)
    #expect(waiting.next(on: .stop) == .idle)
    for kind in [UserInterrupt.Kind.mouse, .keyboard, .doubleEscape, .voice] {
        #expect(waiting.next(on: .userInterrupted(kind)) == nil, "the loop ends the session itself on a double Escape")
    }
    #expect(waiting.next(on: .userSpeaking) == nil)
}

@Test func endWordsAreWholeUtterancesOnly() {
    for phrase in ["That's all.", "that is all", "All done!", "thats all", "That\u{2019}s all", "  ALL DONE  "] {
        #expect(AgentLoop.endsConversation(Utterance(text: phrase)), "\(phrase)")
    }
    #expect(AgentLoop.endsConversation(Utterance(text: "Stop.", isStopCommand: true)))
    for phrase in ["stop the video", "that's all for the font", "is that all", "done", "all", ""] {
        #expect(!AgentLoop.endsConversation(Utterance(text: phrase)), "\(phrase)")
    }
}

@Suite(.serialized)
struct ConversationLoopTests {
    // MARK: - The next request

    @Test(.timeLimit(.minutes(1)))
    func aTypedRequestAfterDoneGoesToTheSameModelWithANewPicture() async throws {
        let rig = Rig(turns: [VM.turn(["done \"opened\""]), VM.turn(["done \"typed\""])], settings: .open)
        await freezeAtEachRequestEnd(rig)
        let (seen, follower) = follow(rig.loop)
        defer { follower.cancel() }
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        #expect(await rig.loop.submitRequest("now type hello", source: .userInterface))
        rig.screen.changeNow() // the screen after the request arrived
        rig.clock.thaw()
        #expect(await eventually { await rig.actor.sent.count == 2 })
        #expect(await waitingForNext(rig.loop))
        await rig.loop.endConversation()
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "typed", verified: nil), "the last request's result")
        let sent = await rig.actor.sent
        #expect(sent.count == 2)
        #expect(sent[0].userText == "open notes")
        #expect(sent[1].userText == "now type hello")
        #expect(sent[1].notes == [.nextRequest], "the new note, not the talk-over one")
        #expect(sent[1].receipts.isEmpty, "the finished request's receipts are not carried over")
        let before = try #require(sent[0].frames.first?.encoded.frameID), after = try #require(sent[1].frames.first?.encoded.frameID)
        #expect(after > before, "a picture taken after the request arrived")
        #expect(await eventually { seen.all.count >= 5 })
        #expect(seen.all == ["finished:opened:nil", "waiting", "started:2:now type hello:userInterface", "finished:typed:nil", "waiting"])
        #expect(await rig.loop.requestNumber == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func withTheOptionOffDoneEndsTheRunAndNoRequestIsTaken() async {
        let rig = Rig(turns: [VM.turn(["done \"opened\""])])
        #expect(await rig.loop.submitRequest("later", source: .programmatic) == false)
        #expect(await rig.loop.run(task: "open notes") == .done(summary: "opened", verified: nil))
        #expect(await rig.loop.state == .idle)
        #expect(await rig.actor.sent.count == 1)
        #expect(await rig.hands.abortReasons.isEmpty, "Hands is let go at the end of the run as before (the runtime's teardown)")
    }

    @Test(.timeLimit(.minutes(1)))
    func typedRequestsDuringARunAreDeliveredInOrderAfterEachDone() async {
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"one\""]), VM.turn(["done \"two\""]), VM.turn(["done \"three\""])],
                      settings: .open)
        let given = Mutex(false)
        await rig.hands.setOnExecute { [loop = rig.loop] _ in
            guard given.withLock({ let first = !$0; $0 = true; return first }) else { return }
            #expect(await loop.submitRequest("second"))
            #expect(await loop.submitRequest("third"))
        }
        let (seen, follower) = follow(rig.loop)
        defer { follower.cancel() }
        // Nobody gives a fourth request: the idle limit ends the session.
        #expect(await rig.loop.run(task: "first") == .done(summary: "three", verified: nil))
        let sent = await rig.actor.sent
        #expect(sent.map(\.userText) == ["first", nil, "second", "third"])
        #expect(sent[2].notes == [.nextRequest] && sent[3].notes == [.nextRequest])
        #expect(await eventually { seen.all.count >= 6 })
        #expect(seen.all == ["finished:one:nil", "started:2:second:programmatic", "finished:two:nil", "started:3:third:programmatic",
                             "finished:three:nil", "waiting"])
    }

    // MARK: - The idle limit

    @Test(.timeLimit(.minutes(1)))
    func theIdleLimitEndsTheSessionWithTheLastResult() async {
        let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: .open)
        #expect(AgentSettings().nextRequestIdleMs == 120_000)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        let start = rig.clock.now()
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "opened", verified: nil))
        #expect(abs(rig.clock.ms(since: start) - 120_000) < 50, "\(rig.clock.ms(since: start))")
        #expect(await rig.loop.state == .idle)
    }

    @Test(.timeLimit(.minutes(1)))
    func restartingTheIdleClockMovesTheDeadline() async {
        let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: .open)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        let start = rig.clock.now()
        Task { [clock = rig.clock, loop = rig.loop] in
            try? await clock.sleep(ms: 50_000)
            await loop.restartIdleClock()
        }
        #expect(await eventually { rig.clock.debugSleepers.contains { abs($0 - 50_000) < 1 } && rig.clock.debugSleepers.contains { abs($0 - 120_000) < 1 } })
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "opened", verified: nil))
        #expect(abs(rig.clock.ms(since: start) - 170_000) < 50, "\(rig.clock.ms(since: start))")
    }

    @Test(.timeLimit(.minutes(1)))
    func speechHoldsTheIdleClockAndAnEmptyUtteranceStartsItAgain() async {
        var s = AgentSettings.open
        s.maxSpeechWaitMs = 600_000
        let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: s)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        let start = rig.clock.now()
        await rig.loop.userStartedSpeaking()
        #expect(await rig.loop.state == .waitingForUser(.nextRequest), "not a barge-in")
        Task { [clock = rig.clock, loop = rig.loop] in
            try? await clock.sleep(ms: 150_000) // longer than the idle limit
            await loop.userFinishedSpeaking(Utterance(text: "  "))
        }
        #expect(await eventually { rig.clock.debugSleepers.contains { abs($0 - 150_000) < 1 } })
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "opened", verified: nil))
        #expect(abs(rig.clock.ms(since: start) - 270_000) < 50, "held for 150 s, then the full limit: \(rig.clock.ms(since: start))")
        #expect(await rig.actor.sent.count == 1, "nothing to act on")
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnfinishedUtteranceHoldsTheClockOnlyUntilTheSpeechWaitEnds() async {
        var s = AgentSettings.open
        s.maxSpeechWaitMs = 30_000
        let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: s)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        let start = rig.clock.now()
        await rig.loop.userStartedSpeaking()
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "opened", verified: nil))
        #expect(abs(rig.clock.ms(since: start) - 150_000) < 50, "30 s for the utterance, then the full limit: \(rig.clock.ms(since: start))")
    }

    // MARK: - Ending the session

    @Test(.timeLimit(.minutes(1)), arguments: [("That's all.", false), ("that is all", false), ("All done!", false), ("Stop.", true), ("cancel", true)])
    func endWordsInTheWaitingStateEndTheSessionAsDone(phrase: String, stop: Bool) async {
        let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: .open)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        await rig.loop.userStartedSpeaking()
        await rig.loop.userFinishedSpeaking(Utterance(text: phrase, isStopCommand: stop))
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "opened", verified: nil), "\(phrase)")
        #expect(await rig.actor.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func stopAndEndConversationInTheWaitingStateEndAsDone() async {
        for useStop in [true, false] {
            let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: .open)
            await freezeAtEachRequestEnd(rig)
            let run = Task { await rig.loop.run(task: "open notes") }
            #expect(await waitingForNext(rig.loop))
            if useStop { await rig.loop.stop() } else { await rig.loop.endConversation() }
            rig.clock.thaw()
            #expect(await run.value == .done(summary: "opened", verified: nil), "stop: \(useStop)")
            #expect(await rig.loop.submitRequest("too late") == false, "the session is over")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aLongerUtteranceIsARequest() async {
        let rig = Rig(turns: [VM.turn(["done \"opened\""]), VM.turn(["done \"Nothing to do.\""])], settings: .open)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        await rig.loop.userStartedSpeaking()
        await rig.loop.userFinishedSpeaking(Utterance(text: "stop the video"))
        rig.clock.thaw()
        #expect(await eventually { await rig.actor.sent.count == 2 })
        #expect(await waitingForNext(rig.loop))
        await rig.loop.endConversation()
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "Nothing to do.", verified: nil))
        #expect(await rig.actor.sent.last?.userText == "stop the video")
    }

    @Test(.timeLimit(.minutes(1)))
    func endConversationDuringARequestEndsAfterTheQueuedOnes() async {
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"one\""]), VM.turn(["done \"two\""])], settings: .open)
        let given = Mutex(false)
        await rig.hands.setOnExecute { [loop = rig.loop] _ in
            guard given.withLock({ let first = !$0; $0 = true; return first }) else { return }
            #expect(await loop.submitRequest("second"))
            await loop.endConversation()
            #expect(await loop.submitRequest("third") == false, "no request after the end")
        }
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "first") == .done(summary: "two", verified: nil))
        #expect(rig.clock.ms(since: start) < 60_000, "no idle wait after the last one")
        #expect(await rig.actor.sent.map(\.userText) == ["first", nil, "second"])
    }

    // MARK: - The user's input while waiting

    @Test(.timeLimit(.minutes(1)))
    func mouseAndKeysDoNothingWhileWaitingAndDoubleEscapeEnds() async throws {
        let rig = Rig(turns: [VM.turn(["done \"opened\""])], settings: .open)
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        #expect(await rig.hands.abortReasons == [AgentLoop.requestDoneReason], "user input wins is disarmed and held input let go")
        await rig.hands.simulateInterrupt(.mouse)
        await rig.hands.simulateInterrupt(.keyboard)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await rig.loop.state == .waitingForUser(.nextRequest), "no pause, no end")
        await rig.hands.simulateInterrupt(.doubleEscape)
        rig.clock.thaw()
        #expect(await run.value == .done(summary: "opened", verified: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func theNextRequestsFirstCommandArmsUserInputWinsAgain() async {
        let rig = Rig(turns: [VM.turn(["done \"opened\""]), VM.turn(["click 10,10", "done \"clicked\""])], settings: .open)
        await rig.hands.interrupt(atSeq: 1, kind: .mouse) // the user takes over during the click
        await freezeAtEachRequestEnd(rig)
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await waitingForNext(rig.loop))
        #expect(await rig.loop.submitRequest("click it"))
        rig.clock.thaw()
        #expect(await run.value == .paused(.userInterrupt(.mouse)))
    }

    // MARK: - Per-request counters

    @Test(.timeLimit(.minutes(1)))
    func theTurnCapCountsEachRequestOnItsOwn() async {
        var s = AgentSettings.open
        s.maxTurns = 2
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"one\""]),
                              VM.turn(["click 10,10"]), VM.turn(["click 20,20"]), VM.turn(["click 30,30"])], settings: s)
        #expect(await rig.loop.submitRequest("second"), "given before the run starts: it waits for the first done")
        #expect(await rig.loop.run(task: "first") == .paused(.error("Stopped after 2 turns")))
        #expect(await rig.actor.sent.count == 4, "two turns each")
    }

    @Test(.timeLimit(.minutes(1)))
    func resumingWithTheUsersWordsSendsThemAsTheNextUserText() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"first\""]), VM.turn(["done \"mail\""])], settings: .open)
        await rig.hands.interrupt(atSeq: 1, kind: .mouse)
        #expect(await rig.loop.run(task: "open notes") == .paused(.userInterrupt(.mouse)))
        await rig.hands.setOnAbort { [clock = rig.clock] reason in if reason == AgentLoop.requestDoneReason { clock.freeze() } }
        let resumed = Task { await rig.loop.resume(note: "The user handed control back.", userText: "open mail instead") }
        #expect(await waitingForNext(rig.loop))
        await rig.loop.endConversation()
        rig.clock.thaw()
        #expect(await resumed.value == .done(summary: "mail", verified: nil))
        let second = try #require(await rig.actor.sent.last)
        #expect(second.userText == "open mail instead")
        #expect(second.notes.contains(.text("The user handed control back.")))
    }

    // MARK: - What the roles are told

    @Test(.timeLimit(.minutes(1)))
    func theWatcherAndSafetyPromptsNameTheCurrentRequestAndListEarlierOnes() async throws {
        var s = AgentSettings.open
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["done \"opened\""]), VM.turn(["click 10,10"]), VM.turn(["done \"typed\""])],
                      roles: [.safety: [VM.reply("CONFIRM\nit clicks")]], settings: s, safety: ConfirmClicks())
        #expect(await rig.loop.submitRequest("type hello"))
        await rig.loop.endConversation()
        let run = Task { await rig.loop.run(task: "open notes") }
        #expect(await eventually { if case .waitingForUser(.confirmation) = await rig.loop.state { true } else { false } })
        await rig.loop.confirmPending(true)
        #expect(await run.value == .done(summary: "typed", verified: true))
        let watcher = try #require(rig.role(.watcher))
        let checks = await watcher.sent.compactMap(\.userText)
        #expect(checks.count == 2)
        #expect(checks[0].hasPrefix("Task: open notes\nThe assistant says"), "one request: as before, byte for byte")
        #expect(checks[1].hasPrefix("Earlier request (finished): open notes\nTask: type hello\nThe assistant says"), "\(checks[1])")
        let safety = try #require(rig.role(.safety))
        let review = try #require(await safety.sent.first?.userText)
        #expect(review.hasPrefix("Earlier request (finished): open notes\nThe user's task: type hello\n"), "\(review)")
    }

    @Test(.timeLimit(.minutes(1)))
    func talkOverIsFoldedIntoTheTaskTheWatcherReads() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(msPerLine: 400, ["click 10,10", "click 20,20"]), VM.turn(["done \"blue\""])], settings: s)
        await rig.hands.setOnExecute { [loop = rig.loop] c in if c.seq == 1 { await loop.userStartedSpeaking() } }
        let run = Task { await rig.loop.run(task: "click the button") }
        #expect(await eventually { await rig.loop.state == .waitingForUser(.speech) })
        await rig.loop.userFinishedSpeaking(Utterance(text: "the blue one"))
        #expect(await run.value == .done(summary: "blue", verified: true))
        let watcher = try #require(rig.role(.watcher))
        let check = try #require(await watcher.sent.first?.userText)
        #expect(check.hasPrefix("Task: click the button\nThe user added: the blue one\nThe assistant says"), "\(check)")
    }

    // MARK: - The timing log

    @Test(.timeLimit(.minutes(1)))
    func timingLinesCarryTheRequestNumberOnlyWithTheOption() async throws {
        for open in [true, false] {
            let folder = FileManager.default.temporaryDirectory.appending(path: "sh-conv-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            var s: AgentSettings = open ? .open : .testing
            s.timingLogDirectory = folder
            let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"one\""]), VM.turn(["done \"two\""])], settings: s)
            if open {
                #expect(await rig.loop.submitRequest("second"))
                await rig.loop.endConversation()
            }
            _ = await rig.loop.run(task: "first")
            rig.loop.flushTimingLog()
            let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).first)
            let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
            let lines = try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
            if open {
                #expect(lines.map(\.request) == [1, 1, 2])
                #expect(lines.map(\.turn) == [1, 2, 1], "turns count from 1 in each request")
            } else {
                #expect(lines.map(\.request) == [nil, nil])
                #expect(!text.contains("\"request\":"), "the line is as before")
            }
        }
    }
}
