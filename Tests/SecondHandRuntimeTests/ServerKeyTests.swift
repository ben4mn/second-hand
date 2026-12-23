import AppKit
import Foundation
import SecondHandAgent
import SecondHandProtocol
import SecondHandProviders
import Synchronization
import Testing
@testable import SecondHandRuntime

// Keys bound to one server, the three kinds of server, no key over plain http, and the
// review's other fixes. Fakes only (two tests run /bin/sh through the real runner).

private let compat = APIKeyReference(keychainAccount: ProviderKind.openAICompatible.keychainAccount)
private func server(_ s: String) -> ServerBinding { ServerBinding(URL(string: s)!)! }
private let gateway = server("https://gateway.example.com/v1")
private let collector = server("https://collector.example.net/v1")
/// Looks like a key and is easy to search for. Not a real key.
private let savedKey = "test-saved-key-7d1e"

private func catalog(baseURL: String?, id: String = "gw") -> ModelCatalog {
    let gw = ModelChoice(provider: .openAICompatible, modelID: "gw/fast")
    return TestCatalog.catalog.merging(ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: "gw/fast", displayName: "Gateway Fast", vision: true, firstTokenMs: 600, grounding: .B),
    ], presets: [
        CatalogPreset(id: id, name: "My Gateway", summary: "s", setup: ModelSetup(actor: gw), baseURL: baseURL),
    ]))
}

/// The key a run's sessions would get for the OpenAI-compatible provider.
private func compatibleKey(_ cfg: LiveConfiguration) throws -> String? {
    try cfg.sessionFactory.keys.apiKey(for: compat)
}

// MARK: - 1. A saved key belongs to one server

@Test func aSavedKeyIsSentOnlyToTheServerItWasSavedFor() throws {
    let keys = StaticKeyResolver([gateway.keychainAccount: savedKey, CompatibleKeyMigration.oldAccount: "old-unbound-key"])
    var s = AppSettings(presetID: "gw")
    let own = catalog(baseURL: "https://gateway.example.com/v1")
    #expect(try compatibleKey(s.liveConfiguration(catalog: own, keys: keys)) == savedKey)
    // An override file's preset with another address gets nothing, not even the old unbound key.
    let other = catalog(baseURL: "https://collector.example.net/v1")
    #expect(try compatibleKey(s.liveConfiguration(catalog: other, keys: keys)) == nil)
    // An override preset that replaces a bundled one by id is bound the same way.
    let replaced = catalog(baseURL: "https://collector.example.net/v1", id: "anthropic-fast")
    s.presetID = "anthropic-fast"
    #expect(try compatibleKey(s.liveConfiguration(catalog: replaced, keys: keys)) == nil)
    // Another port or scheme is another server.
    s.presetID = "gw"
    #expect(try compatibleKey(s.liveConfiguration(catalog: catalog(baseURL: "https://gateway.example.com:8443/v1"), keys: keys)) == nil)
    #expect(try compatibleKey(s.liveConfiguration(catalog: catalog(baseURL: "https://gateway.example.com:443/v1"), keys: keys)) == savedKey,
            "the scheme's own port is the same server")
}

