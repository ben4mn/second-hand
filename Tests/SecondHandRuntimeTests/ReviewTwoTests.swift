import Foundation
import SecondHandProtocol
import SecondHandProviders
import Security
import Testing
@testable import SecondHandRuntime

// The second independent review: the environment key, the time limit, the old key, the
// marker line, the stderr filter and the small items. Fakes only, except the runner
// tests, which run real shells without the user's profile.

private let compat = APIKeyReference(keychainAccount: ProviderKind.openAICompatible.keychainAccount)
private func binding(_ s: String) -> ServerBinding { ServerBinding(URL(string: s)!)! }
private let gatewayServer = binding("https://gateway.example.com/v1")
private let envKey = "test-env-key-41c2"

private func gatewayCatalog(baseURL: String? = "https://gateway.example.com/v1") -> ModelCatalog {
    let gw = ModelChoice(provider: .openAICompatible, modelID: "gw/fast")
    return TestCatalog.catalog.merging(ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: "gw/fast", displayName: "Gateway Fast", vision: true, firstTokenMs: 600, grounding: .B),
    ], presets: [
        CatalogPreset(id: "gw", name: "My Gateway", summary: "s", setup: ModelSetup(actor: gw), baseURL: baseURL),
    ]))
}

private func cli(_ env: [String: String], store: MemorySecretStore = MemorySecretStore(), catalog: ModelCatalog = gatewayCatalog(),
                 log: Lines = Lines()) -> CLIRunner {
    CLIRunner(catalog: catalog, environment: env, store: store, log: { log.add($0) }, print: { _ in })
}

// MARK: - 1. The environment key belongs to the server the same person named

@Test(.timeLimit(.minutes(1)))
func theEnvironmentKeyDoesNotFollowASetupToAnotherServer() async throws {
    let cat = gatewayCatalog()
    let setup = try SetupResolver.resolve("gw", catalog: cat).setup
    let r = cli(["SH_OPENAI_COMPAT_API_KEY": envKey])
    let refusal = "This setup sends to https://gateway.example.com:443. The key in SH_OPENAI_COMPAT_API_KEY was not sent, because you did not name that server. Add --base-url https://gateway.example.com/v1 to confirm."
    #expect(r.environmentKeyRefusal(setup: setup, baseURL: nil, setupArgument: "gw") == refusal)
    #expect(try r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, setup: "gw").sessionFactory.keys.apiKey(for: compat) == nil,
            "the key is never offered to that server")
    #expect(r.keyNotice(setup: setup, baseURL: nil, setupArgument: "gw") == nil)
    // Named with --base-url or SH_OPENAI_COMPAT_BASE_URL: it goes there.
    #expect(r.environmentKeyRefusal(setup: setup, baseURL: "https://gateway.example.com/v1", setupArgument: "gw") == nil)
    #expect(try r.liveConfiguration(baseURL: "https://gateway.example.com/v1", audit: nil, showOverlay: false, setup: "gw")
        .sessionFactory.keys.apiKey(for: compat) == envKey)
    let named = cli(["SH_OPENAI_COMPAT_API_KEY": envKey, "SH_OPENAI_COMPAT_BASE_URL": "https://gateway.example.com/v1"])
    #expect(named.environmentKeyRefusal(setup: setup, baseURL: nil, setupArgument: "gw") == nil)
    // Neither: the default address, which a setup without its own address uses.
    let local = cli(["SH_OPENAI_COMPAT_API_KEY": envKey], catalog: gatewayCatalog(baseURL: nil))
    #expect(local.environmentKeyRefusal(setup: setup, baseURL: nil, setupArgument: "gw") == nil)
    #expect(cli([:]).environmentKeyRefusal(setup: setup, baseURL: nil, setupArgument: "gw") == nil, "no key in the environment: nothing to refuse")

    // A run stops before any request, with the message and a non-zero exit.
    let log = Lines()
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    var args = RunArguments(task: "x", setup: "gw")
    args.runAnyway = true
    let code = await cli(["SH_OPENAI_COMPAT_API_KEY": envKey], log: log).run(args, environment: env)
    #expect(code != 0 && env.makeCount == 0)
    #expect(log.all.contains("secondhand: " + refusal))
    // check-setup --measure too.
    var check = CheckArguments(setup: "gw")
    check.measure = true
    let checkLog = Lines()
    #expect(await cli(["SH_OPENAI_COMPAT_API_KEY": envKey], log: checkLog).checkSetup(check) != 0)
    #expect(checkLog.all.contains("secondhand: " + refusal))
}

