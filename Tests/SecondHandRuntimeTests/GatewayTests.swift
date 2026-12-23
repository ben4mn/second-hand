import Foundation
import SecondHandProtocol
import SecondHandProviders
import Synchronization
import Testing
@testable import SecondHandRuntime

// Gateways: a server address per setup, and keys from a command, with fakes only
// (one fast test runs /bin/sh through the real runner).

private let compat = APIKeyReference(keychainAccount: ProviderKind.openAICompatible.keychainAccount)
/// The gateway's server, and the reference its key is asked for under.
let gw = ServerBinding(URL(string: "https://gateway.example.com/v1")!)!
private let gwKey = gw.keyReference
private let anthropic = APIKeyReference(keychainAccount: ProviderKind.anthropic.keychainAccount)
/// Looks like a key and is easy to search for in messages. Not a real key.
private let fakeKey = "test-key-9f2c41d07b"

/// A runner that answers from a script and counts its runs.
final class FakeRunner: CommandRunner, Sendable {
    private let state: Mutex<(outputs: [CommandOutput], runs: [String])>
    init(_ outputs: [CommandOutput]) { state = Mutex((outputs, [])) }
    convenience init(stdout: String, status: Int32 = 0, stderr: String = "") {
        self.init([CommandOutput(status: status, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))])
    }

    var runs: [String] { state.withLock { $0.runs } }

    func run(_ command: String, timeout: TimeInterval, outputLimit: Int) throws(CommandKeyError) -> CommandOutput {
        state.withLock { s in
            s.runs.append(command)
            return s.outputs.count > 1 ? s.outputs.removeFirst() : s.outputs[0]
        }
    }
}

final class FakeClock: Sendable {
    private let t = Mutex(Date(timeIntervalSince1970: 10_000))
    var now: Date { t.withLock { $0 } }
    func advance(_ s: TimeInterval) { t.withLock { $0 = $0.addingTimeInterval(s) } }
}

private func gatewayCatalog(baseURL: String? = nil) -> ModelCatalog {
    let gw = ModelChoice(provider: .openAICompatible, modelID: "gw/fast")
    return TestCatalog.catalog.merging(ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: "gw/fast", displayName: "Gateway Fast", vision: true, firstTokenMs: 600, grounding: .B),
    ], presets: [
        CatalogPreset(id: "gw", name: "My Gateway", summary: "s", setup: ModelSetup(actor: gw), baseURL: baseURL),
    ]))
}

// MARK: - A. Server address per setup

@Test func theServerAddressComesFromTheHighestLevelThatIsSet() throws {
    func source(_ r: Result<ServerAddress, ServerAddressError>) -> ServerAddressSource? { try? r.get().source }
    #expect(source(ServerAddress.resolve(flag: "https://a.example.com/v1", environment: "https://b.example.com/v1",
                                         settings: "https://d.example.com/v1", setup: "https://c.example.com/v1")) == .flag)
    #expect(source(ServerAddress.resolve(environment: "https://b.example.com/v1", settings: "https://d.example.com/v1",
                                         setup: "https://c.example.com/v1")) == .environment)
    // The address the person saved for the setup wins over the setup's catalog address.
    #expect(source(ServerAddress.resolve(settings: "https://d.example.com/v1", setup: "https://c.example.com/v1")) == .settings)
    #expect(source(ServerAddress.resolve(settings: "  ", setup: "https://c.example.com/v1")) == .setup, "blank is not set")
    let none = try ServerAddress.resolve().get()
    #expect(none.source == .localDefault && none.url == RuntimeCatalog.localBaseURL && none.keyUse == .notNeeded)

    #expect(throws: ServerAddressError.self) { try ServerAddress.resolve(settings: "ftp://c.example.com", setup: "https://d.example.com/v1").get() }
    #expect(throws: ServerAddressError.self) { try ServerAddress.resolve(settings: "https://", setup: "https://d.example.com/v1").get() }
    #expect(throws: ServerAddressError.self) { try ServerAddress.resolve(settings: "gateway.example.com").get() }
    let bad = ServerAddress.resolve(setup: "not a url")
    if case .failure(let e) = bad { #expect(e.message.hasPrefix("This setup's server address is not valid.")) } else { Issue.record("accepted") }

    #expect(try ServerAddress.resolve(settings: "https://Gateway.Example.com:8443/v1").get().hostKey == "gateway.example.com:8443")
    #expect(try ServerAddress.resolve(settings: "https://gateway.example.com/v1").get().hostKey == "gateway.example.com")
    #expect(try ServerAddress.resolve(settings: "http://[::1]:11434/v1").get().hostKey == "[::1]:11434")
}

