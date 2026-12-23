import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// MARK: - Parsing

@Test func parsesAFullRunCommand() throws {
    let cmd = try CLIParser.parse(["run", "open TextEdit and type hello", "--setup", "anthropic-fast", "--max-turns", "12",
                                   "--timeout", "90.5", "--classic", "--latency-json", "out/lat.json", "--audit", "out/a.jsonl",
                                   "--base-url", "http://localhost:11434/v1", "--run-anyway", "--no-overlay", "--on-confirm", "approve", "-q"])
    guard case .run(let r) = cmd else { Issue.record("expected run"); return }
    #expect(r.task == "open TextEdit and type hello")
    #expect(r.setup == "anthropic-fast")
    #expect(r.maxTurns == 12)
    #expect(r.timeoutSeconds == 90.5)
    #expect(r.classic)
    #expect(r.latencyJSON == "out/lat.json")
    #expect(r.audit == "out/a.jsonl")
    #expect(r.baseURL == "http://localhost:11434/v1")
    #expect(r.runAnyway)
    #expect(!r.showOverlay)
    #expect(r.onConfirm == .approve)
    #expect(r.quiet)
}

@Test func runDefaultsAndFlagOrder() throws {
    let cmd = try CLIParser.parse(["run", "--setup", "budget", "do it"])
    guard case .run(let r) = cmd else { Issue.record("expected run"); return }
    #expect(r.task == "do it")
    #expect(r.setup == "budget")
    #expect(r.maxTurns == nil && r.timeoutSeconds == nil && !r.classic && r.showOverlay && !r.runAnyway)
    #expect(r.onConfirm == nil)
    #expect(r.confirmAnswer(interactive: false) == .deny, "nobody is there to approve: deny when not interactive")
    #expect(r.confirmAnswer(interactive: true) == .ask, "someone at a terminal is asked")
    #expect(try CLIParser.parse(["run", "--setup", "x", "--", "--weird task"]) == .run(RunArguments(task: "--weird task", setup: "x")))
}

@Test func planFirstReachesTheLoop() throws {
    guard case .run(let r) = try CLIParser.parse(["run", "x", "--setup", "s", "--plan-first"]) else { Issue.record("expected run"); return }
    #expect(r.planFirst)
    #expect(CLIRunner.agentSettings(r).planFirst)
    #expect(!CLIRunner.agentSettings(RunArguments(task: "x", setup: "s")).planFirst, "the actor starts at once by default")
    #expect(CLIParser.usage.contains("--plan-first"))
}

@Test func verifyDoneMapsOntoTheTwoSettings() throws {
    func settings(_ v: String?) throws -> AgentSettings {
        var args = ["run", "x", "--setup", "s"]
        if let v { args += ["--verify-done", v] }
        guard case .run(let r) = try CLIParser.parse(args) else { throw CLIUsageError("expected run") }
        return CLIRunner.agentSettings(r)
    }
    let byDefault = try settings(nil)
    #expect(!byDefault.verifyDone && !byDefault.verifyDoneOnlyWhenUnseen && !byDefault.doneUnseen,
            "the loop's default: no watcher call, and a done waits for the picture after input")
    let always = try settings("always")
    #expect(always.verifyDone && !always.verifyDoneOnlyWhenUnseen)
    let unseen = try settings("unseen")
    #expect(unseen.verifyDone && unseen.verifyDoneOnlyWhenUnseen)
    #expect(try !settings("never").verifyDone)
    #expect(throws: CLIUsageError.self) { try CLIParser.parse(["run", "x", "--setup", "s", "--verify-done", "sometimes"]) }
    #expect(CLIParser.usage.contains("--verify-done always|unseen|never"))
    let flat = CLIParser.usage.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(flat.contains("By default no watcher checks done (--verify-done never), and a done written in the same reply as input waits for the next picture"),
            "the help names the default, never")
    #expect(!CLIParser.usage.contains("The watcher checks every done"), "not the old default")
}