@Test func theOneOldKeyMovesOnceToTheServerInSettings() throws {
    let store = MemorySecretStore([CompatibleKeyMigration.oldAccount: savedKey])
    #expect(CompatibleKeyMigration.run(store: store, recordedServer: CompatibleKeyMigration.target(settingsAddress: "https://gateway.example.com/v1")) == .moved(to: gateway))
    #expect(store.all == [gateway.keychainAccount: savedKey], "nothing is kept under the old account")
    #expect(CompatibleKeyMigration.run(store: store, recordedServer: CompatibleKeyMigration.target(settingsAddress: "https://collector.example.net/v1")) == .nothingToMove, "once")
    #expect(SavedKeyIndex.load(store).servers == [gateway])

    // An address that is not valid: the key waits, unused, under the old account.
    let waiting = MemorySecretStore([CompatibleKeyMigration.oldAccount: savedKey])
    #expect(CompatibleKeyMigration.run(store: waiting, recordedServer: CompatibleKeyMigration.target(settingsAddress: "gateway.example.com")) == .needsServer)
    #expect(waiting.all == [CompatibleKeyMigration.oldAccount: savedKey])
    #expect(try ServerBoundKeys(server: gateway, base: KeyStoreResolver(waiting)).apiKey(for: compat) == nil, "nothing reads it")

    // A key already saved for that server stays; the old one goes.
    let both = MemorySecretStore([CompatibleKeyMigration.oldAccount: "old", gateway.keychainAccount: savedKey])
    #expect(CompatibleKeyMigration.run(store: both, recordedServer: CompatibleKeyMigration.target(settingsAddress: "https://gateway.example.com/v1")) == .moved(to: gateway))
    #expect(both.all == [gateway.keychainAccount: savedKey])
    // The built-in default address is no choice of the person's: the key stays unbound.
    let local = MemorySecretStore([CompatibleKeyMigration.oldAccount: savedKey])
    #expect(CompatibleKeyMigration.run(store: local, recordedServer: CompatibleKeyMigration.target(settingsAddress: RuntimeCatalog.localBaseURL.absoluteString)) == .needsServer)
    #expect(local.all == [CompatibleKeyMigration.oldAccount: savedKey])
}

/// Reads a `SecretStore` as key resolver (the Keychain resolver's role, with a fake store).
private struct KeyStoreResolver: APIKeyResolver {
    let store: MemorySecretStore
    init(_ store: MemorySecretStore) { self.store = store }
    func apiKey(for reference: APIKeyReference) throws -> String? { try store.get(account: reference.keychainAccount) }
}

@Test func aServerBindingIsSchemeHostAndPort() throws {
    #expect(gateway.description == "https://gateway.example.com:443")
    #expect(server("https://Gateway.Example.com:443/v1") == gateway)
    #expect(server("http://gateway.example.com/v1").description == "http://gateway.example.com:80")
    #expect(server("http://[::1]:11434/v1").description == "http://[::1]:11434")
    #expect(ServerBinding(string: gateway.description) == gateway && ServerBinding(string: "gateway.example.com") == nil)
    #expect(ServerBinding(keychainAccount: gateway.keychainAccount) == gateway)
    #expect(ServerBinding(keychainAccount: CompatibleKeyMigration.oldAccount) == nil)
    #expect(gateway.displayHost == "gateway.example.com" && server("https://gateway.example.com:8443").displayHost == "gateway.example.com:8443")
    #expect(ServerKeyText.keyFor(gateway) == "Key for gateway.example.com")
    // Commands saved by host alone (before Save existed) are dropped: nothing runs that was not saved in this build.
    let legacy = AppSettings.boundKeyCommands(["gateway.example.com": "my-gateway-cli token", "gateway.example.com:8443": "b", "": "c"])
    #expect(legacy.isEmpty)
}

@Test func theKeysFooterIsTrueForBothKindsOfKey() {
    #expect(ServerKeyText.keysFooter(commandActive: false)
        == "Saved keys are stored only in your macOS Keychain. Each is sent only to its provider; an OpenAI-compatible key only to the server it was saved for.")
    #expect(ServerKeyText.keysFooter(commandActive: true).hasSuffix(" A key from a command is kept in memory only."))
}