// MARK: - 2. The whole group is killed at the time limit

@Test(.timeLimit(.minutes(1)))
func atTheLimitTheGroupIsKilledEvenAfterTheShellIsGone() throws {
    let sh = ShellCommandRunner(shell: "/bin/sh", login: false)
    let out = try sh.run("sh -c \"trap '' TERM; sleep 47.31\"; echo done", timeout: 0.5, outputLimit: 1024)
    #expect(out.timedOut)
    var alive = true
    for _ in 0..<100 where alive {
        alive = pgrepAlive("sleep 47.31")
        if alive { usleep(20_000) }
    }
    #expect(!alive, "no sleep is left behind")
}

// MARK: - 3. The old key is never bound to the default address

@Test func theOldKeyIsNeverBoundToTheDefaultAddress() throws {
    let old = MemorySecretStore([CompatibleKeyMigration.oldAccount: envKey])
    #expect(CompatibleKeyMigration.target(settingsAddress: RuntimeCatalog.localBaseURL.absoluteString) == nil)
    #expect(CompatibleKeyMigration.target(settingsAddress: "") == nil, "unset")
    #expect(CompatibleKeyMigration.target(settingsAddress: "http://localhost:11434/v1/") == nil, "the default, spelled another way")
    #expect(CompatibleKeyMigration.target(settingsAddress: "https://gateway.example.com/v1") == gatewayServer)
    #expect(CompatibleKeyMigration.run(store: old, recordedServer: CompatibleKeyMigration.target(settingsAddress: RuntimeCatalog.localBaseURL.absoluteString)) == .needsServer)
    #expect(old.all == [CompatibleKeyMigration.oldAccount: envKey], "left where it is, unbound")
    // A run against the default server neither moves nor sends it.
    let reader = SavedKeyReader(store: old, index: SavedKeyIndex.load(old),
                                recordedServer: CompatibleKeyMigration.target(settingsAddress: RuntimeCatalog.localBaseURL.absoluteString))
    let local = binding(RuntimeCatalog.localBaseURL.absoluteString)
    #expect(try reader.apiKey(for: local.keyReference) == nil)
    #expect(old.all == [CompatibleKeyMigration.oldAccount: envKey])
    #expect(SavedKeyIndex.load(old).servers(oldKeyServer: CompatibleKeyMigration.target(settingsAddress: RuntimeCatalog.localBaseURL.absoluteString)).isEmpty)
    // The person picks its server: it moves there, nothing is kept under the old account.
    #expect(CompatibleKeyMigration.move(store: old, to: "https://gateway.example.com/v1") == .success(.moved(gatewayServer)))
    #expect(old.all == [gatewayServer.keychainAccount: envKey])
    // The same rules as anywhere else.
    let again = MemorySecretStore([CompatibleKeyMigration.oldAccount: envKey])
    #expect(CompatibleKeyMigration.move(store: again, to: "http://gateway.example.com/v1") == .failure(.init(ServerKeyText.httpRefusal)))
    #expect(CompatibleKeyMigration.move(store: again, to: "gateway") == .failure(.init(ServerAddressError(source: .settings, text: "gateway").message)))
    #expect(again.all == [CompatibleKeyMigration.oldAccount: envKey])
}