@Test func autoDenyConfirmsOverridesATerminal() throws {
    guard case .run(let r) = try CLIParser.parse(["run", "x", "--setup", "s", "--auto-deny-confirms"]) else { Issue.record("expected run"); return }
    #expect(r.onConfirm == .deny)
    #expect(r.confirmAnswer(interactive: true) == .deny)
    guard case .run(let a) = try CLIParser.parse(["run", "x", "--setup", "s", "--on-confirm", "ask"]) else { Issue.record("expected run"); return }
    #expect(a.confirmAnswer(interactive: false) == .ask)
}

@Test(arguments: [
    (["run", "task"], "run needs --setup"),
    (["run", "--setup", "x"], "run needs a task"),
    (["run", "a", "b", "--setup", "x"], "Only one task"),
    (["run", "a", "--setup"], "--setup needs a value"),
    (["run", "a", "--setup", "x", "--max-turns", "0"], "--max-turns needs a positive"),
    (["run", "a", "--setup", "x", "--max-turns", "many"], "--max-turns needs a positive"),
    (["run", "a", "--setup", "x", "--timeout", "-3"], "--timeout needs a positive"),
    (["run", "a", "--setup", "x", "--base-url", "localhost"], "--base-url needs an http(s) URL"),
    (["run", "a", "--setup", "x", "--on-confirm", "maybe"], "--on-confirm is deny, approve or ask"),
    (["run", "a", "--setup", "x", "--fast"], "Unknown option --fast"),
    (["check-setup"], "exactly one"),
    (["check-setup", "a", "b"], "exactly one"),
    (["permissions", "now"], "takes no arguments"),
    (["fly"], "Unknown command fly"),
])
func rejectsBadArguments(args: [String], message: String) {
    do {
        _ = try CLIParser.parse(args)
        Issue.record("\(args) should not parse")
    } catch {
        #expect(error.message.contains(message), "\(error.message)")
    }
}

@Test func parsesOtherCommands() throws {
    #expect(try CLIParser.parse([]) == .help)
    #expect(try CLIParser.parse(["--help"]) == .help)
    #expect(try CLIParser.parse(["permissions"]) == .permissions)
    var check = CheckArguments(setup: "openai")
    check.measure = true
    #expect(try CLIParser.parse(["check-setup", "openai", "--measure"]) == .checkSetup(check))
    #expect(try CLIParser.parse(["check-setup", "--setup", "openai", "--measure"]) == .checkSetup(check))
}

// MARK: - Exit codes

@Test func exitCodesMapOutcomes() {
    #expect(SessionOutcome.done(summary: "", verified: nil).exitCode == 0)
    #expect(SessionOutcome.done(summary: "x", verified: false).exitCode == 0)
    #expect(SessionOutcome.failed("x").exitCode == 1)
    #expect(SessionOutcome.timedOut.exitCode == 2)
    #expect(SessionOutcome.stopped.exitCode == 3)
    #expect(SessionOutcome.blockedByReadiness("x").exitCode == 4)
    #expect(CLIParser.usageExitCode == 64)
}

final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

private func runner(_ log: Lines, _ out: Lines, env: [String: String] = [:]) -> CLIRunner {
    CLIRunner(catalog: TestCatalog.catalog, environment: env, store: MemorySecretStore(), log: { log.add($0) }, print: { out.add($0) })
}