@Test func aSetupsOwnAddressIsUsedUnlessThePersonSavedOneForIt() throws {
    let cat = gatewayCatalog(baseURL: "https://gateway.example.com/v1")
    var s = AppSettings(presetID: "gw")
    // An address saved for another setup never feeds this one.
    s.setSavedAddress("http://localhost:11434/v1", for: "local")
    let server = try s.compatibleServer(catalog: cat).get()
    #expect(server.url.absoluteString == "https://gateway.example.com/v1" && server.source == .setup)
    #expect(s.providersNeedingKeys(catalog: cat) == [.openAICompatible], "the key rule reads the setup's own address")
    #expect(s.liveConfiguration(catalog: cat).compatibleBaseURL?.absoluteString == "https://gateway.example.com/v1")
    let snap = SetupSnapshot(settings: s, catalog: cat)
    #expect(snap.server?.source == .setup && snap.serverProblem == nil)
    #expect(snap.screenLine == "Screen is sent to gateway.example.com while a task runs and while you talk", "Start while I'm still talking is on")

    // Without its own address it uses the built-in default on this Mac, which needs no key.
    let plain = gatewayCatalog()
    #expect(try s.compatibleServer(catalog: plain).get().source == .localDefault)
    #expect(s.providersNeedingKeys(catalog: plain).isEmpty)
    // A setup with an address that is not valid cannot run, and nothing falls back to another server.
    let broken = gatewayCatalog(baseURL: "gateway.example.com")
    let b = SetupSnapshot(settings: s, catalog: broken)
    #expect(b.server == nil && b.serverProblem?.hasPrefix("This setup's server address is not valid.") == true)
    #expect(s.liveConfiguration(catalog: broken).compatibleBaseURL == nil)
}

@Test func bundledPresetsSetNoServerAddressAndAnOverrideFileMay() throws {
    let bundled = try ModelCatalog.bundled()
    #expect(bundled.presets.allSatisfy { $0.baseURL == nil })
    let override = Data("""
    {"version": 1, "models": [], "presets": [{"id": "my-gateway", "name": "My Gateway", "summary": "s",
      "baseURL": "https://gateway.example.com/v1", "keyCommand": "echo ignored",
      "setup": {"actor": {"provider": "openAICompatible", "modelID": "gw/fast"}}}]}
    """.utf8)
    let merged = bundled.merging(try ModelCatalog.decode(override))
    #expect(merged.preset(id: "my-gateway")?.baseURL == "https://gateway.example.com/v1")
    // A catalog file never gives a key command, whatever it holds.
    var s = AppSettings(presetID: "my-gateway")
    #expect(s.activeKeyCommand(catalog: merged) == nil)
    s.setKeyCommand("my-gateway-cli token", for: gw)
    #expect(s.activeKeyCommand(catalog: merged)?.command == "my-gateway-cli token")
}

@Test func theCLIAddsTheFlagAndTheEnvironmentAboveTheSetupsAddress() throws {
    let cat = gatewayCatalog(baseURL: "https://gateway.example.com/v1")
    let runner = CLIRunner(catalog: cat, environment: [:], log: { _ in }, print: { _ in })
    #expect(try runner.compatibleServer(flag: nil, setup: "gw").get().source == .setup)
    #expect(try runner.compatibleServer(flag: "http://127.0.0.1:8000/v1", setup: "gw").get().source == .flag)
    let env = CLIRunner(catalog: cat, environment: ["SH_OPENAI_COMPAT_BASE_URL": "https://other.example.com/v1"], log: { _ in }, print: { _ in })
    #expect(try env.compatibleServer(flag: nil, setup: "gw").get().source == .environment)
    #expect(runner.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, setup: "gw").compatibleBaseURL?.host() == "gateway.example.com")
    #expect(try runner.compatibleServer(flag: nil, setup: "anthropic-fast").get().source == .localDefault)
}

