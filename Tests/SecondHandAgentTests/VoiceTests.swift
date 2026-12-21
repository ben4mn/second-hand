import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandAgent

// Voice in the agent loop, on virtual time: barge-in (the user talks over the agent) and
// speculative planning (a plan starts on a stable draft before the user finishes).

private func waitForState<T>(_ loop: AgentLoop, _ match: (AgentState) -> T?) async -> T? {
    for await state in loop.stateChanges {
        if let m = match(state) { return m }
    }
    return nil
}

private func waitForListening(_ loop: AgentLoop) async -> Bool {
    await waitForState(loop) { $0 == .waitingForUser(.speech) ? true : nil } ?? false
}

private func cmds(_ r: [VirtualHands.Record]) -> [Command] { r.map(\.command.command) }

private let noiseNote = TurnNote.text(AgentLoop.noiseNote)

// MARK: - State machine

@Test func speakingTransitions() {
    #expect(AgentState.thinking.next(on: .userSpeaking) == .waitingForUser(.speech))
    #expect(AgentState.acting.next(on: .userSpeaking) == .waitingForUser(.speech))
    #expect(AgentState.idle.next(on: .userSpeaking) == nil)
    #expect(AgentState.waitingForUser(.question("?")).next(on: .userSpeaking) == nil, "a question is answered, not barged in on")
    #expect(AgentState.waitingForUser(.confirmation("send")).next(on: .userSpeaking) == nil)
    #expect(AgentState.paused(.userInterrupt(.mouse)).next(on: .userSpeaking) == nil)
    let listening = AgentState.waitingForUser(.speech)
    #expect(listening.next(on: .userMessage("use the blue one")) == .thinking)
    #expect(listening.next(on: .resume) == .thinking, "noise: carry on")
    #expect(listening.next(on: .stop) == .idle)
    #expect(listening.next(on: .userInterrupted(.doubleEscape)) == .paused(.userInterrupt(.doubleEscape)))
    #expect(listening.next(on: .userInterrupted(.mouse)) == nil)
    #expect(AgentState.waitingForUser(.question("?")).next(on: .resume) == nil)
}

@Test func taskTextIsComparedWithoutCaseSpacingOrTrailingPunctuation() {
    #expect(AgentLoop.normalizedTask("  Open   TextEdit and type HELLO!! ") == "open textedit and type hello")
    #expect(AgentLoop.normalizedTask("open textedit and type hello") == AgentLoop.normalizedTask("Open TextEdit and type hello."))
    #expect(AgentLoop.normalizedTask("What is 2+2?") == "what is 2+2")
    #expect(AgentLoop.normalizedTask("Dr. Smith's notes") == "dr. smith's notes", "only trailing punctuation goes")
    #expect(AgentLoop.normalizedTask(" .?! ").isEmpty)
}

// MARK: - Barge-in

@Suite(.serialized)
struct BargeInTests {
    @Test(.timeLimit(.minutes(1)))
    func speechWhileActingDropsQueuedInputAndContinuesWithTheTranscript() async throws {
        // Lines 400 ms apart, so the model is surely still streaming when the user starts to talk
        // (at 100 ms apart a busy machine could let the turn finish first).
        let rig = Rig(turns: [VM.turn(msPerLine: 400, ["click 10,10", "click 20,20", "key return", "done \"first\""]), VM.turn(["done \"blue\""])])
        await rig.hands.setOnExecute { [loop = rig.loop] c in if c.seq == 1 { await loop.userStartedSpeaking() } }
        let loop = rig.loop
        async let outcome = loop.run(task: "click the button")
        #expect(await waitForListening(loop))
        // The state says "listening" a moment before the loop has cut the model's turn.
        #expect(await eventually { await rig.actor.interrupts >= 1 }, "the model's turn was cut")
        #expect(await rig.hands.abortReasons.contains("user input"), "input released, as for a real takeover")
        #expect(await rig.actor.sent.count == 1, "no new turn while the user talks")
        await loop.userFinishedSpeaking(Utterance(text: "click the blue one instead"))
        #expect(await outcome == .done(summary: "blue", verified: nil))
        #expect(cmds(await rig.hands.records) == [.click(at: ActionPoint(10, 10), button: .left, count: 1)], "queued commands were dropped")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.userText == "click the blue one instead")
        #expect(second.notes.contains(.userInterrupted(.voice)))
    }