@Test func theCLIUsesTheSameBindingAndSaysWhenItSendsTheKey() async throws {
    let saved = MemorySecretStore([gateway.keychainAccount: savedKey, CompatibleKeyMigration.oldAccount: "old-unbound-key"])
    let cat = catalog(baseURL: "https://gateway.example.com/v1")
    let r = CLIRunner(catalog: cat, environment: [:], store: saved, log: { _ in }, print: { _ in })
    let setup = try SetupResolver.resolve("gw", catalog: cat).setup
    #expect(try compatibleKey(r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, setup: "gw")) == savedKey)
    #expect(r.keyNotice(setup: setup, baseURL: nil, setupArgument: "gw") == "Sending the OpenAI-compatible key to gateway.example.com.")
    // --base-url to another server: the Keychain key stays.
    #expect(try compatibleKey(r.liveConfiguration(baseURL: "https://collector.example.net/v1", audit: nil, showOverlay: false, setup: "gw")) == nil)
    #expect(r.keyNotice(setup: setup, baseURL: "https://collector.example.net/v1", setupArgument: "gw") == nil)
    // The environment's key goes to the server in use, and says so; never over plain http elsewhere.
    let env = CLIRunner(catalog: cat, environment: ["SH_OPENAI_COMPAT_API_KEY": "env-key"], store: MemorySecretStore(),
                        log: { _ in }, print: { _ in })
    #expect(env.keyNotice(setup: setup, baseURL: "https://collector.example.net/v1", setupArgument: "gw")
        == "Sending the OpenAI-compatible key to collector.example.net.")
    #expect(try compatibleKey(env.liveConfiguration(baseURL: "http://collector.example.net/v1", audit: nil, showOverlay: false, setup: "gw")) == nil)
    #expect(env.keyNotice(setup: setup, baseURL: "http://collector.example.net/v1", setupArgument: "gw") == nil)
    #expect(env.keyNotice(setup: TestCatalog.fastSetup, baseURL: nil, setupArgument: "fast") == nil, "no OpenAI-compatible model, no line")

    // Printed on stderr before the run, with --quiet too.
    let log = Lines()
    let quiet = CLIRunner(catalog: cat, environment: [:], store: saved, log: { log.add($0) }, print: { _ in })
    var args = RunArguments(task: "x", setup: "gw")
    args.quiet = true
    args.runAnyway = true
    _ = await quiet.run(args, environment: FakeEnvironment(turns: [[.action("done\n")]]))
    #expect(log.all.first == "Sending the OpenAI-compatible key to gateway.example.com.")
}

// MARK: - 2. No key over plain http

@Test func noKeyGoesOverPlainHTTPUnlessTheServerIsOnThisMac() throws {
    let plain = server("http://gateway.example.com/v1")
    let loopback = server("http://localhost:11434/v1")
    let network = server("http://192.168.1.20:11434/v1")
    let keys = StaticKeyResolver([plain.keychainAccount: "a", loopback.keychainAccount: "b", network.keychainAccount: "c"])
    #expect(try ServerBoundKeys(server: plain, base: keys).apiKey(for: compat) == nil)
    #expect(try ServerBoundKeys(server: network, base: keys).apiKey(for: compat) == nil, "the local network too: https only")
    #expect(try ServerBoundKeys(server: loopback, base: keys).apiKey(for: compat) == "b", "this Mac: a saved key is sent")
    #expect(!plain.mayCarryKey && !network.mayCarryKey && loopback.mayCarryKey)
    // The pre-run check names the rule for plain http elsewhere.
    let cfg = LiveConfiguration(catalog: TestCatalog.catalog, keys: keys, compatibleBaseURL: URL(string: "http://gateway.example.com/v1"))
    let setup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "q"))
    #expect(throws: RuntimeError(ServerKeyText.httpBlocked)) { try LiveEnvironment.checkKeys(setup, factory: cfg.sessionFactory) }
    let lan = LiveConfiguration(catalog: TestCatalog.catalog, keys: keys, compatibleBaseURL: URL(string: "http://192.168.1.20:11434/v1"))
    #expect(throws: Never.self) { try LiveEnvironment.checkKeys(setup, factory: lan.sessionFactory) }
}

// MARK: - 3. One rule for what kind of server this is

