import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// `secondhand run "<task>" --then "<next request>" ...`: one session, several requests in order.

@Test func parsesThenOnceAndSeveralTimes() throws {
    guard case .run(let one) = try CLIParser.parse(["run", "open notes", "--setup", "fast", "--then", "type hello"]) else {
        Issue.record("expected run"); return
    }
    #expect(one.task == "open notes")
    #expect(one.then == ["type hello"])
    #expect(CLIRunner.agentSettings(one).staysOpenAfterDone)
    guard case .run(let several) = try CLIParser.parse(["run", "--then", "a", "first", "--setup", "fast", "--then", "b", "--then", "c"]) else {
        Issue.record("expected run"); return
    }
    #expect(several.task == "first")
    #expect(several.then == ["a", "b", "c"], "in the order given")
    guard case .run(let none) = try CLIParser.parse(["run", "x", "--setup", "fast"]) else { Issue.record("expected run"); return }
    #expect(none.then.isEmpty)
    #expect(!CLIRunner.agentSettings(none).staysOpenAfterDone, "without --then: one task, as before")
    #expect(CLIParser.usage.contains("[--then \"<next request>\" ...]"))
}

@Test(arguments: [
    (["run", "x", "--setup", "fast", "--then"], "--then needs a value"),
    (["run", "x", "--setup", "fast", "--then", "--quiet"], "--then needs a value"),
    (["run", "x", "--setup", "fast", "--then", "  "], "--then needs a request in quotes"),
])
func rejectsAThenWithoutARequest(args: [String], message: String) {
    do {
        _ = try CLIParser.parse(args)
        Issue.record("\(args) should not parse")
    } catch {
        #expect(error.message.contains(message), "\(error.message)")
    }
}

@Test func theLiveConfigurationTellsTheActorTheSessionStaysOpen() {
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { _ in }, print: { _ in })
    #expect(r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, staysOpen: true).staysOpenAfterDone)
    #expect(!r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false).staysOpenAfterDone)
}

private func thenRunner(_ log: Lines, _ out: Lines) -> CLIRunner {
    CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { out.add($0) })
}

@Test(.timeLimit(.minutes(3)))
func thenRunsEachRequestInOrderAndEndsAfterTheLast() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sh-then-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")], [.action("click 3,3\n")], [.action("done \"typed\"\n")]])
    var args = RunArguments(task: "open notes", setup: "fast")
    args.then = ["type hello"]
    args.latencyJSON = dir.appending(path: "lat.json").path
    let log = Lines(), out = Lines()
    let start = ContinuousClock.now
    #expect(await thenRunner(log, out).run(args, environment: env) == 0)
    #expect(ContinuousClock.now - start < .seconds(30), "no idle wait after the last request")
    #expect(out.all == ["Done: typed (not verified)"], "one result line on stdout, as before")
    let trace = log.all
    let started = try #require(trace.firstIndex(of: "request 2: type hello"))
    let first = try #require(trace.firstIndex(of: "result: Done: opened (not verified)"))
    let second = try #require(trace.firstIndex(of: "result: Done: typed (not verified)"))
    #expect(trace.firstIndex(of: "task: open notes").map { $0 < first } == true)
    #expect(first < started && started < second)
    #expect(await env.actor.sentInputs.map(\.userText) == ["open notes", "type hello", nil], "the same model session")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "lat.json"))) as? [String: Any]
    #expect(json?["turns"] as? Int == 3, "the report covers the whole session")
    #expect((json?["metadata"] as? [String: String])?["then"] == "type hello")
}

@Test(.timeLimit(.minutes(3)))
func aRequestThatTimesOutEndsTheRunWithItsCodeAndTheRestDoNotRun() async {
    let env = FakeEnvironment(turns: [[.action("done \"one\"\n")], [.action("click 1,1\n"), .action("done\n", after: .seconds(30))],
                                      [.action("done \"three\"\n")]])
    var args = RunArguments(task: "first", setup: "fast")
    args.then = ["second", "third"]
    args.timeoutSeconds = 0.5
    let log = Lines(), out = Lines()
    #expect(await thenRunner(log, out).run(args, environment: env) == 2)
    #expect(out.all == ["Timed out"])
    #expect(log.all.contains("request 2: second"))
    #expect(await env.actor.sentInputs.allSatisfy { $0.userText != "third" }, "the third request never ran")
    #expect(!log.all.contains("request 3: third"))
}

@Test(.timeLimit(.minutes(3)))
func theTurnCapAppliesToEachRequest() async {
    // Two turns each: without the cap starting again, the second request would stop at once.
    let env = FakeEnvironment(turns: [[.action("click 1,1\n")], [.action("done \"one\"\n")], [.action("click 2,2\n")], [.action("done \"two\"\n")]])
    var args = RunArguments(task: "first", setup: "fast")
    args.then = ["second"]
    args.maxTurns = 2
    let log = Lines(), out = Lines()
    #expect(await thenRunner(log, out).run(args, environment: env) == 0)
    #expect(out.all == ["Done: two (not verified)"])
}