@Test(.timeLimit(.minutes(3)))
func cliRunDoneExitsZeroAndWritesLatency() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sh-cli-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    // The `done` after the click waits for the next picture; the second turn says it again.
    let env = FakeEnvironment(turns: [[.action("click 3,3\n"), .action("done \"typed hello\"\n")], [.action("done \"typed hello\"\n")]])
    var args = RunArguments(task: "type hello", setup: "fast")
    args.latencyJSON = dir.appending(path: "lat.json").path
    let log = Lines(), out = Lines()
    let code = await runner(log, out).run(args, environment: env)
    #expect(code == 0)
    #expect(out.all == ["Done: typed hello (not verified)"], "by default done is taken at once, with no watcher call")
    #expect(log.all.contains("  > click 3,3"))
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "lat.json"))) as? [String: Any]
    let meta = json?["metadata"] as? [String: String]
    #expect(meta?["setup"] == "fast")
    #expect(meta?["exitCode"] == "0")
    #expect(meta?["mode"] == "streaming")
    // The whole task, not only the turn.
    let task = try #require(json?["task"] as? [String: Double])
    for key in ["startupMs", "firstActionMs", "teardownMs", "totalMs"] { #expect(task[key] != nil, "missing \(key)") }
    #expect(task["planMs"] == nil, "no planner, no plan stage")
    let total = try #require(task["totalMs"]), first = try #require(task["firstActionMs"]), startup = try #require(task["startupMs"])
    #expect(startup <= first && first <= total)
    let summary = try #require(json?["summary"] as? [String: Any])
    #expect(summary["frameToFirstCommand"] != nil && summary["taskTotal"] != nil, "old fields stay, new stages are added")
    let samples = try #require(json?["samples"] as? [[String: Any]])
    let turns = samples.filter { $0["stage"] as? String == "turnTotal" }
    #expect(!turns.isEmpty && turns.allSatisfy { $0["requestsSent"] as? Int == 1 }, "each turn's record: copies of its request sent")
    #expect(samples.filter { $0["stage"] as? String != "turnTotal" }.allSatisfy { $0["requestsSent"] == nil })
}

@Test(.timeLimit(.minutes(3)))
func cliGradeFExitsFourAndRunAnywayRuns() async {
    let log = Lines(), out = Lines()
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    #expect(await runner(log, out).run(RunArguments(task: "x", setup: "blind"), environment: env) == 4)
    #expect(env.makeCount == 0)
    #expect(log.all.contains { $0.contains("blocked") && $0.contains("--run-anyway") })
    var anyway = RunArguments(task: "x", setup: "blind")
    anyway.runAnyway = true
    #expect(await runner(log, out).run(anyway, environment: FakeEnvironment(turns: [[.action("done\n")]])) == 0)
}

@Test(.timeLimit(.minutes(3)))
func cliTimeoutExitsTwoAndUnknownSetupExits64() async {
    let log = Lines(), out = Lines()
    var args = RunArguments(task: "x", setup: "fast")
    args.timeoutSeconds = 0.2
    let env = FakeEnvironment(turns: [[.action("click 1,1\n"), .action("done\n", after: .seconds(30))]])
    #expect(await runner(log, out).run(args, environment: env) == 2)
    #expect(out.all.last == "Timed out")
    #expect(await runner(log, out).run(RunArguments(task: "x", setup: "nope"), environment: env) == 64)
}

