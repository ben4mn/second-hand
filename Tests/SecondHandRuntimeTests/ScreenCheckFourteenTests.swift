import Foundation
import SecondHandAgent
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandRuntime

// Screen check 14: the readiness card leads with the state, not a grade, when the setup
// cannot go; keys are named with the right article; addresses are honest about saving and
// never carry a password; a measured check belongs to its server; macOS prompts are the
// person's to answer.

private let bundled = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
private let gateway = ServerBinding(string: "https://gateway.example.com:443")

private func local(at address: String?) -> AppSettings {
    var s = AppSettings(presetID: "local")
    if let address { s.setSavedAddress(address, for: "local") }
    return s
}

// MARK: - 1. The readiness card's lead

@Test func aBlockedStateLeadsWithItsSymbolNeverAGrade() {
    // Anthropic Fast is graded A; without its key the card says "Needs a key".
    var needsKey = SetupSnapshot(settings: AppSettings(presetID: "anthropic-fast"), catalog: bundled).banner
    #expect(needsKey.chipGrade == .A, "the grade is the setup's, by its name")
    needsKey.applyKeyState(missingKeys: [.anthropic], draft: .none, commandFailed: false, server: nil)
    #expect(needsKey.headline == "Needs a key")
    #expect(needsKey.lead(checking: false) == .needsKey)
    #expect(ReadinessLead.needsKey.symbol == "key.fill")

    let cannot = SetupSnapshot(settings: local(at: "http://gateway.example.com/v1"), catalog: bundled).banner
    #expect(cannot.lead(checking: false) == .cannotRun && ReadinessLead.cannotRun.symbol == "xmark.octagon.fill")
    let unknown = SetupSnapshot(settings: AppSettings(presetID: "gateway-fast"), catalog: bundled).banner
    #expect(unknown.lead(checking: false) == .cannotRun, "choose a setup: it cannot run either")

    let ready = SetupSnapshot(settings: AppSettings(presetID: "anthropic-fast"), catalog: bundled).banner
    #expect(ready.lead(checking: false) == .grade(.A), "ready: the badge as before")
    #expect(ready.lead(checking: true) == .checking && ReadinessLead.checking.symbol == "stopwatch")
    #expect(ReadinessLead.grade(.A).symbol == nil)
    // A state that keeps the setup from running outranks the running check.
    #expect(needsKey.lead(checking: true) == .needsKey)
}

// MARK: - 2. Articles

@Test func keysAreNamedWithTheRightArticle() {
    #expect(KeyName.getKey(.anthropic) == "Get an Anthropic key")
    #expect(KeyName.getKey(.openAI) == "Get an OpenAI key")
    #expect(KeyName.getKey(.gemini) == "Get a Gemini key")
    #expect(KeyStatus.needsLine([.anthropic]) == "Needs an Anthropic key.")
    #expect(KeyStatus.needsLine([.gemini]) == "Needs a Gemini key.")
}

// MARK: - 7 and 9. Addresses

@Test func aRefusedAddressSaysItWasNotSavedAndWhatAValidOneIs() {
    for text in ["not a url", "", "ftp://example.com/v1"] {
        guard case .failure(let e) = ServerAddress.parse(text, source: .settings) else { Issue.record("\(text) parsed"); continue }
        #expect(e.notSavedMessage.hasPrefix("Not saved:"), "\(text)")
        #expect(e.notSavedMessage.contains("https://gateway.example.com/v1"), "an example of a valid address")
        #expect(!e.notSavedMessage.contains("saved for this setup"), "never called saved")
    }
    // The card says Cannot run while the field holds it (the app marks the banner so).
    var b = SetupSnapshot(settings: local(at: "https://gateway.example.com/v1"), catalog: bundled).banner
    b.markCannotRun("Not saved: this is not a server address.", shown: ReadinessBanner.fixAddressLine)
    #expect(b.headline == "Cannot run" && b.subline == ReadinessBanner.fixAddressLine && !b.allowsCheck)
}

@Test(arguments: ["https://user:pw@example.com/v1", "https://user@example.com/v1", "http://:secret@localhost:11434/v1",
                  "https://a%40b:p%3Aw@gateway.example.com/v1"])
func anAddressWithAUserOrPasswordIsRefused(_ text: String) {
    for source in [ServerAddressSource.settings, .flag, .environment, .setup] {
        guard case .failure(let e) = ServerAddress.parse(text, source: source) else { Issue.record("\(text) accepted"); continue }
        #expect(e.reason == .credentials)
        #expect(e.text.isEmpty, "the secret is not kept in the error")
        #expect(e.message.contains("user name or password") && e.message.contains("key field or the key command"))
        #expect(!e.message.contains("pw") && !e.message.contains("secret"))
    }
    // The CLI flag and the environment variable go through the same parser.
    guard case .failure(let flag) = ServerAddress.resolve(flag: text) else { Issue.record("flag accepted"); return }
    #expect(flag.message.hasPrefix("--base-url has a user name or password"))
    guard case .failure(let env) = ServerAddress.resolve(environment: text) else { Issue.record("environment accepted"); return }
    #expect(env.message.hasPrefix("SH_OPENAI_COMPAT_BASE_URL has a user name or password"))
    // A setup whose saved address has one cannot run.
    let snap = SetupSnapshot(settings: local(at: text), catalog: bundled)
    #expect(snap.serverProblem?.contains("user name or password") == true)
}