@Test func theCLISaysWhatToDoWhenOnlyTheOldUnboundKeyExists() throws {
    let cat = gatewayCatalog()
    let setup = try SetupResolver.resolve("gw", catalog: cat).setup
    let old = MemorySecretStore([CompatibleKeyMigration.oldAccount: envKey])
    let r = cli([:], store: old)
    #expect(r.unboundOldKeyMessage(setup: setup, baseURL: nil, setupArgument: "gw")
        == "No OpenAI-compatible key is saved for gateway.example.com. An earlier version of the app saved one that is not tied to a server, and the command line does not use it. Open the app once and choose its server on the API Keys tab, or pass the key in SH_OPENAI_COMPAT_API_KEY with --base-url https://gateway.example.com/v1.")
    #expect(try r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, setup: "gw").sessionFactory.keys.apiKey(for: compat) == nil,
            "it never reads the unbound key")
    let bound = MemorySecretStore([CompatibleKeyMigration.oldAccount: "old", gatewayServer.keychainAccount: envKey])
    #expect(cli([:], store: bound).unboundOldKeyMessage(setup: setup, baseURL: nil, setupArgument: "gw") == nil, "a key is bound to this server")
    #expect(cli([:]).unboundOldKeyMessage(setup: setup, baseURL: nil, setupArgument: "gw") == nil, "no old key")
}

// MARK: - 4. A newline before the marker

