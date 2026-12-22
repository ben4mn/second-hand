import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandSafety
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

private let teardownOrder = ["releaseInput", "hideOverlay", "stopCapture", "closeAudit"]

// MARK: - Lifecycle

@Test(.timeLimit(.minutes(3)))
func fullLifecycleRunsTheTaskAndTearsDown() async throws {
    // The `done` after the click waits for the next picture: the second turn says it.
    let env = FakeEnvironment(turns: [[.action("click 100,100\n"), .action("key cmd+s\n"), .action("done \"saved\"\n")], [.action("done \"saved\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)

    let outcome = await session.run(task: "save the file")
    #expect(outcome == .done(summary: "saved", verified: nil))
    #expect(outcome.exitCode == 0)
    #expect(await rec.waitUntilFinished())

    let executed = try #require(await env.recording?.commands.map(\.command))
    #expect(executed == [.click(at: ActionPoint(100, 100), button: .left, count: 1), .key([KeyChord(.cmd, .character("s"))])])
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
    #expect(await env.actor.isClosed)
    #expect(await env.actor.config?.role == .actor)
    #expect(await env.overlay.clearCount >= 1)
    #expect(await env.audit.records.map(\.command).contains("click 100,100"))
    #expect(await session.outcome == outcome)
    #expect(env.makeCount == 1)

    let events = await rec.events
    guard case .readiness(let r, .go) = events.first else { Issue.record("first event is readiness, got \(events.first.map(\.tag) ?? "none")"); return }
    #expect(r.grade == .A)
    #expect(events.last == .finished(outcome))
    #expect(events.contains(.started(task: "save the file")))
    #expect(events.contains { if case .latency(let s) = $0 { !s.isEmpty } else { false } })
}

@Test(.timeLimit(.minutes(3)))
func eventsArriveInOrder() async throws {
    let env = FakeEnvironment(turns: [[.action("click 10,10\n", after: .milliseconds(5)), .action("say \"hi\"\n"), .action("done\n")], [.action("done\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    _ = await session.run(task: "x")
    #expect(await rec.waitUntilFinished())
    let events = await rec.events
    let tags = events.map(\.tag)

    func first(_ tag: String) -> Int { tags.firstIndex(of: tag) ?? -1 }
    #expect(first("readiness") == 0)
    #expect(first("preparing") == 1)
    #expect(first("started") > first("preparing"))
    #expect(first("command") > first("started"))
    let commandIndex = first("command")
    let receiptIndex = events.firstIndex { if case .receipt(let r) = $0 { r.seq == 1 } else { false } } ?? -1
    #expect(receiptIndex > commandIndex, "a command's receipt follows the command")
    #expect(first("teardown") > receiptIndex)
    #expect(tags.last == "finished")
    #expect(tags.filter { $0 == "finished" }.count == 1)
    #expect(first("teardown") == tags.count - 2, "teardown is reported right before finished")

    let states = events.compactMap { if case .state(let s) = $0 { s } else { nil } }
    #expect(states.first == .thinking)
    #expect(states.contains(.acting))
    #expect(states.last == .idle)
}

@Test(.timeLimit(.minutes(3)))
func theDoneCheckIsReportedAsActivity() async throws {
    let watcher = ScriptedModelSession(turns: [[.action("YES\nsaved")]])
    let env = FakeEnvironment(turns: [[.action("done \"saved\"\n")]], roles: [.watcher: watcher])
    var agent = testAgentSettings()
    agent.verifyDone = true
    let session = makeSession(env, agent: agent)
    let rec = EventRecorder(session)
    #expect(await session.run(task: "x") == .done(summary: "saved", verified: true))
    #expect(await rec.waitUntilFinished())
    let activity = await rec.events.compactMap { e -> SessionActivity?? in if case .activity(let a) = e { a } else { nil } }
    #expect(activity == [.checkingResult, nil], "the wait is named while it lasts, then cleared")
    #expect(SessionEvent.activity(.planning).tag == "activity")
    #expect([SessionActivity.planning, .checkingResult, .recovering].map(\.rawValue) == ["planning", "checkingResult", "recovering"])
}

@Test(.timeLimit(.minutes(3)))
func aSessionRunsOnlyOneTask() async {
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    let session = makeSession(env)
    _ = EventRecorder(session)
    _ = await session.run(task: "a")
    #expect(await session.run(task: "b") == .failed("A session runs one task; create a new one"))
}

// MARK: - Stop

@Test(.timeLimit(.minutes(3)))
func stopMidTypeReleasesEverything() async throws {
    let hands = HoldingHands()
    let long = String(repeating: "abcdefghij", count: 40)
    let turn: [ScriptStep] = [.action("hold shift\n")] + ScriptStep.chunked("type \"\(long)\"\n", size: 4, delay: .milliseconds(10))
    let env = FakeEnvironment(turns: [turn], executor: hands)
    let session = makeSession(env)
    let rec = EventRecorder(session)

    async let outcome = session.run(task: "type a lot")
    #expect(await eventually { await hands.typed.count >= 8 }, "typing started")
    #expect(await hands.held.isEmpty == false, "shift is held while typing")
    await session.stop()
    let result = await outcome

    #expect(result == .stopped)
    #expect(result.exitCode == 3)
    #expect(await hands.held.isEmpty, "nothing stays pressed")
    #expect(await hands.abortReasons.contains("stopped"))
    #expect(await hands.releaseAllCount >= 1)
    #expect(await hands.typed.count < long.count, "typing was cut short")
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
    #expect(await env.actor.interruptCount >= 1, "the model stream was interrupted")
    #expect(await env.overlay.clearCount >= 1)
    #expect(await rec.waitUntilFinished())
    #expect(await rec.events.last == .finished(.stopped))
}

@Test(.timeLimit(.minutes(3)))
func doubleEscapeStops() async {
    let hands = HoldingHands()
    let env = FakeEnvironment(turns: [ScriptStep.chunked("type \"\(String(repeating: "x", count: 200))\"\n", size: 2, delay: .milliseconds(10))],
                              executor: hands)
    let session = makeSession(env)
    _ = EventRecorder(session)
    async let outcome = session.run(task: "x")
    #expect(await eventually { await hands.typed.count >= 4 })
    await hands.userTakesOver(.doubleEscape)
    #expect(await outcome == .stopped)
    #expect(await env.log.calls.contains("releaseInput"))
}

@Test(.timeLimit(.minutes(3)))
func stopWhilePreparingNeverStartsTheTask() async {
    let env = FakeEnvironment(turns: [[.action("click 1,1\n"), .action("done\n")]])
    env.makeDelay = .seconds(1)
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "x")
    #expect(await rec.waitFor { $0 == .preparing } != nil)
    await session.stop()
    #expect(await outcome == .stopped)
    #expect(await env.recording?.records.isEmpty == true)
    #expect(await env.actor.sentInputs.isEmpty)
    #expect(await env.log.calls == teardownOrder, "teardown runs even though capture never started")
}

@Test(.timeLimit(.minutes(3)))
func timeoutStopsTheRun() async {
    let env = FakeEnvironment(turns: [[.action("click 1,1\n"), .action("done\n", after: .seconds(600))]])
    let session = makeSession(env)
    _ = EventRecorder(session)
    let start = ContinuousClock.now
    let outcome = await session.run(task: "x", timeout: .milliseconds(200))
    #expect(outcome == .timedOut)
    #expect(outcome.exitCode == 2)
    #expect(ContinuousClock.now - start < .seconds(120))
    #expect(await env.log.calls.contains("releaseInput"))
}

// MARK: - Pause and resume

@Test(.timeLimit(.minutes(3)))
func userInterruptPausesAndResumeContinues() async throws {
    let hands = RecordingExecutor()
    await hands.interrupt(beforeSeq: 2, kind: .mouse)
    let env = FakeEnvironment(turns: [[.action("click 1,1\n"), .action("click 2,2\n"), .action("click 3,3\n")],
                                      [.action("done \"resumed\"\n")]], executor: hands)
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "x")

    let paused = await rec.waitFor { $0.isPaused }
    let diag = "events: \(await rec.tags) cmds: \(await hands.commands.map(\.seq)) records: \(await hands.records.map(\.receipt.outcome)) aborts: \(await hands.abortReasons)"
    #expect(paused == .paused(.userTookOver(.mouse)), "\(diag)")
    #expect(await session.isPaused)
    #expect(await hands.abortReasons.contains("user input"))
    #expect(await env.log.calls == ["startCapture"], "components stay up while paused")

    await hands.clearInterrupt()
    await session.resume()
    #expect(await outcome == .done(summary: "resumed", verified: nil))

    let second = try #require(await env.actor.sentInputs.dropFirst().first)
    #expect(second.notes.contains(.userInterrupted(.mouse)))
    #expect(second.notes.contains { if case .text(let t) = $0 { t.contains("handed control back") } else { false } })
    let tags = await rec.tags
    #expect(tags.firstIndex(of: "paused")! < tags.firstIndex(of: "resumed")!)
    #expect(await hands.commands.map(\.command).contains(.click(at: ActionPoint(3, 3), button: .left, count: 1)) == false,
            "commands after the interrupt were dropped")
}

@Test(.timeLimit(.minutes(3)))
func stopWhilePausedEndsTheRun() async {
    let hands = RecordingExecutor()
    await hands.interrupt(beforeSeq: 1, kind: .keyboard)
    let env = FakeEnvironment(turns: [[.action("click 1,1\n")]], executor: hands)
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "x")
    let paused = await rec.waitFor { $0.isPaused }
    let diag = "events: \(await rec.tags) cmds: \(await hands.commands.map(\.seq)) records: \(await hands.records.map(\.receipt.outcome)) aborts: \(await hands.abortReasons)"
    #expect(paused == .paused(.userTookOver(.keyboard)), "\(diag)")
    await session.stop()
    #expect(await outcome == .stopped)
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
}

/// Stop (or the timeout) right after the loop pauses, before the session reports it.
@Test(.timeLimit(.minutes(3)))
func stopBeforeThePauseIsReportedEndsTheRun() async {
    let hands = RecordingExecutor()
    await hands.interrupt(beforeSeq: 1, kind: .keyboard)
    let env = FakeEnvironment(turns: [[.action("click 1,1\n")]], executor: hands)
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "x")
    #expect(await rec.waitFor { $0 == .state(.paused(.userInterrupt(.keyboard))) } != nil)
    await session.stop()
    #expect(await outcome == .stopped)
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
}

@Test(.timeLimit(.minutes(3)))
func requestedPauseShowsAsPausedNotTakeover() async {
    let hands = HoldingHands()
    let env = FakeEnvironment(turns: [ScriptStep.chunked("type \"\(String(repeating: "y", count: 300))\"\n", size: 3, delay: .milliseconds(10)),
                                      [.action("done \"ok\"\n")]], executor: hands)
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "x")
    #expect(await eventually { await hands.typed.count >= 6 })
    await session.pause()
    #expect(await rec.waitFor { $0.isPaused } == .paused(.requested))
    let typedAtPause = await hands.typed.count
    try? await Task.sleep(for: .milliseconds(80))
    #expect(await hands.typed.count == typedAtPause, "nothing runs while paused")
    await session.resume()
    #expect(await outcome == .done(summary: "ok", verified: nil))
}

@Test(.timeLimit(.minutes(3)))
func endPolicyTurnsTakeoverIntoStoppedAndErrorsIntoFailed() async {
    let hands = RecordingExecutor()
    await hands.interrupt(beforeSeq: 1)
    let env = FakeEnvironment(turns: [[.action("click 1,1\n")]], executor: hands)
    let s1 = makeSession(env, policy: .end)
    _ = EventRecorder(s1)
    #expect(await s1.run(task: "x") == .stopped)

    // A turn limit pauses the loop with an error; the CLI policy reports it as failed.
    let env2 = FakeEnvironment(turns: [[.action("click 1,1\n")], [.action("click 2,2\n")]])
    let s2 = makeSession(env2, policy: .end, agent: testAgentSettings(maxTurns: 1))
    _ = EventRecorder(s2)
    let outcome = await s2.run(task: "x")
    #expect(outcome == .failed("Stopped after 1 turns"))
    #expect(outcome.exitCode == 1)
}

// MARK: - Prompt ids

/// The calls an app made before prompts had ids. They still answer whatever is pending.
/// (Called through a protocol so the tests of the deprecated calls build without warnings.)
private protocol LegacyAnswers {
    func confirm(_ approved: Bool) async
    func answer(_ text: String) async
}
extension Session: LegacyAnswers {}

@Test(.timeLimit(.minutes(3)))
func aStaleConfirmationIDIsIgnoredAndTheNewPromptStaysPending() async throws {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends")], [.action("CONFIRM\nsends again")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n"), .action("click 6,6\n"), .action("done \"sent\"\n")], [.action("done \"sent\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "email Pat twice")
    let first = try #require(await rec.waitFor { $0.promptRequest != nil }?.promptRequest)
    await session.confirm(id: first.id, approved: true)
    let second = try #require(await rec.waitFor { ($0.promptRequest?.id).map { $0 != first.id } ?? false }?.promptRequest)
    #expect(await eventually { await session.agentState == .waitingForUser(.confirmation(second.prompt.text)) })
    await session.confirm(id: first.id, approved: true) // the double click on Allow, late
    try await Task.sleep(for: .milliseconds(50))
    #expect(await session.agentState == .waitingForUser(.confirmation(second.prompt.text)), "still waiting for an answer to the second prompt")
    #expect(await env.recording?.records.count == 1, "the second click waits for its own answer")
    await session.confirm(id: second.id, approved: true)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(await env.recording?.records.count == 2)
}

@Test(.timeLimit(.minutes(3)))
func voiceCanNeverApproveAConfirmation() async throws {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n")], [.action("done \"left it\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "email Pat")
    let request = try #require(await rec.waitFor { $0.promptRequest != nil }?.promptRequest)
    let voice: any VoiceTarget = session
    await voice.userStartedSpeaking()
    await voice.userFinishedSpeaking(Utterance(text: "yes, allow it"))
    await voice.answer("yes")
    try await Task.sleep(for: .milliseconds(50))
    #expect(await session.agentState == .waitingForUser(.confirmation(request.prompt.text)))
    #expect(await env.recording?.records.isEmpty == true)
    await session.confirm(id: request.id, approved: false)
    #expect(await outcome == .done(summary: "left it", verified: nil))
    #expect(await env.recording?.records.isEmpty == true)
}

/// The app still answers typed questions with `answer(_:)`, which voice uses too. An answer
/// that is the utterance voice just reported is spoken; any other came from the HUD.
@Test(.timeLimit(.minutes(3)))
func anIdlessAnswerIsSpokenOnlyIfItIsTheUtteranceJustReported() async throws {
    let env = FakeEnvironment(turns: [[.action("ask \"Which file?\"\n")], [.action("done \"opened\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "open it")
    #expect(await rec.waitFor { $0.promptRequest != nil } != nil)
    #expect(await session.idlessAnswerSource("notes.txt") == .userInterface, "typed in the HUD")
    await session.noteVoice(.utteranceEnded(Utterance(text: "notes.txt")))
    #expect(await session.idlessAnswerSource("other.txt") == .userInterface, "not what was said")
    await session.noteVoice(.utteranceEnded(Utterance(text: "notes.txt")))
    #expect(await session.idlessAnswerSource(" notes.txt ") == .voice)
    let legacy: any LegacyAnswers = session
    await legacy.answer("notes.txt")
    #expect(await outcome == .done(summary: "opened", verified: nil))
}

@Test(.timeLimit(.minutes(3)))
func theCallsWithoutAnIDStillAnswerWhateverIsPending() async throws {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n"), .action("ask \"Which file?\"\n")], [.action("done \"ok\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let legacy: any LegacyAnswers = session
    async let outcome = session.run(task: "x")
    #expect(await rec.waitFor { if case .prompt(.confirm) = $0 { true } else { false } } != nil)
    await legacy.confirm(true)
    #expect(await rec.waitFor { $0 == .prompt(.question("Which file?")) } != nil)
    await legacy.answer("notes.txt")
    #expect(await outcome == .done(summary: "ok", verified: nil))
    #expect(await env.recording?.records.count == 1)
}

// MARK: - Confirm gates and questions

@Test(.timeLimit(.minutes(3)))
func confirmGateApproveRunsTheCommand() async throws {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends an email")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n"), .action("done \"sent\"\n")], [.action("done \"sent\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "email Pat")
    let prompt = await rec.waitFor { $0.isPrompt }
    guard case .prompt(.confirm(let reason)) = prompt else { Issue.record("expected a confirm prompt, got \(String(describing: prompt))"); return }
    #expect(reason.contains("Send"))
    #expect(await session.agentState == .waitingForUser(.confirmation(reason)))
    #expect(await env.recording?.records.isEmpty == true, "nothing runs before the user answers")
    let request = try #require(await rec.waitFor { $0.promptRequest != nil }?.promptRequest)
    #expect(request.prompt == .confirm(reason), "the id travels with the prompt")
    await session.confirm(id: request.id, approved: true)
    #expect(await outcome == .done(summary: "sent", verified: nil))
    #expect(await env.recording?.commands.map(\.command) == [.click(at: ActionPoint(5, 5), button: .left, count: 1)])
    #expect(await safety.isClosed)
}

@Test(.timeLimit(.minutes(3)))
func confirmGateDenySkipsTheCommandAndTellsTheModel() async throws {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends an email")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n"), .action("key return\n")], [.action("done \"left it\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "email Pat")
    let request = try #require(await rec.waitFor { $0.promptRequest != nil }?.promptRequest)
    await session.confirm(id: request.id, approved: false)
    #expect(await outcome == .done(summary: "left it", verified: nil))
    #expect(await env.recording?.records.isEmpty == true, "the click and the rest of the turn were dropped")
    let second = try #require(await env.actor.sentInputs.dropFirst().first)
    #expect(second.notes.contains(.confirmation(approved: false)) || second.receipts.contains { $0.outcome != .ok })
}

@Test(.timeLimit(.minutes(3)))
func askWaitsForAnAnswer() async throws {
    let env = FakeEnvironment(turns: [[.action("ask \"Which file?\"\n")], [.action("done \"opened\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "open it")
    #expect(await rec.waitFor { $0.isPrompt } == .prompt(.question("Which file?")))
    let request = try #require(await rec.waitFor { $0.promptRequest != nil }?.promptRequest)
    #expect(request.prompt == .question("Which file?"))
    await session.answer(id: request.id, text: "notes.txt")
    #expect(await outcome == .done(summary: "opened", verified: nil))
    let second = try #require(await env.actor.sentInputs.dropFirst().first)
    #expect(second.notes.contains(.userAnswered("notes.txt")))
}

// MARK: - Readiness gate

@Test(.timeLimit(.minutes(3)))
func gradeFBlocksWithoutTouchingAnything() async {
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    let session = makeSession(env, setup: TestCatalog.blindSetup)
    let rec = EventRecorder(session)
    let outcome = await session.run(task: "x")
    guard case .blockedByReadiness(let reason) = outcome else { Issue.record("expected a block, got \(outcome)"); return }
    #expect(reason.contains("cannot see"))
    #expect(outcome.exitCode == 4)
    #expect(env.makeCount == 0, "no capture, input or model was created")
    #expect(await env.log.calls.isEmpty)
    #expect(await rec.waitUntilFinished())
    #expect(await rec.tags == ["readiness", "finished"])
    guard case .readiness(let r, .blocked) = await rec.events.first else { Issue.record("expected a blocked readiness event"); return }
    #expect(r.grade == .F)
    #expect(r.recommendedPresetID == "fast")
}

@Test(.timeLimit(.minutes(3)))
func gradeFRunsWhenOverridden() async {
    let env = FakeEnvironment(turns: [[.action("done \"ok\"\n")]])
    let session = makeSession(env, setup: TestCatalog.blindSetup)
    let rec = EventRecorder(session)
    let outcome = await session.run(task: "x", runAnyway: true)
    #expect(outcome == .done(summary: "ok", verified: nil))
    guard case .readiness(_, .goWithWarning) = await rec.events.first else { Issue.record("expected a warning decision"); return }
}

@Test(.timeLimit(.minutes(3)))
func aMeasuredCheckChangesTheGrade() {
    let measured = ReadinessCheckResult(setup: TestCatalog.fastSetup, actorFirstTokenP50Ms: 3000, frameToFirstCommandP50Ms: 4000,
                                        groundingHits: 3, groundingTargets: 10, basicFailures: [], measuredAt: Date())
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: FakeEnvironment(turns: []),
                          options: SessionOptions(measured: measured))
    let r = session.readiness()
    #expect(r.basis == .measured)
    #expect(r.grade >= .C)
}

// MARK: - Failures and teardown

@Test(.timeLimit(.minutes(3)))
func teardownRunsEveryStepEvenWhenComponentsThrow() async throws {
    let env = FakeEnvironment(turns: [[.action("click 1,1\n"), .action("done \"ok\"\n")], [.action("done \"ok\"\n")]])
    env.failing = ["releaseInput", "hideOverlay", "stopCapture"]
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let outcome = await session.run(task: "x")
    #expect(outcome == .done(summary: "ok", verified: nil), "a teardown problem does not change the outcome")
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
    #expect(await env.actor.isClosed)
    #expect(await rec.waitUntilFinished())
    let issues = await rec.events.compactMap { if case .teardown(let i) = $0 { i } else { nil } }.first
    #expect(issues == ["input: boom", "overlay: boom", "capture: boom"])
}

@Test(.timeLimit(.minutes(3)))
func captureFailureStillTearsDown() async {
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    env.failing = ["startCapture"]
    let session = makeSession(env)
    _ = EventRecorder(session)
    let outcome = await session.run(task: "x")
    #expect(outcome == .failed("Could not start screen capture: boom"))
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
    #expect(await env.actor.sentInputs.isEmpty)
}

@Test(.timeLimit(.minutes(3)))
func modelStartFailureIsReportedAndTornDown() async {
    let env = FakeEnvironment(turns: [])
    env.actorStartError = ModelError(kind: .auth, message: "HTTP 401: invalid key [redacted]")
    let session = makeSession(env)
    _ = EventRecorder(session)
    let outcome = await session.run(task: "x")
    #expect(outcome == .failed("Could not start the actor model (fast-actor): HTTP 401: invalid key [redacted]"))
    #expect(outcome.exitCode == 1)
    // Capture starts alongside the model sessions; the teardown stops it again.
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
}

@Test(.timeLimit(.minutes(3)))
func aModelStartFailureIsReportedBeforeACaptureFailure() async {
    let env = FakeEnvironment(turns: [])
    env.actorStartError = ModelError(kind: .auth, message: "HTTP 401: invalid key [redacted]")
    env.failing = ["startCapture"]
    let session = makeSession(env)
    _ = EventRecorder(session)
    #expect(await session.run(task: "x") == .failed("Could not start the actor model (fast-actor): HTTP 401: invalid key [redacted]"))
}

/// Every model session's start and the capture start wait until all five have begun: that
/// only finishes at once if they run together (one after another, each would wait for
/// the others in vain). No clock involved.
@Test(.timeLimit(.minutes(3)))
func modelSessionsAndCaptureStartTogether() async throws {
    let env = FakeEnvironment(turns: [[.action("done \"ok\"\n")]])
    let barrier = StartBarrier(expected: 5)
    env.beforeCaptureStart = { await barrier.arrive() }
    env.overrides[.actor] = GatedStartSession(env.actor) { await barrier.arrive() }
    for role in [ModelRole.planner, .watcher, .safety] {
        env.overrides[role] = GatedStartSession(ScriptedModelSession(turns: [])) { await barrier.arrive() }
    }
    let session = makeSession(env)
    let rec = EventRecorder(session)
    #expect(await session.warmUp())
    #expect(await barrier.together, "the four model sessions and capture were starting at the same time")
    #expect(await session.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(await rec.waitUntilFinished())
    let tags = await rec.tags
    #expect(Array(tags.prefix(3)) == ["readiness", "preparing", "started"], "the events keep their order")
}

@Test(.timeLimit(.minutes(3)))
func environmentFailureIsReported() async {
    let env = FakeEnvironment(turns: [])
    env.makeError = RuntimeError("Input is not available: Accessibility is not granted")
    let session = makeSession(env)
    let rec = EventRecorder(session)
    #expect(await session.run(task: "x") == .failed("Input is not available: Accessibility is not granted"))
    #expect(await rec.waitUntilFinished())
    #expect(await rec.tags == ["readiness", "preparing", "teardown", "finished"])
}

@Test(.timeLimit(.minutes(3)))
func noFramesFailsWithAPermissionHint() async {
    let env = FakeEnvironment(turns: [[.action("done\n")]], frames: [])
    let session = makeSession(env, firstFrameTimeoutMs: 100)
    _ = EventRecorder(session)
    let outcome = await session.run(task: "x")
    #expect(outcome == .failed("No screen frames arrived. Check the Screen Recording permission."))
    #expect(await env.log.calls == ["startCapture"] + teardownOrder)
}