// MARK: - B. Keys from a command

@Test func theKeyIsStdoutWithTheWhitespaceAroundItRemoved() throws {
    func key(_ out: String, status: Int32 = 0, stderr: String = "") -> Result<String, CommandKeyError> {
        KeyCommandOutput.key(from: CommandOutput(status: status, stdout: Data(out.utf8), stderr: Data(stderr.utf8)), timeout: 10)
    }
    #expect(try key("  \(fakeKey)\n").get() == fakeKey)
    #expect(try key("\t\(fakeKey)\r\n\n").get() == fakeKey)
    #expect(key("") == .failure(.empty))
    #expect(key(" \n \n") == .failure(.empty))
    #expect(key("\(fakeKey)\nsecond line") == .failure(.notAKey), "a line break inside")
    #expect(key("Bearer \(fakeKey)") == .failure(.notAKey), "a space inside")
    #expect(key(fakeKey, status: 1, stderr: "error: not signed in\nrun my-gateway-cli login") == .failure(.failed(status: 1, stderr: "error: not signed in run my-gateway-cli login")))
    #expect(CommandKeyError.failed(status: 1, stderr: "not signed in").details == "The command failed. It said: not signed in.\nExit status 1.")
    #expect(key("", status: 127, stderr: "zsh:1: command not found: my-gateway-cli") == .failure(.notFound))
    #expect(key("", status: 1, stderr: "bash: my-gateway-cli: command not found") == .failure(.notFound))
    #expect(CommandKeyError.notFound.message.contains("Use the full path to the command."))
    let long = String(repeating: "error ", count: 100) // words, not a secret: only cut to 200
    if case .failure(.failed(_, let shown)) = key("", status: 2, stderr: long) { #expect(shown.count == 200) } else { Issue.record("not refused") }
    #expect(KeyCommandOutput.key(from: CommandOutput(status: 0, stdout: Data(fakeKey.utf8), stdoutTruncated: true), timeout: 10) == .failure(.tooLong))
    #expect(KeyCommandOutput.key(from: CommandOutput(status: -1, timedOut: true), timeout: 10) == .failure(.timedOut(seconds: 10)))
}

@Test func noErrorStringEverHoldsTheKey() {
    // Every way a command can fail while printing the key on stdout.
    let outputs = [
        CommandOutput(status: 1, stdout: Data(fakeKey.utf8), stderr: Data("denied".utf8)),
        CommandOutput(status: 127, stdout: Data(fakeKey.utf8)),
        CommandOutput(status: 0, stdout: Data("\(fakeKey) \(fakeKey)".utf8)),
        CommandOutput(status: 0, stdout: Data("\(fakeKey)\nmore".utf8)),
        CommandOutput(status: 0, stdout: Data(fakeKey.utf8), stdoutTruncated: true),
        CommandOutput(status: -1, stdout: Data(fakeKey.utf8), timedOut: true),
    ]
    for o in outputs {
        guard case .failure(let e) = KeyCommandOutput.key(from: o, timeout: 10) else {
            Issue.record("accepted")
            continue
        }
        for text in [e.message, e.description, String(describing: e), "\(e)", String(reflecting: e)] {
            #expect(!text.contains(fakeKey), "\(e.message)")
        }
    }
    let r = CommandKeyResolver(command: "my-gateway-cli token", server: gw,
                               runner: FakeRunner(stdout: "\(fakeKey) extra"))
    do {
        _ = try r.key()
        Issue.record("accepted")
    } catch {
        #expect(!error.message.contains(fakeKey) && !RuntimeError(error.message).message.contains(fakeKey))
    }
}

@Test func theKeyIsCachedForFiveMinutesAcrossTasks() throws {
    let runner = FakeRunner(stdout: fakeKey)
    let clock = FakeClock()
    let r = CommandKeyResolver(command: "my-gateway-cli token", server: gw, runner: runner, now: { clock.now })
    #expect(try r.apiKey(for: gwKey) == fakeKey)
    clock.advance(299)
    #expect(try r.apiKey(for: gwKey) == fakeKey)
    #expect(runner.runs.count == 1, "a task start within five minutes does not run the command again")
    clock.advance(2)
    #expect(try r.apiKey(for: gwKey) == fakeKey)
    #expect(runner.runs.count == 2, "then it does")
    r.clear() // the server refused the key
    #expect(!r.hasFreshKey)
    _ = try r.key()
    #expect(runner.runs.count == 3)
    #expect(try r.apiKey(for: anthropic) == nil, "only the OpenAI-compatible provider's key")
    #expect(try r.apiKey(for: compat) == nil, "only under its own server's account")
    #expect(try r.apiKey(for: ServerBinding(string: "https://other.example.com:443")!.keyReference) == nil, "never another server's")
    #expect(runner.runs.count == 3)
}

@Test func aFailedRunIsNotCached() {
    let runner = FakeRunner([CommandOutput(status: 1, stderr: Data("not signed in".utf8)), CommandOutput(status: 0, stdout: Data(fakeKey.utf8))])
    let r = CommandKeyResolver(command: "c", server: gw, runner: runner)
    #expect(throws: CommandKeyError.failed(status: 1, stderr: "not signed in")) { try r.key() }
    #expect((try? r.key()) == fakeKey, "signed in now: the next start runs it again")
}

@Test func aNewCommandOrHostDropsTheCachedKey() throws {
    let runner = FakeRunner(stdout: fakeKey)
    let slot = KeyCommandSlot { CommandKeyResolver(command: $0, server: $1, runner: runner) }
    let gw2 = ServerBinding(string: "https://gateway2.example.com:443")!
    let a = try #require(slot.resolver(command: "my-gateway-cli token", server: gw))
    _ = try a.key()
    #expect(slot.resolver(command: "my-gateway-cli token", server: gw) === a, "the same command keeps its cache")
    let b = try #require(slot.resolver(command: "my-gateway-cli token --fresh", server: gw))
    #expect(b !== a && !b.hasFreshKey, "the command text changed")
    let c = try #require(slot.resolver(command: "my-gateway-cli token --fresh", server: gw2))
    #expect(c !== b && !c.hasFreshKey, "the server changed")
    _ = try c.key()
    slot.clearCachedKey()
    #expect(!c.hasFreshKey, "a refused key drops the kept resolver's cache")
    #expect(slot.resolver(command: nil, server: gw2) == nil)
    #expect(slot.resolver(command: "my-gateway-cli token --fresh", server: gw2) !== c, "a removed command keeps nothing")
}

@Test func aCommandSavedForOneServerIsNeverRunForAnother() throws {
    var s = AppSettings(presetID: "gw")
    s.savedAddress = "https://gateway.example.com/v1"
    s.setKeyCommand("my-gateway-cli token", for: gw)
    let cat = gatewayCatalog()
    #expect(s.activeKeyCommand(catalog: cat)?.server == gw)
    s.savedAddress = "https://gateway.example.com:443/v1"
    #expect(s.activeKeyCommand(catalog: cat)?.server == gw, "the scheme's own port is the same server")
    s.savedAddress = "https://other.example.com/v1"
    #expect(s.activeKeyCommand(catalog: cat) == nil, "host B: the command for host A is not used")
    s.savedAddress = "https://gateway.example.com:8443/v1"
    #expect(s.activeKeyCommand(catalog: cat) == nil, "another port is another server")
    s.savedAddress = "http://gateway.example.com/v1"
    #expect(s.activeKeyCommand(catalog: cat) == nil, "another scheme is another server")
    let plain = ServerBinding(string: "http://gateway.example.com:80")!
    s.setKeyCommand("my-gateway-cli token", for: plain)
    #expect(s.activeKeyCommand(catalog: cat) == nil, "no command runs for plain http elsewhere than this Mac")
    // This Mac needs no key, but one the user set up there is used.
    s.savedAddress = "http://localhost:11434/v1"
    s.setKeyCommand("my-gateway-cli token", for: ServerBinding(string: "http://localhost:11434")!)
    #expect(s.activeKeyCommand(catalog: cat)?.server.description == "http://localhost:11434")
    // A setup's own address binds the same way.
    s.savedAddress = nil
    let own = gatewayCatalog(baseURL: "https://gateway.example.com/v1")
    #expect(s.activeKeyCommand(catalog: own)?.server == gw)
    s.setKeyCommand(nil, for: gw)
    #expect(s.activeKeyCommand(catalog: own) == nil && s.keyCommands[gw.description] == nil)
    // An Anthropic setup never runs it.
    var other = s
    other.presetID = "fast"
    other.setKeyCommand("my-gateway-cli token", for: gw)
    #expect(other.activeKeyCommand(catalog: own) == nil)
}

@Test func anActiveCommandWinsOverTheSavedKey() throws {
    let saved = StaticKeyResolver([gw.keychainAccount: "saved-key", ProviderKind.anthropic.keychainAccount: "anthropic-key"])
    let command = CommandKeyResolver(command: "c", server: gw, runner: FakeRunner(stdout: fakeKey))
    let keys = AppKeyResolver(command: command, others: saved)
    #expect(try keys.apiKey(for: gwKey) == fakeKey)
    #expect(try keys.apiKey(for: anthropic) == "anthropic-key", "other providers keep their own keys")
    #expect(try AppKeyResolver(command: nil, others: saved).apiKey(for: gwKey) == "saved-key")
    // A failing command does not fall back to an old saved key.
    let failing = AppKeyResolver(command: CommandKeyResolver(command: "c", server: gw, runner: FakeRunner(stdout: "", status: 1)), others: saved)
    #expect(throws: CommandKeyError.self) { try failing.apiKey(for: gwKey) }
    #expect(KeyStatus.missing(needed: [.openAICompatible], stored: [], environment: [], fromCommand: [.openAICompatible]).isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func aFailedCommandFailsTheRunWithItsOwnWords() async throws {
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    let failing = CommandKeyResolver(command: "my-gateway-cli token", server: gw,
                                     runner: FakeRunner(stdout: "", status: 1, stderr: "not signed in"))
    let box = KeyCommandFailureBox()
    let wrapped = KeyCommandEnvironment(inner: env, command: failing, onFailure: { box.record($0) })
    let gwSetup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "gw/fast"))
    do {
        _ = try await wrapped.makeComponents(for: gwSetup)
        Issue.record("built")
    } catch let e as RuntimeError {
        #expect(e.message == "The command failed. It said: not signed in.", "the exit status is for Copy details only")
    }
    #expect(box.failure == .failed(status: 1, stderr: "not signed in"), "the typed error reaches the app")
    // A setup without the OpenAI-compatible provider does not run the command.
    let runner = FakeRunner(stdout: fakeKey)
    let unused = KeyCommandEnvironment(inner: env, command: CommandKeyResolver(command: "c", server: gw, runner: runner))
    _ = try await unused.makeComponents(for: TestCatalog.fastSetup)
    #expect(runner.runs.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func fetchRunsOffTheMainThreadAndFreshRunsAgain() async throws {
    final class ThreadRunner: CommandRunner, Sendable {
        let onMain = Mutex<[Bool]>([])
        func run(_ command: String, timeout: TimeInterval, outputLimit: Int) throws(CommandKeyError) -> CommandOutput {
            onMain.withLock { $0.append(Thread.isMainThread) }
            return CommandOutput(status: 0, stdout: Data(fakeKey.utf8))
        }
    }
    let runner = ThreadRunner()
    let r = CommandKeyResolver(command: "c", server: gw, runner: runner)
    let k = try await MainActor.run { Task { try await r.fetch() } }.value
    #expect(k == fakeKey)
    _ = try await r.fetch()
    #expect(runner.onMain.withLock { $0 } == [false], "cached the second time")
    _ = try await r.fetch(fresh: true)
    #expect(runner.onMain.withLock { $0 } == [false, false], "Test runs the command again, never on the main thread")
}

