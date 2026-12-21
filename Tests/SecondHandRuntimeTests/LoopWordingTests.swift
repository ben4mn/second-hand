import Foundation
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandAgent
@testable import SecondHandRuntime

// The app reads the agent loop's wording to say it in plain words (`LoopWording`).
// These tests read that wording from the loop itself: if the loop's words change, they
// fail, and the pill's plain-word lines do not silently stop.

@Test func theLoopsReceiptWordingIsTheOneThePillReads() {
    #expect(AgentLoop.usedTheMac == .failed(reason: LoopWording.usedTheMacReason))
    #expect(InputExecutor.usedTheMacReason == LoopWording.usedTheMacReason)
    #expect(AgentLoop.Replan.changed.receipt == .failed(reason: LoopWording.screenChangedReason))
    #expect(AgentLoop.Replan.duringPrompt.receipt == .failed(reason: LoopWording.usedTheMacReason))
    #expect(AgentLoop.Replan.afterAnswer.receipt == .failed(reason: LoopWording.usedTheMacReason))
    #expect(LoopWording.lookAgain(AgentLoop.Replan.changed.receipt) == .screenChanged)
    #expect(LoopWording.lookAgain(AgentLoop.usedTheMac) == .usedTheMac)
}

@Test(.timeLimit(.minutes(1)))
func theLoopsRetryWarningIsTheOneThePillReads() async throws {
    let failure = ModelError(kind: .network, message: "socket closed", retryable: true)
    let env = FakeEnvironment(turns: [[ScriptStep(.error(failure)), ScriptStep(.turnFinished(TokenUsage(), .error))],
                                      [.action("done \"ok\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    #expect(await session.run(task: "x") == .done(summary: "ok", verified: nil))
    let warnings = await rec.events.compactMap { e -> String? in if case .warning(let w) = e { w } else { nil } }
    #expect(warnings.contains(where: LoopWording.isRetryWarning), "\(warnings)")
}

@Test(.timeLimit(.minutes(1)))
func theLoopsFailedRoleCallWarningIsTheOneThePillReads() async throws {
    let failure = ModelError(kind: .provider, message: "HTTP 503", retryable: true)
    let watcher = ScriptedModelSession(turns: [[ScriptStep(.error(failure)), ScriptStep(.turnFinished(TokenUsage(), .error))]])
    let env = FakeEnvironment(turns: [[.action("done \"saved\"\n")]], roles: [.watcher: watcher])
    var agent = testAgentSettings()
    agent.verifyDone = true
    let session = makeSession(env, setup: ModelSetup(actor: TestCatalog.fast, watcher: TestCatalog.fast), agent: agent)
    let rec = EventRecorder(session)
    #expect(await session.run(task: "x") == .done(summary: "saved", verified: nil))
    let warnings = await rec.events.compactMap { e -> String? in if case .warning(let w) = e { w } else { nil } }
    let failed = try #require(warnings.compactMap(LoopWording.roleCheckFailure).first, "\(warnings)")
    #expect(failed.role == .watcher && failed.message == "HTTP 503")
}

// MARK: - Focus moved, a target pause, an answer too soon

/// The loop builds the focus receipts in place, so the test pins the loop's own source.
@Test func theLoopsFocusMovedReceiptIsTheOneThePillReads() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let loop = try String(contentsOf: root.appending(path: "Sources/SecondHandAgent/AgentLoop.swift"), encoding: .utf8)
    #expect(loop.contains("why: \"\(LoopWording.focusMovedPrefix)\\(Self.focusLine(now)), which you have not seen\""))
    #expect(loop.contains(".failed(reason: \"\(LoopWording.notRun)\\(why); look at the new frame first\")"))
    #expect(loop.contains(".failed(reason: \"\(LoopWording.notRun)\(LoopWording.droppedBecause)\\(why)\")"))
    // As the loop's own tests see them.
    for reason in ["not run: keyboard focus moved to Spotlight, text field \"Spotlight Search\", which you have not seen; look at the new frame first",
                   "not run: dropped because keyboard focus moved to Chat, text field, which you have not seen"] {
        #expect(LoopWording.lookAgain(.failed(reason: reason)) == .focusMoved, "\(reason)")
    }
    #expect(LookAgainReason.focusMoved.line == "Focus moved, so I looked again.")
    #expect(LoopWording.lookAgain(.failed(reason: "not run: a reason added later")) == nil, "unknown wording shows nothing")
}

@Test func aTargetPauseReadsAsAPauseWithResumeNotAnError() {
    let words = "The target app is not in front. Click it, then Resume."
    #expect(AgentLoop.targetChangedMessage(.app) == words)
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.paused(.targetChanged(words)))
    #expect(h.title == "Paused" && h.pausedError == nil && h.symbol == "pause.circle")
    h.apply(.finished(.stopped))
    #expect(h.result?.kind == .stopped, "stopping from it is not a failure")
}

@Test func anAnswerTooSoonKeepsThePromptOpen() {
    let a = PromptRequest(id: PromptID(), prompt: .confirm("Send it?"))
    var h = HUDState(task: "t")
    h.apply(.promptRequest(a))
    h.noteAnswered()
    #expect(h.answerablePromptID == nil)
    h.reopenPrompt() // the loop said .tooSoon: the prompt stays and waits
    #expect(h.answerablePromptID == a.id)
    var g = ConfirmationGate()
    let t0 = Date(timeIntervalSince1970: 100)
    g.promptShown(a.id, at: t0)
    g.noteAnswered()
    #expect(g.armsAt == nil)
    g.reopen()
    #expect(g.armsAt == t0.addingTimeInterval(ConfirmationGate.armDelay))
}