    @Test(.timeLimit(.minutes(1)))
    func speechWhileThinkingKeepsTheFirstCommandFromRunning() async throws {
        let rig = Rig(turns: [VM.turn(ttftMs: 5000, ["click 10,10", "done"]), VM.turn(["done \"mail\""])])
        let loop = rig.loop
        async let outcome = loop.run(task: "open notes")
        #expect(await eventually { await rig.actor.sent.count == 1 }, "the first turn is out")
        await loop.userStartedSpeaking()
        #expect(await loop.state == .waitingForUser(.speech))
        await loop.userFinishedSpeaking(Utterance(text: "open mail instead"))
        #expect(await outcome == .done(summary: "mail", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent.dropFirst().first?.userText == "open mail instead")
    }

    @Test(.timeLimit(.minutes(1)))
    func speechBeforeTheFirstTurnIsSentKeepsTheTask() async throws {
        let rig = Rig(turns: [VM.turn(["done \"both\""])], configure: { _, screen in screen.encodeMs = 2000 })
        let loop = rig.loop
        async let outcome = loop.run(task: "open notes")
        _ = await waitForState(loop) { $0 == .thinking ? true : nil }
        await loop.userStartedSpeaking() // while the first frame is still encoding
        await loop.userFinishedSpeaking(Utterance(text: "and make a list"))
        #expect(await outcome == .done(summary: "both", verified: nil))
        let first = try #require(await rig.actor.sent.first)
        #expect(first.userText == "open notes\nand make a list", "the unsent task is not lost")
        #expect(await rig.actor.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func sayingStopEndsTheRun() async {
        let rig = Rig(turns: [VM.turn(["click 10,10", "click 20,20", "done"]), VM.turn(["done"])])
        await rig.hands.setOnExecute { [loop = rig.loop] c in
            if c.seq == 1 {
                await loop.userStartedSpeaking()
                await loop.userFinishedSpeaking(Utterance(text: "Stop.", isStopCommand: true))
            }
        }
        #expect(await rig.loop.run(task: "x") == .stopped)
        #expect(await rig.loop.state == .idle)
        #expect(await rig.actor.sent.count == 1)
        #expect(await rig.hands.records.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func noiseResumesTheTask() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "click 20,20", "done"]), VM.turn(["done \"resumed\""])])
        await rig.hands.setOnExecute { [loop = rig.loop] c in
            if c.seq == 1 {
                await loop.userStartedSpeaking()
                await loop.userFinishedSpeaking(Utterance(text: ""))
            }
        }
        #expect(await rig.loop.run(task: "x") == .done(summary: "resumed", verified: nil))
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.userText == nil)
        #expect(second.notes.contains(.userInterrupted(.voice)))
        #expect(second.notes.contains(noiseNote))
    }

    @Test(.timeLimit(.minutes(1)))
    func speechBetweenTurnsHoldsTheNextTurn() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"saved\""])])
        rig.screen.onEncode = { [loop = rig.loop] n in if n == 2 { await loop.userStartedSpeaking() } }
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        #expect(await waitForListening(loop))
        #expect(await rig.actor.sent.count == 1, "the next turn waits for the utterance")
        await loop.userFinishedSpeaking(Utterance(text: "also save it"))
        #expect(await outcome == .done(summary: "saved", verified: nil))
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.userText == "also save it")
        #expect(second.receipts.map(\.description) == ["#1 ok"], "the receipts of the turn before are kept")
    }

    @Test(.timeLimit(.minutes(1)))
    func anUtteranceThatNeverEndsResumesAfterTheLimit() async throws {
        var s = AgentSettings.testing
        s.maxSpeechWaitMs = 2000
        let rig = Rig(turns: [VM.turn(["click 10,10", "click 20,20"]), VM.turn(["done \"on\""])], settings: s)
        await rig.hands.setOnExecute { [loop = rig.loop] c in if c.seq == 1 { await loop.userStartedSpeaking() } }
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "x") == .done(summary: "on", verified: nil))
        #expect(rig.clock.ms(since: start) >= 2000)
        #expect(await rig.actor.sent.dropFirst().first?.notes.contains(noiseNote) == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func stopWhileListeningStops() async {
        let rig = Rig(turns: [VM.turn(["click 10,10", "click 20,20"])])
        await rig.hands.setOnExecute { [loop = rig.loop] c in if c.seq == 1 { await loop.userStartedSpeaking() } }
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        #expect(await waitForListening(loop))
        await loop.stop()
        #expect(await outcome == .stopped)
        #expect(await loop.state == .idle)
    }

    @Test(.timeLimit(.minutes(1)))
    func anUtteranceWithoutAStartStillBargesIn() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "click 20,20", "done"]), VM.turn(["done \"ok\""])])
        await rig.hands.setOnExecute { [loop = rig.loop] c in
            if c.seq == 1 { await loop.userFinishedSpeaking(Utterance(text: "use the left one")) }
        }
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 1)
        #expect(await rig.actor.sent.dropFirst().first?.userText == "use the left one")
    }

    @Test(.timeLimit(.minutes(1)))
    func speechAsTheTaskEndsContinuesIt() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        // The user speaks while the watcher checks `done`: their words continue the task.
        let rig = Rig(turns: [VM.turn(["done \"typed\""]), VM.turn(["done \"saved too\""])],
                      roles: [.watcher: [VM.reply("YES\nit is typed"), VM.reply("YES\nsaved")]], settings: s)
        rig.screen.onEncode = { [loop = rig.loop] n in
            if n == 2 {
                await loop.userStartedSpeaking()
                await loop.userFinishedSpeaking(Utterance(text: "and save it"))
            }
        }
        #expect(await rig.loop.run(task: "type hello") == .done(summary: "saved too", verified: true))
        #expect(await rig.actor.sent.dropFirst().first?.userText == "and save it")
    }

    @Test(.timeLimit(.minutes(1)))
    func speechIsIgnoredWhenNoTaskRuns() async {
        let rig = Rig(turns: [])
        await rig.loop.userStartedSpeaking()
        await rig.loop.userFinishedSpeaking(Utterance(text: "open notes"))
        #expect(await rig.loop.state == .idle)
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.hands.abortReasons.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuestionIsNotBargedInOn() async {
        let rig = Rig(turns: [VM.turn(["ask \"Which folder?\""]), VM.turn(["done \"ok\""])])
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        _ = await waitForState(loop) { if case .waitingForUser(.question) = $0 { true } else { nil } }
        await loop.userStartedSpeaking()
        #expect(await loop.state == .waitingForUser(.question("Which folder?")))
        await loop.answerPending("Desktop")
        #expect(await outcome == .done(summary: "ok", verified: nil))
    }
}