@Test func aRefusedKeyFromACommandSaysToSignInAgain() {
    let r = RunResult(.failed("Could not start the actor model (gw/fast): HTTP 401: unauthorized"), keyCommand: "my-gateway-cli token")
    #expect(r.detail == "The server refused the key from my-gateway-cli. Sign in with it again, then try again.")
    #expect(KeyCommandTool.name("/usr/local/bin/my-gateway-cli token") == "my-gateway-cli")
    #expect(KeyCommandTool.name("  my-gateway-cli") == "my-gateway-cli")
    let setup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "gw/fast"))
    #expect(KeyRefusal.provider(message: "HTTP 403: forbidden", setup: setup) == .openAICompatible)
}

/// The one test that runs a real process: `/bin/sh` without a login profile, so it is
/// fast and does not depend on the user's shell setup.
@Test(.timeLimit(.minutes(1)))
func theRealRunnerTrimsOutputAndStopsACommandThatHangs() throws {
    let sh = ShellCommandRunner(shell: "/bin/sh", login: false)
    let out = try sh.run("printf '  test-key-123\\n'", timeout: 5, outputLimit: CommandKeyResolver.outputLimit)
    #expect(try KeyCommandOutput.key(from: out, timeout: 5).get() == "test-key-123")
    let start = Date()
    let hung = try sh.run("sleep 5", timeout: 0.3, outputLimit: 1024)
    #expect(hung.timedOut && Date().timeIntervalSince(start) < 3, "terminated after the limit")
    #expect(ShellCommandRunner.userShell(["SHELL": "relative/sh"]) == "/bin/zsh")
}