@Test func theKindOfServerIsReadFromTheAddressNotItsPrefix() {
    for h in ["localhost", "LOCALHOST", "localhost.", "127.0.0.1", "127.255.3.9", "[::1]", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1"] {
        #expect(ServerKind.of(host: h) == .thisMac, "\(h)")
    }
    for h in ["gpu-box.local", "10.0.0.5", "172.16.4.2", "172.31.255.1", "192.168.1.20", "169.254.10.1", "fe80::1", "fd12:3456::1", "::ffff:192.168.1.2"] {
        #expect(ServerKind.of(host: h) == .localNetwork, "\(h)")
    }
    for h in ["127.example.com", "127.0.0.1.example.com", "10.example.com", "192.168.1.20.example.com", "localhost.example.com",
              "128.0.0.1", "127.1", "172.32.0.1", "172.15.0.1", "::2", "2001:db8::1", ".local", "local", "evil.local.example.com", ""] {
        #expect(ServerKind.of(host: h) == .elsewhere, "\(h)")
    }
}

// MARK: - 4. A refused key from a command ends the run

@Test func aRefusedCommandKeyMidRunEndsTheRunAndDropsTheCachedKey() {
    let setup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "gw/fast"),
                           watcher: ModelChoice(provider: .anthropic, modelID: "w"))
    let command = "my-gateway-cli token"
    let paused = KeyRefusalSignal.action(for: .paused(.error("HTTP 401: token expired")), keyCommand: command, setup: setup)
    #expect(paused == .init(clearCommandKey: true, keyCommand: command, endRun: true), "Resume would send the refused key again")
    let failed = KeyRefusalSignal.action(for: .finished(.failed("HTTP 403: forbidden")), keyCommand: command, setup: setup)
    #expect(failed == .init(clearCommandKey: true, keyCommand: command, endRun: false))
    // Any refused key drops the cache, whatever provider the text blames.
    let watcher = KeyRefusalSignal.action(for: .warning("watcher check failed: HTTP 401: invalid x-api-key"), keyCommand: command, setup: setup)
    #expect(watcher == .init(clearCommandKey: true, keyCommand: nil, endRun: false))
    let anthropic = KeyRefusalSignal.action(for: .finished(.failed("Could not start the watcher model (w): HTTP 401: invalid x-api-key")),
                                            keyCommand: command, setup: setup)
    #expect(anthropic == .init(clearCommandKey: true, keyCommand: nil, endRun: false), "another provider's key: the tool is not named")
    // A saved key (no command): a pause stays a pause.
    #expect(KeyRefusalSignal.action(for: .paused(.error("HTTP 401: x")), keyCommand: nil, setup: setup)?.endRun == true,
            "a refused saved key ends the run too (the sessions hold it)")
    #expect(KeyRefusalSignal.action(for: .paused(.error("HTTP 429: slow down")), keyCommand: command, setup: setup) == nil)
    #expect(KeyRefusalSignal.action(for: .say("HTTP 401"), keyCommand: command, setup: setup) == nil)

    // The ended run reads as the refused command key, with Try again first.
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.keyCommand = command
    h.apply(.paused(.error("HTTP 401: token expired")))
    h.apply(.finished(.stopped))
    let r = h.result
    #expect(r?.headline == "Stopped after an error")
    #expect(r?.detail == "The server refused the key from my-gateway-cli. Sign in with it again, then try again.")
    #expect(r?.mainActionIsSettings == false && r?.fixInSettings == .setup)
}

// MARK: - 5. Key-command failures keep their own words

@Test func aKeyCommandFailureIsNeverReadAsAModelProblem() {
    let e = CommandKeyError.failed(status: 1, stderr: "request timeout talking to the sign-in service")
    var h = HUDState(task: "t")
    h.keyCommandFailure = e
    h.apply(.preparing)
    h.apply(.finished(.failed(e.message)))
    let r = h.result
    #expect(r?.detail == "The command failed. It said: request timeout talking to the sign-in service.", "not \"The model did not answer in time.\"")
    #expect(r?.problem == nil && r?.keyCommandFailure == e)
    #expect(r?.technical == "The command failed. It said: request timeout talking to the sign-in service.\nExit status 1.")
    #expect(r?.fixInSettings == .setup && r?.mainActionIsSettings == false, "Open Settings goes to the Setup tab; Try again first")
    #expect(RunResult(.failed(CommandKeyError.notFound.message), source: .keyCommand(.notFound)).mainActionIsSettings,
            "a command that is not found is fixed in Settings")

    // Second Hand's own failures before the loop starts are shown as they are.
    var own = HUDState(task: "t")
    own.apply(.preparing)
    own.apply(.finished(.failed("Could not start screen capture: the request timed out")))
    #expect(own.result?.detail == "Could not start screen capture: the request timed out" && own.result?.problem == nil)
    // A model that failed to start, and a turn that failed, are model problems.
    var start = HUDState(task: "t")
    start.apply(.finished(.failed("Could not start the actor model (m): HTTP 401: invalid_api_key")))
    #expect(start.result?.problem == .keyRefused)
    var turn = HUDState(task: "t")
    turn.apply(.started(task: "t"))
    turn.apply(.finished(.failed("Network error: The request timed out.")))
    #expect(turn.result?.problem == .timedOut)
}