@Test(.timeLimit(.minutes(3)))
func cliDeniesConfirmationsByDefault() async {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsend")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n")], [.action("done \"skipped\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let log = Lines(), out = Lines()
    #expect(await runner(log, out).run(RunArguments(task: "x", setup: "fast"), environment: env) == 0)
    #expect(await env.recording?.records.isEmpty == true)
    #expect(log.all.contains { $0.hasPrefix("confirm:") && $0.hasSuffix("-> denied (deny)") })
}

@Test(.timeLimit(.minutes(3)))
func cliAsksAtATerminalAndRecordsPromptsAndUsage() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sh-cli-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsend")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n")], [.action("done \"sent\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let asked = Lines()
    var r = runner(Lines(), Lines())
    r.interactive = true
    r.readAnswer = { q in
        asked.add(q)
        try? await Task.sleep(for: .milliseconds(600)) // a person reads the prompt first
        return "y"
    }
    var args = RunArguments(task: "x", setup: "fast")
    args.latencyJSON = dir.appending(path: "lat.json").path
    #expect(await r.run(args, environment: env) == 0)
    #expect(asked.all.count == 1 && asked.all[0].contains("Click Send"))
    #expect(await env.recording?.records.count == 1, "approved at the terminal, so the click ran")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "lat.json"))) as? [String: Any]
    let prompts = json?["prompts"] as? [[String: String]]
    #expect(prompts?.first?["kind"] == "confirm" && prompts?.first?["answer"] == "approved")
    #expect(json?["turns"] as? Int == 2)
    let usage = json?["usage"] as? [String: [String: Any]]
    // Two turns; by default no done check goes to the watcher.
    #expect(usage?["actor"]?["calls"] as? Int == 2, "every call on the actor's session is metered")
    #expect((usage?["watcher"]?["calls"] as? Int ?? 0) == 0)
    #expect(usage?["safety"]?["calls"] as? Int == 1, "role calls are metered too")
    #expect((json?["summary"] as? [String: Any])?["frameToFirstCommand"] != nil)
}

@Test(.timeLimit(.minutes(3)))
func cliClassicAndMaxTurnsReachTheLoop() {
    var args = RunArguments(task: "x", setup: "fast")
    args.classic = true
    args.maxTurns = 7
    let s = CLIRunner.agentSettings(args)
    #expect(s.mode == .classic)
    #expect(s.maxTurns == 7)
    #expect(CLIRunner.agentSettings(RunArguments(task: "x", setup: "fast")).mode == .streaming)
}

@Test func checkSetupPrintsGradeAndExitsFourForF() async {
    let log = Lines(), out = Lines()
    #expect(await runner(log, out).checkSetup(CheckArguments(setup: "fast")) == 0)
    #expect(out.all.contains("grade: A (catalog)"))
    let out2 = Lines()
    #expect(await runner(log, out2).checkSetup(CheckArguments(setup: "blind")) == 4)
    #expect(out2.all.contains("grade: F (catalog)"))
    #expect(out2.all.contains("recommended preset: fast"))
    #expect(await runner(log, Lines()).checkSetup(CheckArguments(setup: "missing")) == 64)
}

@Test func liveConfigurationUsesFlagsThenEnvironment() {
    let r = runner(Lines(), Lines(), env: ["SH_OPENAI_COMPAT_BASE_URL": "http://box.local:1234/v1"])
    #expect(r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: true).compatibleBaseURL?.absoluteString == "http://box.local:1234/v1")
    let c = r.liveConfiguration(baseURL: "https://openrouter.ai/api/v1", audit: "/tmp/a.jsonl", showOverlay: false)
    #expect(c.compatibleBaseURL?.absoluteString == "https://openrouter.ai/api/v1")
    #expect(c.endpoints.openAICompatible?.requiresKey == true)
    #expect(c.auditLocation?.path == "/tmp/a.jsonl")
    #expect(!c.showOverlay)
}

// MARK: - Setup resolution and keys

@Test func resolvesPresetsByIdNameOrFile() throws {
    #expect(try SetupResolver.resolve("fast", catalog: TestCatalog.catalog).setup == TestCatalog.fastSetup)
    #expect(try SetupResolver.resolve("Fast One", catalog: TestCatalog.catalog).name == "fast")
    #expect(try SetupResolver.resolve("FAST-ONE", catalog: TestCatalog.catalog).name == "fast")

    let dir = FileManager.default.temporaryDirectory.appending(path: "sh-setup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let plain = dir.appending(path: "plain.json")
    try JSONEncoder().encode(ModelSetup(actor: TestCatalog.slow, watcher: TestCatalog.fast)).write(to: plain)
    #expect(try SetupResolver.resolve(plain.path, catalog: TestCatalog.catalog).setup == ModelSetup(actor: TestCatalog.slow, watcher: TestCatalog.fast))
    let preset = dir.appending(path: "preset.json")
    try JSONEncoder().encode(CatalogPreset(id: "mine", name: "Mine", summary: "", setup: TestCatalog.blindSetup)).write(to: preset)
    #expect(try SetupResolver.resolve(preset.path, catalog: TestCatalog.catalog).setup == TestCatalog.blindSetup)
    let bad = dir.appending(path: "bad.json")
    try Data("{\"nope\": 1}".utf8).write(to: bad)
    #expect(throws: RuntimeError.self) { try SetupResolver.resolve(bad.path, catalog: TestCatalog.catalog) }
    #expect(throws: RuntimeError.self) { try SetupResolver.resolve(dir.appending(path: "missing.json").path, catalog: TestCatalog.catalog) }
    #expect(throws: RuntimeError.self) { try SetupResolver.resolve("unknown", catalog: TestCatalog.catalog) }
}

@Test func keysComeFromTheEnvironmentFirst() throws {
    let env = EnvironmentKeyResolver(environment: ["ANTHROPIC_API_KEY": " sk-env \n", "OPENAI_API_KEY": ""])
    #expect(try env.apiKey(for: APIKeyReference(keychainAccount: ProviderKind.anthropic.keychainAccount)) == "sk-env")
    #expect(try env.apiKey(for: APIKeyReference(keychainAccount: ProviderKind.openAI.keychainAccount)) == nil)
    #expect(ProviderKind.gemini.environmentVariable == "GEMINI_API_KEY")
    #expect(ProviderKind.openAICompatible.environmentVariable == "SH_OPENAI_COMPAT_API_KEY")

    struct Throwing: APIKeyResolver { func apiKey(for reference: APIKeyReference) throws -> String? { throw Boom() } }
    struct Fixed: APIKeyResolver { func apiKey(for reference: APIKeyReference) throws -> String? { "sk-keychain" } }
    let chain = ChainedKeyResolver([env, Throwing(), Fixed()])
    #expect(try chain.apiKey(for: APIKeyReference(keychainAccount: ProviderKind.anthropic.keychainAccount)) == "sk-env")
    #expect(try chain.apiKey(for: APIKeyReference(keychainAccount: ProviderKind.openAI.keychainAccount)) == "sk-keychain")
}

@Test func missingKeysFailBeforeAnythingStarts() throws {
    let cfg = LiveConfiguration(catalog: TestCatalog.catalog, keys: EnvironmentKeyResolver(environment: [:]))
    #expect(throws: RuntimeError.self) { try LiveEnvironment.checkKeys(TestCatalog.fastSetup, factory: cfg.sessionFactory) }
    let ok = LiveConfiguration(catalog: TestCatalog.catalog, keys: EnvironmentKeyResolver(environment: ["ANTHROPIC_API_KEY": "k"]))
    try LiveEnvironment.checkKeys(TestCatalog.fastSetup, factory: ok.sessionFactory)
    // A local OpenAI-compatible server needs no key.
    let local = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "qwen"))
    try LiveEnvironment.checkKeys(local, factory: cfg.sessionFactory)
    let remote = LiveConfiguration(catalog: TestCatalog.catalog, keys: EnvironmentKeyResolver(environment: [:]),
                                   compatibleBaseURL: URL(string: "https://openrouter.ai/api/v1"))
    #expect(throws: RuntimeError.self) { try LiveEnvironment.checkKeys(local, factory: remote.sessionFactory) }
}