@Test func anAddressWithoutCredentialsStillParses() {
    #expect(ServerAddress.parse("https://gateway.example.com/v1?team=a@b", source: .settings).isValid, "an @ in the query is not a user")
    #expect(ServerAddress.parse("http://localhost:11434/v1", source: .flag).isValid)
}

// MARK: - 8. A measured check belongs to its server

private let gatewaySetup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "qwen2.5vl:7b"))

private func check(server: String?) -> ReadinessCheckResult {
    ReadinessCheckResult(setup: gatewaySetup, actorFirstTokenP50Ms: 900, frameToFirstCommandP50Ms: 1900, groundingHits: 9,
                         groundingTargets: 10, measuredAt: Date(timeIntervalSince1970: 1_797_000_000), server: server)
}

@Test func aMeasuredCheckCountsOnlyOnTheServerItRanOn() {
    var s = local(at: "https://gateway.example.com/v1")
    s.roleOverrides = [ModelRole.actor.rawValue: gatewaySetup.actor]
    let setup = s.setup(catalog: bundled)
    s.record(ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 900, frameToFirstCommandP50Ms: 1900, groundingHits: 9,
                                  groundingTargets: 10, server: "https://gateway.example.com:443"))
    #expect(s.measuredServer(catalog: bundled) == "https://gateway.example.com:443")
    #expect(s.measured(for: setup, catalog: bundled) != nil)
    #expect(SetupSnapshot(settings: s, catalog: bundled).banner.basis.hasPrefix("Measured on this Mac"))

    // The same setup on a server on this Mac: never measured there.
    var moved = s
    moved.setSavedAddress("http://localhost:11434/v1", for: "local")
    #expect(moved.measured(for: setup, catalog: bundled) == nil)
    let banner = SetupSnapshot(settings: moved, catalog: bundled).banner
    #expect(!banner.basis.hasPrefix("Measured"), "no measured claim for another server")
    // An address that is not valid has no measurement either.
    var broken = s
    broken.setSavedAddress("not a url", for: "local")
    #expect(broken.measured(for: setup, catalog: bundled) == nil)
}

@Test func checksFromBeforeTheServerWasRecordedAreNotUsedForAServer() {
    var s = local(at: "https://gateway.example.com/v1")
    s.roleOverrides = [ModelRole.actor.rawValue: gatewaySetup.actor]
    let setup = s.setup(catalog: bundled)
    s.measuredChecks = [ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 900, frameToFirstCommandP50Ms: 1900,
                                             groundingHits: 9, groundingTargets: 10)] // an old record: no server
    #expect(s.measured(for: setup, catalog: bundled) == nil, "it may have run elsewhere: not tested")
    // A setup whose actor is on no such server keeps its old checks.
    var anthropic = AppSettings(presetID: "anthropic-fast")
    let a = anthropic.setup(catalog: bundled)
    anthropic.measuredChecks = [ReadinessCheckResult(setup: a, actorFirstTokenP50Ms: 500, frameToFirstCommandP50Ms: 900,
                                                     groundingHits: 10, groundingTargets: 10)]
    #expect(anthropic.measured(for: a, catalog: bundled) != nil)
}

@Test func oneCheckIsKeptPerServerAndOldRecordsStillDecode() throws {
    var s = AppSettings()
    s.record(check(server: "https://gateway.example.com:443"))
    s.record(check(server: "http://localhost:11434"))
    s.record(check(server: "https://gateway.example.com:443"))
    #expect(s.measuredChecks.count == 2)
    // A record written before checks named their server: the same JSON without the key.
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(check(server: "https://gateway.example.com:443"))) as? [String: Any])
    json["server"] = nil
    let decoded = try JSONDecoder().decode(ReadinessCheckResult.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.server == nil && decoded.groundingHits == 9)
}

// MARK: - 11. Step 4 with permissions off

@Test func stepFourNamesThePermissionsThatAreOff() {
    let notice = RunPreflight.notice(missing: [.screenRecording, .accessibility, .inputMonitoring], restartNeeded: [])
    #expect(notice?.text.contains("Screen Recording") == true && notice?.text.contains("Input Monitoring") == true)
    #expect(notice?.action == .openPermissions)
    #expect(OnboardingCopy.backToPermissionsTitle == "Back to permissions")
}

// MARK: - 12. Test command

@Test func aFailedCommandGetsItsNextStepOnItsOwnLine() {
    let failed = CommandKeyError.failed(status: 1, stderr: "error: not signed in")
    #expect(failed.message.hasPrefix(CommandKeyError.failedLead))
    #expect(CommandKeyError.nextStep(for: failed.message) == CommandKeyError.failedNextStep)
    #expect(CommandKeyError.failedNextStep.contains("Terminal"))
    #expect(CommandKeyError.nextStep(for: CommandKeyError.empty.message) == nil)
}

// MARK: - 6. macOS prompts in the app's words

@Test func thePromptPauseResumesWithItsOwnNoteAndTheFooterSaysIt() {
    #expect(Session.resumeNote(.targetChanged(AgentLoop.systemPromptMessage))?.contains("answered the macOS prompt") == true)
    #expect(Session.resumeNote(.targetChanged(AgentLoop.targetChangedMessage(.app)))?.contains("brought the target back") == true)
    #expect(BlockedAppsCopy.footer.contains("permission or password prompt"))
    let policy = LiveConfiguration(catalog: TestCatalog.catalog).safetyPolicy
    #expect(policy.isSystemPrompt("com.apple.UserNotificationCenter"), "the live policy has the prompt list")
}