// MARK: - Speculative planning

@Suite(.serialized)
struct SpeculativePlanningTests {
    @Test(.timeLimit(.minutes(1)))
    func aStableDraftStartsThePlanAndTheRunReusesIt() async throws {
        let rig = Rig(turns: [VM.turn(["done \"typed\""])], roles: [.planner: [VM.reply("1. Open TextEdit\n2. Type hello", ttftMs: 1500)]])
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open TextEdit and type hello")
        #expect(await eventually { await planner.finishedAt.count == 1 }, "the plan is made while the user is still talking")
        // The reply reaches the loop a moment after the planner ends its turn; a run started in
        // between would rightly not wait for it (it was the source of a rare failure here).
        #expect(await eventually { await rig.loop.isPlanReady })
        #expect(await planner.sent.first?.userText == "Task: open TextEdit and type hello\nWrite the plan.")
        #expect(await planner.sent.first?.frames.count == 1)
        // Nothing touches the screen before the utterance is committed.
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.loop.state == .idle)

        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "Open TextEdit and type hello.") == .done(summary: "typed", verified: nil))
        #expect(await planner.sent.count == 1, "not planned again")
        let first = try #require(await rig.actor.sent.first)
        #expect(first.notes.contains(.text("Plan:\n1. Open TextEdit\n2. Type hello")))
        let sentAt = try #require(await rig.actor.sentAt.first)
        #expect(sentAt.seconds(since: start) * 1000 < 200, "the first turn goes out without a planner round trip")
    }

    @Test(.timeLimit(.minutes(1)))
    func withPlanFirstARunThatStartsWhileThePlanIsInFlightWaitsForIt() async throws {
        let rig = Rig(turns: [VM.turn(["done"])], roles: [.planner: [VM.reply("1. Open Notes", ttftMs: 1500)]], settings: .testingPlanFirst)
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open notes")
        #expect(await eventually { await planner.sent.count == 1 })
        _ = await rig.loop.run(task: "Open notes")
        #expect(await planner.sent.count == 1)
        #expect(await rig.actor.sent.first?.notes.contains(.text("Plan:\n1. Open Notes")) == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func byDefaultAPlanStillInFlightIsNotWaitedFor() async throws {
        let rig = Rig(turns: [VM.turn(["done"])], roles: [.planner: [VM.reply("1. Open Notes", ttftMs: 1500)]])
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open notes")
        #expect(await eventually { await planner.sent.count == 1 })
        let start = rig.clock.now()
        _ = await rig.loop.run(task: "Open notes")
        let sentAt = try #require(await rig.actor.sentAt.first)
        #expect(sentAt.seconds(since: start) * 1000 < 100, "the first turn does not wait for the plan")
        #expect(await rig.actor.sent.first?.notes.isEmpty == true)
        #expect(await planner.interrupts >= 1, "the unfinished planner call is dropped")
        #expect(await planner.sent.count == 1, "and not asked again")
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewerDraftCancelsTheOlderPlan() async throws {
        let rig = Rig(turns: [VM.turn(["done"])], roles: [.planner: [VM.reply("PLAN A", ttftMs: 5000), VM.reply("PLAN B", ttftMs: 300)]],
                      settings: .testingPlanFirst)
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open notes")
        #expect(await eventually { await planner.sent.count == 1 })
        await rig.loop.prepare(draft: "open notes and type milk")
        #expect(await planner.interrupts >= 1, "the older call is interrupted")
        _ = await rig.loop.run(task: "Open notes and type milk.")
        let notes = try #require(await rig.actor.sent.first?.notes)
        #expect(notes.contains(.text("Plan:\nPLAN B")))
        #expect(!notes.contains(.text("Plan:\nPLAN A")))
        #expect(await planner.sent.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func withPlanFirstADifferentTaskIsPlannedAfresh() async throws {
        let rig = Rig(turns: [VM.turn(["done"])], roles: [.planner: [VM.reply("PLAN A"), VM.reply("PLAN B")]], settings: .testingPlanFirst)
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open notes")
        #expect(await eventually { await planner.finishedAt.count == 1 })
        _ = await rig.loop.run(task: "open mail")
        #expect(await planner.sent.count == 2)
        #expect(await planner.sent.last?.userText?.hasPrefix("Task: open mail") == true)
        let notes = try #require(await rig.actor.sent.first?.notes)
        #expect(notes.contains(.text("Plan:\nPLAN B")) && !notes.contains(.text("Plan:\nPLAN A")))
    }

    @Test(.timeLimit(.minutes(1)))
    func byDefaultADifferentTaskIsNotPlanned() async throws {
        let rig = Rig(turns: [VM.turn(["done"])], roles: [.planner: [VM.reply("PLAN A"), VM.reply("PLAN B")]])
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open notes")
        #expect(await eventually { await planner.finishedAt.count == 1 })
        _ = await rig.loop.run(task: "open mail")
        #expect(await planner.sent.count == 1, "only the speculative call")
        #expect(await rig.actor.sent.first?.notes.isEmpty == true, "a plan for another task is never used")
    }

    @Test(.timeLimit(.minutes(1)))
    func theSameDraftIsPlannedOnce() async throws {
        let rig = Rig(turns: [], roles: [.planner: [VM.reply("1. Open Notes"), VM.reply("again")]])
        let planner = try #require(rig.role(.planner))
        await rig.loop.prepare(draft: "open notes")
        await rig.loop.prepare(draft: "Open notes.")
        #expect(await eventually { await planner.finishedAt.count == 1 })
        #expect(await planner.sent.count == 1)
        #expect(await planner.interrupts == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func withoutAPlannerPrepareDoesNothing() async {
        let rig = Rig(turns: [])
        await rig.loop.prepare(draft: "open notes and type milk")
        #expect(await !rig.loop.hasSpeculation)
        #expect(await rig.actor.sent.isEmpty, "never falls back to the actor")
    }

    @Test(.timeLimit(.minutes(1)))
    func planningTurnedOffMeansNoSpeculation() async throws {
        var s = AgentSettings.testing
        s.planning = .never
        let rig = Rig(turns: [], roles: [.planner: [VM.reply("1. x")]], settings: s)
        await rig.loop.prepare(draft: "open notes and type milk")
        #expect(await !rig.loop.hasSpeculation)
        #expect(await rig.role(.planner)?.sent.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func noSpeculationWhileATaskRuns() async throws {
        let rig = Rig(turns: [VM.turn(ttftMs: 5000, ["done"])], roles: [.planner: [VM.reply("1. a"), VM.reply("1. b")]], settings: .testingPlanFirst)
        let loop = rig.loop
        async let outcome = loop.run(task: "x")
        _ = await waitForState(loop) { $0 == .thinking ? true : nil }
        await loop.prepare(draft: "something else entirely")
        #expect(await !loop.hasSpeculation)
        _ = await outcome
        #expect(await rig.role(.planner)?.sent.count == 1, "only the task's own plan")
    }
}