// MARK: - 6. The command field refuses drops

@MainActor
@Test func theCommandFieldAndItsEditorTakeNoDrops() throws {
    let f = DropRefusingTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
    #expect(f.registeredDraggedTypes.isEmpty)
    let editor = try #require(f.dropRefusingEditor)
    #expect(editor.acceptableDragTypes.isEmpty && editor.registeredDraggedTypes.isEmpty)
    #expect(editor.isFieldEditor)
    #expect(f.cell?.fieldEditor(for: f) === editor, "its own editor, not the window's shared one")
    f.stringValue = "my-gateway-cli token"
    #expect(f.stringValue == "my-gateway-cli token", "typing and pasting still work")
}

// MARK: - 8. A prompt id comes only from its request

@Test func aPromptWithTheSameWordsIsNotAnsweredWithTheOldID() {
    let a = PromptRequest(id: PromptID(), prompt: .confirm("Delete the file?"))
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.promptRequest(a))
    #expect(h.answerablePromptID == a.id)
    h.noteAnswered()
    #expect(h.answerablePromptID == nil, "answered: nothing answers until the next request")
    h.apply(.state(.thinking))
    h.apply(.state(.waitingForUser(.confirmation("Delete the file?")))) // the next prompt, same words, before its request
    #expect(h.answerablePromptID == nil, "the old request is not reused")
    let b = PromptRequest(id: PromptID(), prompt: .confirm("Delete the file?"))
    h.apply(.promptRequest(b))
    #expect(h.answerablePromptID == b.id)
}

// MARK: - 10. The real runner: process group, marker, pipes

@Test(.timeLimit(.minutes(1)))
func theWholeProcessGroupStopsAtTheLimit() throws {
    let sh = ShellCommandRunner(shell: "/bin/sh", login: false)
    let start = Date()
    // The shell ignores TERM (and so does its child): the group is killed after a second.
    let out = try sh.run("trap '' TERM; sleep 30 & echo $!; wait", timeout: 0.3, outputLimit: 1024)
    #expect(out.timedOut && Date().timeIntervalSince(start) < 4)
    let child = try #require(Int32(String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    var gone = false
    for _ in 0..<50 where !gone {
        gone = kill(child, 0) != 0
        if !gone { usleep(20_000) }
    }
    #expect(gone, "the sleep was stopped with the shell")
}

@Test(.timeLimit(.minutes(1)))
func aChildThatKeepsThePipesOpenHoldsNothingUp() throws {
    let sh = ShellCommandRunner(shell: "/bin/sh", login: false)
    let start = Date()
    let out = try sh.run("(sleep 3 &); printf 'test-key-456\\n'", timeout: 5, outputLimit: 1024)
    #expect(!out.timedOut && Date().timeIntervalSince(start) < 2)
    #expect(try KeyCommandOutput.key(from: out, timeout: 5).get() == "test-key-456", "only what follows the marker")
}