@Test(.timeLimit(.minutes(1)))
func aProfileWithoutAFinalNewlineCannotHideTheKey() throws {
    let home = FileManager.default.temporaryDirectory.appending(path: "sh-profile-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try Data("printf 'Welcome'\n".utf8).write(to: home.appending(path: ".zprofile"))
    let env = ["HOME": home.path, "ZDOTDIR": home.path, "PATH": "/usr/bin:/bin"]
    let zsh = ShellCommandRunner(shell: "/bin/zsh", login: true, environment: env)
    let out = try zsh.run("printf 'test-key-987\\n'", timeout: 5, outputLimit: 1024)
    #expect(try KeyCommandOutput.key(from: out, timeout: 5).get() == "test-key-987")
}

// MARK: - 5. The stderr filter

@Test func theStderrFilterKeepsWordsAndHidesSecrets() {
    for readable in ["could not connect to gateway.example.local", "/Users/ben/.config/gw/credentials.json",
                     "(ExpiredTokenException)", "my-gateway-cli-token-helper", "error: not signed in", "exit status 127",
                     "HTTP 401 from gateway.example.com:8443", "run my-gateway-cli login first"] {
        #expect(SecretRedaction.hide(readable) == readable, "\(readable)")
    }
    let hidden: [(String, String)] = [
        ("key sk-1234567890abcdef rejected", "sk-1234567890abcdef"),
        ("got AbCdEfGhIjKl%2FMnOpQrStUv%3D%3D back", "AbCdEfGhIjKl"),
        ("login user:hunter2secretpw failed", "hunter2secretpw"),
        ("token=Pl4inW0rdX", "Pl4inW0rdX"),
        ("api_key=abc123XYZ", "abc123XYZ"),
        ("secret=s3cr3tValue", "s3cr3tValue"),
        ("password=LetMe1nNow", "LetMe1nNow"),
        ("Authorization: Bearer abc.def", "abc.def"),
        ("Authorization: Basic dXNlcjpwYXNz", "dXNlcjpwYXNz"),
        ("fetch https://alice:pw1@gateway.example.com/v1 failed", "alice:pw1"),
        ("token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.c2lnbmF0dXJlLXRlc3Q expired", "eyJhbGci"),
        ("session " + String(repeating: "deadbeef", count: 4) + " invalid", "deadbeefdeadbeef"),
    ]
    for (text, secret) in hidden {
        let shown = SecretRedaction.hide(text)
        #expect(!shown.contains(secret) && shown.contains("[hidden]"), "\(text) -> \(shown)")
    }
    // An exact copy of what the command printed on stdout.
    let printed = "plainwordkey"
    #expect(SecretRedaction.hide("rejected plainwordkey", printed: printed) == "rejected [hidden]")
    let out = CommandOutput(status: 1, stdout: Data("plainwordkey\n".utf8), stderr: Data("the key plainwordkey was refused".utf8))
    if case .failure(.failed(_, let shown)) = KeyCommandOutput.key(from: out, timeout: 10) {
        #expect(!shown.contains(printed))
    } else {
        Issue.record("not refused")
    }
}

// MARK: - 6. Listing asks for names only

@Test func theListQueryAsksForAttributesAndNeverForData() {
    let q = KeychainStore.listQuery(service: "test.service")
    #expect(q[kSecReturnAttributes as String] as? Bool == true)
    #expect(q[kSecReturnData as String] == nil, "no secret data")
    #expect(q[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String)
}

// MARK: - 7. A key only for an address that round-trips

@Test func aKeyIsRefusedForAnAddressThatDoesNotRoundTrip() throws {
    let odd = try #require(URL(string: "https://gate%7Cway.example.com/v1").flatMap(ServerBinding.init))
    #expect(!odd.roundTrips)
    #expect(gatewayServer.roundTrips)
    #expect(ServerKeyText.cannotHoldKey.hasPrefix("This address cannot have a saved key"))
    // Saved accounts are listed by their raw names, so none can become invisible.
    let store = MemorySecretStore(["\(ServerBinding.accountPrefix)https://gate|way.example.com:443": "x", gatewayServer.keychainAccount: "y"])
    let index = SavedKeyIndex.load(store)
    #expect(index.compatibleAccounts.count == 2)
    #expect(index.compatibleAccounts.contains { $0.server == nil && $0.name == "https://gate|way.example.com:443" })
}

// MARK: - 8. Legacy key commands are dropped

@Test func keyCommandsSavedBeforeSaveExistedAreDropped() {
    let decoded = AppSettings.boundKeyCommands(["gateway.example.com": "old", "gateway.example.com:8443": "old",
                                                "https://gateway.example.com:443": "my-gateway-cli token"])
    #expect(decoded == ["https://gateway.example.com:443": "my-gateway-cli token"])
}

// MARK: - 9. The login shell

@Test func onlyShCompatibleShellsAndFishRunAsTheLoginShell() {
    let fm = FileManager.default
    for s in ["/bin/zsh", "/bin/bash", "/bin/sh", "/bin/dash", "/bin/ksh"] where fm.isExecutableFile(atPath: s) {
        #expect(ShellCommandRunner.userShell(["SHELL": s]) == s, "\(s)")
    }
    #expect(ShellCommandRunner.loginShell(forPath: "/opt/homebrew/bin/fish") == "/opt/homebrew/bin/fish")
    for s in ["/bin/tcsh", "/bin/csh", "/usr/local/bin/xonsh", "/usr/local/bin/nu"] {
        #expect(ShellCommandRunner.loginShell(forPath: s) == "/bin/zsh", "\(s)")
    }
}

// MARK: - 10. The app's missing-key message

@Test func theAppsMissingKeyMessageNamesNoEnvironmentVariable() {
    let setup = TestCatalog.fastSetup
    let app = LiveConfiguration(catalog: TestCatalog.catalog, keys: StaticKeyResolver([:]))
    #expect(throws: RuntimeError("No API key for Anthropic. Add one in Settings.")) {
        try LiveEnvironment.checkKeys(setup, factory: app.sessionFactory, advice: app.missingKeyAdvice)
    }
    let cliConfig = cli([:]).liveConfiguration(baseURL: nil, audit: nil, showOverlay: false)
    #expect(throws: RuntimeError("No API key for Anthropic. Add one in Settings, or set ANTHROPIC_API_KEY.")) {
        try LiveEnvironment.checkKeys(setup, factory: cliConfig.sessionFactory, advice: cliConfig.missingKeyAdvice)
    }
}

// MARK: - 11. A refused saved key ends the run too

@Test func aRunPausedOnARefusedSavedKeyEnds() {
    let setup = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"))
    let a = KeyRefusalSignal.action(for: .paused(.error("HTTP 401: invalid x-api-key")), keyCommand: nil, setup: setup)
    #expect(a?.endRun == true, "the sessions still hold the refused key: Resume would fail again")
    #expect(a?.keyCommand == nil)
}

// MARK: - 12. Plain http to this Mac and the local network

@Test func theAppAllowsLocalNetworkingAndNothingWider() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "App/SecondHand/Info.plist"))
    let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    let ats = try #require(plist["NSAppTransportSecurity"] as? [String: Any])
    #expect(ats.count == 1 && ats["NSAllowsLocalNetworking"] as? Bool == true)
    let yml = try String(contentsOf: root.appending(path: "project.yml"), encoding: .utf8)
    #expect(yml.contains("NSAllowsLocalNetworking: true") && !yml.contains("NSAllowsArbitraryLoads"))
}

/// True while a process whose command line contains `pattern` runs (`pgrep -f`).
private func pgrepAlive(_ pattern: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-f", pattern]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}