@Test func roleSessionsSkipAnUnsetPlannerOnly() throws {
    let cfg = LiveConfiguration(catalog: TestCatalog.catalog, keys: EnvironmentKeyResolver(environment: [:]))
    let s = try LiveEnvironment.roleSessions(for: TestCatalog.fastSetup, factory: cfg.sessionFactory)
    #expect(Set(s.keys) == [.actor, .watcher, .safety])
    #expect(s[.actor]?.config.role == .actor)
    #expect(s[.watcher]?.config.systemPrompt == AgentPrompts.watcher)
    #expect(s[.actor]?.config.systemPrompt.isEmpty == false)
    let withPlanner = try LiveEnvironment.roleSessions(for: ModelSetup(actor: TestCatalog.fast, planner: TestCatalog.slow), factory: cfg.sessionFactory)
    #expect(withPlanner[.planner]?.config.modelID == "slow")
    // A live task's sessions share one HTTP client per provider host.
    let factory = cfg.sessionFactory
    _ = try LiveEnvironment.roleSessions(for: ModelSetup(actor: TestCatalog.fast, planner: TestCatalog.slow), factory: factory)
    #expect(factory.connections?.hosts == ["https://api.anthropic.com:443"])
    #expect(cfg.sessionFactory.connections !== factory.connections, "each task gets its own")
}