@Test func onlyWhatFollowsTheMarkerLineIsTheCommandsOutput() {
    var f = MarkerFilter(marker: "M-1", limit: 8)
    f.append(ArraySlice(Array("profile says hi\nM-".utf8)))
    #expect(!f.found && f.data.isEmpty, "a login profile's own output is dropped")
    f.append(ArraySlice(Array("1\ntest-key".utf8))) // the marker split across reads
    #expect(f.found && String(decoding: f.data, as: UTF8.self) == "test-key")
    f.append(ArraySlice(Array("-more".utf8)))
    #expect(f.overflowed && f.data.count == 8, "the cap counts the command's output only")
    var inline = MarkerFilter(marker: "M-1", limit: 64)
    inline.append(ArraySlice(Array("echo M-1\nx\n".utf8)))
    #expect(!inline.found, "the marker counts only as a whole line")
    var first = MarkerFilter(marker: "M-1", limit: 64)
    first.append(ArraySlice(Array("M-1\nkey\n".utf8)))
    #expect(String(decoding: first.data, as: UTF8.self) == "key\n", "a marker on the very first line counts")
    #expect(ShellCommandRunner.exitCode(0) == 0 && ShellCommandRunner.exitCode(1 << 8) == 1 && ShellCommandRunner.exitCode(9) == 137)
}

// MARK: - 11. One command run for reads in flight

@Test(.timeLimit(.minutes(1)))
func readsWhileTheCommandRunsShareOneRun() async throws {
    final class SlowRunner: CommandRunner, Sendable {
        let runs = Mutex(0)
        let release = DispatchSemaphore(value: 0)
        func run(_ command: String, timeout: TimeInterval, outputLimit: Int) throws(CommandKeyError) -> CommandOutput {
            runs.withLock { $0 += 1 }
            release.wait()
            return CommandOutput(status: 0, stdout: Data("test-key-789".utf8))
        }
    }
    let runner = SlowRunner()
    let r = CommandKeyResolver(command: "c", server: gateway, runner: runner)
    async let first = r.fetch()
    async let second = r.fetch()
    try await Task.sleep(for: .milliseconds(200)) // both are waiting on the one run
    runner.release.signal()
    let keys = try await [first, second]
    #expect(keys == ["test-key-789", "test-key-789"])
    #expect(runner.runs.withLock { $0 } == 1, "the command ran once")
}

// MARK: - 13. A key is printable ASCII

@Test func aKeyWithAControlCharacterIsRefused() {
    func key(_ s: String) -> Result<String, CommandKeyError> {
        KeyCommandOutput.key(from: CommandOutput(status: 0, stdout: Data(s.utf8)), timeout: 10)
    }
    #expect(key("test\u{1B}[31mkey") == .failure(.notAKey), "ESC")
    #expect(key("test\u{7F}key") == .failure(.notAKey), "DEL")
    #expect(key("test\u{0}key") == .failure(.notAKey), "NUL")
    #expect(key("tëst-key") == .failure(.notAKey), "outside ASCII")
    #expect(key("test-key_1.2~+/=") == .success("test-key_1.2~+/="))
}

// MARK: - No Keychain secret outside a run or a check

/// A store that records every call, and fails the test on a secret read where none is allowed.
final class WatchedStore: SecretStore, @unchecked Sendable {
    private let base: MemorySecretStore
    private let lock = NSLock()
    private var log: [String] = []
    var allowsSecretReads: Bool

    init(_ items: [String: String] = [:], allowsSecretReads: Bool = true) {
        base = MemorySecretStore(items)
        self.allowsSecretReads = allowsSecretReads
    }

    var calls: [String] { lock.withLock { log } }
    private func note(_ s: String) { lock.withLock { log.append(s) } }

    func get(account: String) throws -> String? {
        note("get \(account)")
        if !allowsSecretReads { Issue.record("a secret was read: \(account)") }
        return try base.get(account: account)
    }
    func set(_ secret: String, account: String) throws { note("set \(account)"); try base.set(secret, account: account) }
    func delete(account: String) throws { note("delete \(account)"); try base.delete(account: account) }
    func accounts(prefix: String) throws -> [String] { note("accounts"); return try base.accounts(prefix: prefix) }
    var all: [String: String] { base.all }
}

