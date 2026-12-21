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