@Test func jsonLinesAuditWritesPrivateFile() async throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "sh-audit-\(UUID().uuidString)/run.jsonl")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let sink = JSONLinesAuditSink(url: url)
    let c = ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "click 1,1", command: .click(at: ActionPoint(1, 1), button: .left, count: 1))
    await sink.record(.init(session: "s", command: c, verdict: .allow, context: nil, receipt: nil))
    await sink.record(.init(session: "s", command: c, verdict: nil, context: nil, receipt: nil))
    await sink.close()
    let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
    #expect(lines.count == 2)
    let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(perms == 0o600)
    #expect(LiveEnvironment.auditSink(url) is JSONLinesAuditSink)
    #expect(LiveEnvironment.auditSink(url.deletingLastPathComponent()) is AuditLog)
}

// MARK: - Metering

@Test(.timeLimit(.minutes(1)))
func meteredSessionCountsUsageAndPassesEventsThrough() async throws {
    final class UsageSession: ModelSession, @unchecked Sendable {
        let capabilities = ProviderCapabilities()
        let events: AsyncStream<ModelEvent>
        let cont: AsyncStream<ModelEvent>.Continuation
        init() { (events, cont) = AsyncStream.makeStream() }
        func start(_ config: SessionConfig) async throws {}
        func send(_ input: TurnInput) async throws {
            cont.yield(.actionText("done\n"))
            cont.yield(.turnFinished(TokenUsage(inputTokens: 100, outputTokens: 7, cachedInputTokens: 50, cacheWriteInputTokens: 3), .completed))
        }
        func interrupt() async {}
        func close() async { cont.finish() }
    }
    let meter = UsageMeter()
    let s = MeteredModelSession(UsageSession(), role: .watcher, meter: meter)
    try await s.start(SessionConfig(systemPrompt: "", modelID: "claude-haiku-5-5", apiKey: APIKeyReference(keychainAccount: "t"), role: .watcher))
    try await s.send(TurnInput())
    try await s.send(TurnInput())
    var it = s.events.makeAsyncIterator()
    var seen: [ModelEvent] = []
    for _ in 0..<4 { if let e = await it.next() { seen.append(e) } }
    #expect(seen.first == .actionText("done\n"))
    let t = try #require(meter.snapshot()["watcher"])
    #expect(t.model == "claude-haiku-5-5")
    #expect(t.calls == 2 && t.inputTokens == 200 && t.outputTokens == 14 && t.cachedInputTokens == 100 && t.cacheWriteInputTokens == 6)
    await s.close()
    #expect(await it.next() == nil, "the wrapper's stream ends with the inner one")
}


/// Review 5, item 4: an answer typed ahead (before the prompt could be read) is asked again.
@Test(.timeLimit(.minutes(3)))
func cliAsksAgainWhenTheAnswerWasTypedAhead() async throws {
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsend")]])
    let env = FakeEnvironment(turns: [[.action("click 5,5\n")], [.action("done \"sent\"\n")]],
                              policy: ConfirmClicksPolicy(), roles: [.safety: safety])
    let asked = Lines()
    var r = runner(Lines(), Lines())
    r.interactive = true
    r.readAnswer = { q in asked.add(q); return "y" } // at once: typed ahead
    #expect(await r.run(RunArguments(task: "x", setup: "fast"), environment: env) == 0)
    #expect(asked.all.count == 2, "asked again after the answer that came too soon")
    #expect(await env.recording?.records.count == 1)
}

/// T4: a log shows a reply without a command, and an empty reply sent again, under `turn N`.
@Test func theCLIPrintsRepliesWithoutACommand() {
    #expect(CLIRunner.line(for: .noCommand(.empty(retry: 1, of: 2))) == "  The reply was empty; sending the same turn again (1 of 2).")
    #expect(CLIRunner.line(for: .noCommand(.empty(retry: nil, of: 2))) == "  The reply was empty, so nothing ran.")
    #expect(CLIRunner.line(for: .noCommand(.noCommand)) == "  The reply had no command, so nothing ran.")
}