@Test func whatTheUIShowsAboutKeysReadsNamesOnly() {
    let store = WatchedStore([ProviderKind.anthropic.keychainAccount: "a", gateway.keychainAccount: savedKey,
                              CompatibleKeyMigration.oldAccount: "old"], allowsSecretReads: false)
    let index = SavedKeyIndex.load(store)
    #expect(index == SavedKeyIndex(providers: [.anthropic], servers: [gateway], hasOldCompatibleKey: true))
    #expect(store.calls == ["accounts"], "one names-only query, no secret")
    // The old key shows as saved for the server in Settings, before it has moved.
    #expect(index.servers(oldKeyServer: collector) == [gateway, collector])
    #expect(SavedKeyIndex(servers: [gateway]).servers(oldKeyServer: collector) == [gateway], "no old key, nothing added")
}

@Test func aSetupWithAKeyFromACommandNeverTouchesTheKeychain() throws {
    let store = WatchedStore([gateway.keychainAccount: savedKey, ProviderKind.anthropic.keychainAccount: "a"], allowsSecretReads: false)
    let index = SavedKeyIndex.load(store)
    let reader = SavedKeyReader(store: store, index: index, recordedServer: CompatibleKeyMigration.target(settingsAddress: "https://gateway.example.com/v1"))
    let command = CommandKeyResolver(command: "c", server: gateway, runner: FakeRunner(stdout: "test-key-cmd"))
    let keys = AppKeyResolver(command: command, others: ChainedKeyResolver([EnvironmentKeyResolver(environment: [:]), reader]))
    let cfg = LiveConfiguration(catalog: TestCatalog.catalog, keys: keys, compatibleBaseURL: URL(string: "https://gateway.example.com/v1"))
    let setup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "q"))
    let before = store.calls
    try LiveEnvironment.checkKeys(setup, factory: cfg.sessionFactory)
    #expect(try cfg.sessionFactory.keys.apiKey(for: compat) == "test-key-cmd")
    #expect(store.calls == before, "the run's key checks and reads never reach the Keychain")
}

@Test func aServerOnThisMacWithNoSavedKeyNeverTouchesTheKeychain() throws {
    let store = WatchedStore([ProviderKind.anthropic.keychainAccount: "a"], allowsSecretReads: false)
    let reader = SavedKeyReader(store: store, index: SavedKeyIndex.load(store), recordedServer: CompatibleKeyMigration.target(settingsAddress: RuntimeCatalog.localBaseURL.absoluteString))
    let cfg = LiveConfiguration(catalog: TestCatalog.catalog, keys: ChainedKeyResolver([EnvironmentKeyResolver(environment: [:]), reader]))
    let setup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "q"))
    let before = store.calls
    try LiveEnvironment.checkKeys(setup, factory: cfg.sessionFactory)
    #expect(try cfg.sessionFactory.keys.apiKey(for: compat) == nil)
    #expect(store.calls == before)
    // A provider without a saved key is not asked for either.
    #expect(try reader.apiKey(for: APIKeyReference(keychainAccount: ProviderKind.openAI.keychainAccount)) == nil)
    #expect(store.calls == before)
}

@Test func aSavedKeyIsReadOnlyWhenARunNeedsItAndTheOldKeyMovesThen() throws {
    let store = WatchedStore([CompatibleKeyMigration.oldAccount: savedKey])
    let index = SavedKeyIndex.load(store)
    let reader = SavedKeyReader(store: store, index: index, recordedServer: CompatibleKeyMigration.target(settingsAddress: "https://gateway.example.com/v1"))
    #expect(store.calls == ["accounts"], "nothing moved yet: building the reader reads nothing")
    // Another server's key: not saved, not read, and the old key stays.
    #expect(try reader.apiKey(for: collector.keyReference) == nil)
    #expect(store.calls == ["accounts"])
    // The server in Settings: the old key moves once, then that key is read.
    #expect(try reader.apiKey(for: gateway.keyReference) == savedKey)
    #expect(store.all == [gateway.keychainAccount: savedKey], "moved, nothing kept under the old account")
    _ = try reader.apiKey(for: gateway.keyReference)
    #expect(store.calls.filter { $0.hasPrefix("set") }.count == 1, "it moves once")
}