/// The override-file example in docs/model-setups.md loads, and its preset carries its address.
@Test func theDocsOverrideExampleLoads() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let doc = try String(contentsOf: root.appending(path: "docs/model-setups.md"), encoding: .utf8)
    let section = try #require(doc.range(of: "### A setup with its own server address"))
    let start = try #require(doc.range(of: "```json\n", range: section.upperBound..<doc.endIndex))
    let end = try #require(doc.range(of: "\n```", range: start.upperBound..<doc.endIndex))
    let example = try ModelCatalog.decode(Data(doc[start.upperBound..<end.lowerBound].utf8))
    let merged = RuntimeCatalog.withExtras(try ModelCatalog.bundled()).merging(example)
    var s = AppSettings(presetID: "my-gateway")
    #expect(try s.compatibleServer(catalog: merged).get() == ServerAddress(url: URL(string: "https://gateway.example.com/v1")!, source: .setup))
    #expect(s.providersNeedingKeys(catalog: merged) == [.openAICompatible])
    s.setKeyCommand("my-gateway-cli token", for: gw)
    #expect(s.activeKeyCommand(catalog: merged)?.server == gw)
}

@Test func secretsInAToolsErrorOutputAreHiddenBeforeTheyAreShown() {
    let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.c2lnbmF0dXJlLXRlc3Q"
    let hex = String(repeating: "a1b2c3d4", count: 6)
    #expect(SecretRedaction.hide("token \(jwt) expired") == "token [hidden] expired")
    #expect(SecretRedaction.hide("session \(hex) invalid") == "session [hidden] invalid")
    #expect(SecretRedaction.hide("key: \(fakeKey)abcdefghij rejected") == "key: [hidden] rejected", "base64url run of 20 or more")
    #expect(SecretRedaction.hide("error: not signed in") == "error: not signed in", "plain words stay")
    #expect(SecretRedaction.hide("short abc123def456") == "short [hidden]", "digits mixed with letters: hidden")
    #expect(SecretRedaction.hide("build gw2 failed") == "build gw2 failed", "a short name stays")

    // Through the key extraction: the shown stderr never holds the token, even when cut at 200.
    let padding = String(repeating: "x ", count: 95)
    let out = CommandOutput(status: 1, stdout: Data(), stderr: Data("\(padding)Bearer \(jwt) and \(hex)".utf8))
    guard case .failure(.failed(_, let shown)) = KeyCommandOutput.key(from: out, timeout: 10) else {
        Issue.record("not refused")
        return
    }
    #expect(!shown.contains("eyJ") && !shown.contains(hex) && !shown.contains(String(hex.prefix(12))))
    #expect(!CommandKeyError.failed(status: 1, stderr: shown).details.contains("eyJ"), "nor in Copy details")
}