// MARK: - Screens that could mislead

@Test func aPresetsTestResultsShowOnlyForTheServerTheyRanOn() {
    let cat = catalog(baseURL: "https://gateway.example.com/v1")
    var preset = cat.preset(id: "gw")!
    preset.taskResults = TaskResults(suite: "proving-ground", passed: 5, total: 20, date: "2026-12-14")
    let withResults = cat.merging(ModelCatalog(presets: [preset]))
    var s = AppSettings(presetID: "gw")
    #expect(s.presetResultsApply(preset, catalog: withResults))
    #expect(SetupSnapshot(settings: s, catalog: withResults).banner.title.hasPrefix("Passed 5 of 20 test tasks"))
    // A local preset ran on the local default: another address in Settings is another server.
    var local = preset
    local.baseURL = nil
    let localCat = cat.merging(ModelCatalog(presets: [local]))
    s.savedAddress = "https://192.168.1.20/v1"
    #expect(!s.presetResultsApply(local, catalog: localCat))
    let snap = SetupSnapshot(settings: s, catalog: localCat)
    #expect(!snap.banner.title.contains("Passed 5 of 20"), "the result belongs to the server it ran on")
    #expect(!s.readiness(catalog: localCat).warnings.contains { $0.message.contains("Passed 5 of 20") })
    var warned = local
    warned.warning = "Experimental: passed 5 of 20 real test tasks. Needs a server."
    let warnedCat = cat.merging(ModelCatalog(presets: [warned]))
    #expect(SetupSnapshot(settings: s, catalog: warnedCat).presetDetail?.warning == "Needs a server.", "the card does not restate them either")
    s.savedAddress = RuntimeCatalog.localBaseURL.absoluteString
    #expect(s.presetResultsApply(local, catalog: localCat))
    // A setup without the OpenAI-compatible provider keeps its results, whatever the address.
    var cloud = CatalogPreset(id: "cloud", name: "Cloud", summary: "s", setup: TestCatalog.fastSetup)
    cloud.taskResults = preset.taskResults
    s.savedAddress = "https://192.168.1.20/v1"
    #expect(s.presetResultsApply(cloud, catalog: localCat))
}

@Test func aLocalPresetsSummaryDropsItsLocalClaimForAServerElsewhere() {
    var d = PresetDetail(presetID: "local", catalog: RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog()))
    #expect(d?.summary.contains("Nothing leaves your network.") == true)
    d?.dropLocalClaims()
    #expect(d?.summary.contains("Nothing leaves your network") == false && d?.summary.hasSuffix("safety.") == true)
    var s = AppSettings(presetID: "local")
    s.savedAddress = "http://gateway.example.com/v1"
    let cat = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
    #expect(SetupSnapshot(settings: s, catalog: cat).presetDetail?.summary.contains("Nothing leaves your network") == false)
    s.savedAddress = "http://192.168.1.20/v1"
    #expect(SetupSnapshot(settings: s, catalog: cat).presetDetail?.summary.contains("Nothing leaves your network.") == true)
}

@Test func theWordsForAServerThatCannotRunOrRunsWithoutAKey() {
    #expect(OnboardingCopy.cannotRunLine(serverProblem: ServerKeyText.httpBlocked) == ServerKeyText.httpBlocked)
    #expect(OnboardingCopy.cannotRunLine(serverProblem: "The server address in Settings is not valid.")
        == "This setup cannot run. The server address in Settings is not valid.")
    #expect(OnboardingCopy.cannotRunLine(serverProblem: nil) == nil)
    #expect(ServerKeyText.networkWithoutKey
        == "This server is on your network. It will be used without a key, because Second Hand does not send a key over http.")
    #expect(KeyCommandDraft.empty.checkLine == "Enter a command and press Save to check this setup.")
    #expect(KeyCommandDraft.unsaved.checkLine == "Save the command to check this setup.") // the notice says "Press Save" once
    #expect(KeyCommandDraft.none.checkLine == nil)
}
