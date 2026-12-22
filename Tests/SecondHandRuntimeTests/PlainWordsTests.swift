import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// What the app says in plain words: the HUD's waits and retries, prompt ids, provider
// failures, untested setups, and the welcome guide's setup-dependent lines.

// MARK: - HUD: prompt identity

@Test func theHUDAnswersOnlyWithTheIDOfThePromptOnScreen() {
    var h = HUDState(task: "email Pat")
    h.apply(.started(task: "email Pat"))
    let first = PromptRequest(id: PromptID(), prompt: .confirm("Send the email?"))
    h.apply(.promptRequest(first))
    h.apply(.prompt(first.prompt))
    #expect(h.mode == .waiting(.confirm("Send the email?")))
    #expect(h.answerablePromptID == first.id)

    // The state stream can run ahead of the prompt stream: a new prompt's state change
    // arrives before its request. Its buttons have no id until the request is in.
    h.apply(.state(.acting))
    h.apply(.state(.waitingForUser(.confirmation("Delete 40 files?"))))
    #expect(h.mode == .waiting(.confirm("Delete 40 files?")))
    #expect(h.answerablePromptID == nil, "the first prompt's id never answers the second")
    let second = PromptRequest(id: PromptID(), prompt: .confirm("Delete 40 files?"))
    h.apply(.promptRequest(second))
    #expect(h.answerablePromptID == second.id)

    // A state change between a prompt's request and its state keeps the id.
    let third = PromptRequest(id: PromptID(), prompt: .question("Which file?"))
    h.apply(.promptRequest(third))
    h.apply(.state(.thinking))
    h.apply(.state(.waitingForUser(.question("Which file?"))))
    #expect(h.answerablePromptID == third.id)
    h.apply(.finished(.stopped))
    #expect(h.answerablePromptID == nil)
}

// MARK: - HUD: waits and retries in plain words

@Test func everyActivityHasAPlainWordLine() {
    #expect(SessionActivity.planning.label == "Planning")
    #expect(SessionActivity.checkingResult.label == "Checking the result")
    #expect(SessionActivity.recovering.label == "Trying another way")
    var h = HUDState(task: "rename the photos")
    h.apply(.started(task: "rename the photos"))
    h.apply(.state(.thinking))
    h.apply(.command(ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "click 1,1",
                                   command: .click(at: ActionPoint(1, 1), button: .left, count: 1))))
    for a in [SessionActivity.planning, .checkingResult, .recovering] {
        h.apply(.activity(a))
        #expect(h.subtitle == a.label && h.subtitleIsCommand, "the wait, not the stale command")
    }
    h.apply(.activity(nil))
    #expect(h.subtitle == "Clicking", "a nil activity clears the line")
}

@Test func aRetryReadsAsASlowModelUntilTheModelAnswers() {
    #expect(HUDState.isRetryWarning("Model error (network); retrying"))
    #expect(HUDState.isRetryWarning("Model error (rateLimited); retrying"))
    #expect(!HUDState.isRetryWarning("Planner unavailable"))
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.state(.thinking))
    h.apply(.warning("Model error (network); retrying"))
    #expect(h.subtitle == "The model is slow. Trying again.")
    #expect(h.warning == nil, "the technical line is not shown")
    h.apply(.turnStarted(2))
    #expect(h.subtitle == "The model is slow. Trying again.", "until the model answers")
    h.apply(.command(ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "type hi", command: .type("hi"))))
    #expect(h.subtitle == "Typing")
    h.apply(.warning("Planner unavailable"))
    #expect(h.warning == "Planner unavailable.", "other warnings still show, as sentences")
}

// MARK: - Provider failures in plain words

@Test func providerFailuresReadInPlainWords() {
    let cases: [(String, ProviderProblem?)] = [
        ("Could not start the actor model (claude-sonnet-5-5): HTTP 401: authentication_error: invalid x-api-key", .keyRefused),
        ("HTTP 403: permission_error: forbidden", .keyRefused),
        ("HTTP 429: rate_limit_error: slow down", .rateLimited),
        ("HTTP 529: overloaded_error: Overloaded", .providerTrouble),
        ("HTTP 503", .providerTrouble),
        ("overloaded_error: Overloaded", .providerTrouble),
        ("No reply from the model within 8 s", .timedOut),
        ("The model stopped sending for 20 s", .timedOut),
        ("Network error: The request timed out.", .timedOut),
        ("Network error: The Internet connection appears to be offline.", .noConnection),
        ("Network error: Could not connect to the server.", .noConnection),
        ("HTTP 400: invalid_request_error: bad image", nil),
        ("No API key for Anthropic. Add one in Settings, or set ANTHROPIC_API_KEY.", nil),
        ("Could not start the actor model (x): No API key stored for anthropic", nil),
        ("The setup has no actor model", nil),
    ]
    for (message, expected) in cases {
        #expect(ProviderProblem(message: message) == expected, "\(message)")
    }
    #expect(ProviderProblem.keyRefused.text == "The server refused the key. Check the key in Settings.")
    #expect(ProviderProblem.rateLimited.text == "The model provider is limiting requests. Try again in a moment.")
    #expect(ProviderProblem.providerTrouble.text == "The model provider is having trouble. Try again.")
    #expect(ProviderProblem.timedOut.text == "The model did not answer in time.")
    #expect(ProviderProblem.noConnection.text == "No connection to the model server.")
}

@Test func typedErrorsUseTheirKindWhenTheMessageSaysLittle() {
    #expect(ProviderProblem(ModelError(kind: .auth, message: "rejected")) == .keyRefused)
    #expect(ProviderProblem(ModelError(kind: .auth, message: "No API key stored for openai")) == nil, "a missing key was never refused")
    #expect(ProviderProblem(ModelError(kind: .rateLimited, message: "busy", retryable: true)) == .rateLimited)
    #expect(ProviderProblem(ModelError(kind: .network, message: "socket closed")) == .noConnection)
    #expect(ProviderProblem(ModelError(kind: .network, message: "timed out")) == .timedOut)
    #expect(ProviderProblem(ModelError(kind: .provider, message: "boom", retryable: true)) == .providerTrouble)
    #expect(ProviderProblem(ModelError(kind: .invalidRequest, message: "bad")) == nil)
}

@Test func aFailedResultSaysWhatToDoAndCopyKeepsTheDetail() {
    let message = "Could not start the actor model (claude-sonnet-5-5): HTTP 401: authentication_error: invalid x-api-key"
    let r = RunResult(.failed(message))
    #expect(r.headline == "Failed")
    #expect(r.detail == "The server refused the key. Check the key in Settings.")
    #expect(r.technical == message)
    #expect(r.fullText == "Failed: The server refused the key. Check the key in Settings.\n\nDetails: \(message)")
    #expect(r.oneLine == "Failed: The server refused the key. Check the key in Settings.")

    let paused = RunResult(.stopped, pausedError: "HTTP 429: rate_limit_error: slow down")
    #expect(paused.headline == "Stopped after an error")
    #expect(paused.detail == "Too many requests to the model provider (HTTP 429). Wait a minute, then try again.")

    let fromCommand = RunResult(.failed("HTTP 401: unauthorized"), keyCommand: "/opt/tools/my-gateway-cli token --profile work")
    #expect(fromCommand.detail == "The server refused the key from my-gateway-cli. Sign in with it again, then try again.")
    #expect(!fromCommand.mainActionIsSettings, "the fix is outside the app: Try again stays the main button")
    #expect(RunResult(.failed("HTTP 401: unauthorized")).mainActionIsSettings, "a saved key is fixed in Settings")

    let other = RunResult(.failed("No screen frames arrived. Check the Screen Recording permission."))
    #expect(other.detail == "No screen frames arrived. Check the Screen Recording permission." && other.technical == nil)

    var h = HUDState(task: "t")
    h.apply(.paused(.error("HTTP 503: overloaded")))
    #expect(h.pausedErrorText == "The model provider is overloaded (HTTP 503). Wait a minute, then try again.")
}

@Test func aRefusedKeyIsTracedToItsProvider() {
    let setup = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"),
                           watcher: ModelChoice(provider: .openAICompatible, modelID: "w"))
    #expect(KeyRefusal.provider(message: "Could not start the watcher model (w): HTTP 401", setup: setup) == .openAICompatible)
    #expect(KeyRefusal.provider(message: "Could not start the actor model (a): HTTP 403", setup: setup) == .anthropic)
    #expect(KeyRefusal.provider(message: "HTTP 401: bad key", setup: setup) == .anthropic, "mid-run errors are the actor's")
    #expect(KeyRefusal.provider(message: "HTTP 429", setup: setup) == nil)
}

// MARK: - Untested setups

@Test func anUntestedSetupShowsADashAndSaysItOnce() {
    let untestedModel = ModelChoice(provider: .openAICompatible, modelID: "gateway/fast")
    let cat = TestCatalog.catalog.merging(ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: "gateway/fast", displayName: "Gateway Fast", vision: true, firstTokenMs: 700, grounding: .B),
    ], presets: [CatalogPreset(id: "gw", name: "My Gateway", summary: "s", setup: ModelSetup(actor: untestedModel))]))
    let r = SetupGrader.grade(ModelSetup(actor: untestedModel), catalog: cat)
    #expect(r.untested && r.grade == .C)
    let b = ReadinessBanner(r, catalog: cat)
    #expect(b.notTested && b.chipGrade == nil, "a dash, not the C cap")
    #expect(b.title == "Not tested yet. Check this setup to see its speed and accuracy.")
    #expect(b.basis.isEmpty, "no letter, no basis line")
    #expect(!b.messages.contains { $0.contains("untested") }, "the headline says it; the banner does not repeat it")
    #expect(b.recommendationLine == "Fast One is tested and graded A.", "the switch button says why")
    #expect(CommandBarLogic.hint(banner: b, runAnyway: false, missingKeys: []) == ReadinessBanner.notTestedTitle)

    let option = SetupPicker.presets(cat).first { $0.id == "gw" }
    #expect(option?.chipGrade == nil && option?.menuTitle == "My Gateway (not tested yet)")
    #expect(SetupPicker.presets(cat).first { $0.id == "fast" }?.menuTitle == "Fast One (A)")

    let tested = ReadinessBanner(SetupGrader.grade(TestCatalog.fastSetup, catalog: cat), catalog: cat,
                                 taskResults: cat.preset(id: "fast")?.taskResults)
    #expect(tested.chipGrade == .A && tested.basis.hasPrefix("Tested:"))
    let estimated = ReadinessBanner(SetupGrader.grade(ModelSetup(actor: TestCatalog.slow), catalog: cat), catalog: cat)
    #expect(estimated.chipGrade != nil && estimated.basis == "Estimated from the model catalog")
    let blocked = ReadinessBanner(SetupGrader.grade(TestCatalog.blindSetup, catalog: cat), catalog: cat)
    #expect(blocked.chipGrade == .F, "a hard fault keeps its letter")
}

@Test func warningSentencesEndWithAFullStop() {
    #expect(ReadinessBanner.sentence("it may be slow") == "it may be slow.")
    #expect(ReadinessBanner.sentence("Done.") == "Done.")
    #expect(ReadinessBanner.sentence("Really?") == "Really?")
    let slow = ReadinessBanner(SetupGrader.grade(ModelSetup(actor: TestCatalog.slow), catalog: TestCatalog.catalog), catalog: TestCatalog.catalog)
    #expect(!slow.messages.isEmpty && slow.messages.allSatisfy { $0.hasSuffix(".") })
    #expect(PresetDetail(presetID: "slow", catalog: TestCatalog.catalog)?.warning == "slow.")
}

// MARK: - Plan before acting

@Test func planFirstReachesTheAgentOnlyWithAPlanner() throws {
    var s = AppSettings(presetID: "fast")
    #expect(!s.planFirst, "off by default")
    let withPlanner = ModelSetup(actor: TestCatalog.fast, planner: TestCatalog.slow)
    s.planFirst = true
    #expect(s.agentSettings(for: withPlanner).planFirst)
    #expect(!s.agentSettings(for: TestCatalog.fastSetup).planFirst, "no planner to wait for")
    #expect(PlanFirstSwitch.disabledReason(TestCatalog.fastSetup) == "This setup has no planner.")
    #expect(PlanFirstSwitch.disabledReason(withPlanner) == nil)
    #expect(PlanFirstSwitch.caption == "Starts slower. Can help on long tasks.")

    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"presetID":"fast"}"#.utf8))
    #expect(!old.planFirst, "older settings load with it off")
    let bad = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"presetID":"fast","planFirst":"yes"}"#.utf8))
    #expect(!bad.planFirst && bad.presetID == "fast", "a bad value does not lose the rest")
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
    #expect(back.planFirst)
}

// MARK: - The welcome guide reads the live state

@Test func theTestStepReadsTheLiveKeyState() {
    var s = AppSettings(presetID: "fast")
    s.setOverride(ModelChoice(provider: .openAICompatible, modelID: "gw"), for: .actor)
    s.savedAddress = "https://gateway.example.com/v1"
    let needed = s.providersNeedingKeys(catalog: TestCatalog.catalog)
    #expect(needed == [.openAICompatible])
    let banner = ReadinessBanner(s.readiness(catalog: TestCatalog.catalog), catalog: TestCatalog.catalog)
    func notice(_ missing: [ProviderKind]) -> String? { OnboardingCopy.testNotice(missingKeys: missing, runHint: nil, banner: banner) }

    let none = KeyStatus.missing(needed: needed, stored: [], environment: [])
    #expect(notice(none) == "Add the OpenAI-compatible key in step 3 first (Back).")
    #expect(KeyStatus.missing(needed: needed, stored: [.openAICompatible], environment: []).isEmpty, "a key saved in step 3 or already in the Keychain")
    #expect(KeyStatus.missing(needed: needed, stored: [], environment: [.openAICompatible]).isEmpty, "a key in the environment")
    #expect(KeyStatus.missing(needed: needed, stored: [], environment: [], fromCommand: [.openAICompatible]).isEmpty, "an active key command")
    #expect(notice([]) == nil)
    s.savedAddress = "http://127.0.0.1:11434/v1"
    #expect(KeyStatus.missing(needed: s.providersNeedingKeys(catalog: TestCatalog.catalog), stored: [], environment: []).isEmpty,
            "a server on this Mac needs no key")
}

@Test func theTestStepNamesAShortcutThatDoesNotWork() {
    #expect(OnboardingCopy.shortcutLine(.default, available: true) == "Afterwards, press ⌥Space anywhere to give Second Hand a task.")
    let failed = OnboardingCopy.shortcutLine(.default, available: false)
    #expect(failed == "⌥Space is not working: another app or macOS uses it. Choose another shortcut in Settings.")
}

@Test func theConnectStepIsNamedByWhatTheSetupNeeds() {
    #expect(OnboardingCopy.connectStepTitle(setupName: "My Gateway Fast", needsServer: true, keysNeeded: [.openAICompatible]) == "Connect My Gateway Fast")
    #expect(OnboardingCopy.connectStepTitle(setupName: "Anthropic Fast", needsServer: false, keysNeeded: [.anthropic]) == "Add your Anthropic key")
    #expect(OnboardingCopy.connectStepTitle(setupName: "Mixed", needsServer: false, keysNeeded: [.anthropic, .openAI]) == "Add your keys")
}

@Test func usingTheMacAfterAnAnswerReadsInPlainWords() {
    let dropped = Receipt(seq: 4, outcome: .failed(reason: LoopWording.usedTheMacReason),
                          startedAt: .now(), finishedAt: .now())
    #expect(HUDState.shows(.receipt(dropped)), "this receipt reaches the pill")
    #expect(!HUDState.shows(.receipt(Receipt(seq: 1, outcome: .ok, startedAt: .now(), finishedAt: .now()))))
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.state(.acting))
    h.apply(.receipt(dropped))
    #expect(h.subtitle == "You used the Mac, so I looked again.")
    h.apply(.command(ParsedCommand(seq: 5, frame: FrameID(2), sourceLine: "type hi", command: .type("hi"))))
    #expect(h.subtitle == "Typing", "the next command replaces it")
}

// MARK: - Second review of the renders

@Test func failingTestTasksAreTheHeadlineSaidOnceWithAHumanDate() {
    #expect(HumanDate.format("2026-12-14") == "14 Dec 2026")
    #expect(HumanDate.format("soon") == "soon")
    let tasks = TaskResults(suite: "t", passed: 5, total: 20, date: "2026-12-14", firstCommandP50Ms: 900)
    let p = CatalogPreset(id: "local", name: "Local", summary: "s", setup: ModelSetup(actor: TestCatalog.fast),
                          warning: "Experimental: passed 5 of 20 real test tasks. Needs an Ollama server.", taskResults: tasks)
    let cat = TestCatalog.catalog.merging(ModelCatalog(presets: [p]))
    let b = ReadinessBanner(SetupGrader.grade(preset: p, catalog: cat), catalog: cat, taskResults: tasks)
    #expect(b.title == "Passed 5 of 20 test tasks (14 Dec 2026). It often fails.")
    #expect(b.basis.isEmpty && !b.messages.contains { $0.contains("5 of 20") }, "said once")
    #expect(PresetDetail(presetID: "local", catalog: cat)?.warning == "Needs an Ollama server.", "the card does not repeat it")
    #expect(PresetDetail.withoutTaskResults("Slow on big screens.", tasks) == "Slow on big screens.")
    let slow = ReadinessBanner(SetupGrader.grade(ModelSetup(actor: TestCatalog.slow), catalog: cat), catalog: cat)
    #expect(slow.title == "This setup may be slow or miss clicks.")
}

@Test func aKeyFailureSendsTheUserToWhereTheKeyIsSet() {
    #expect(RunResult(.failed("HTTP 401: bad key")).fixInSettings == .apiKeys)
    #expect(RunResult(.failed("HTTP 401: bad key"), keyCommand: "my-gateway-cli token").fixInSettings == .setup)
    #expect(RunResult(.failed("No API key for Anthropic. Add one in Settings, or set ANTHROPIC_API_KEY.")).fixInSettings == .apiKeys)
    #expect(RunResult(.failed("HTTP 529: overloaded")).fixInSettings == nil, "Try again is the way out")
    #expect(RunResult(.done(summary: "ok", verified: true)).fixInSettings == nil)
}

@Test func stepThreeStepFourAndTheAPIKeysTabReadOneKeyState() {
    // The three screens read the same inputs (`AppModel.storedKeys`, the environment, the
    // active key command): a row that reads "saved" is never missing in step 4, and a
    // missing key is always the paste field.
    let needed: [ProviderKind] = [.openAICompatible, .anthropic]
    for stored in [Set<ProviderKind>(), [.openAICompatible], [.anthropic], [.openAICompatible, .anthropic]] {
        for env in [Set<ProviderKind>(), [.anthropic]] {
            for command in [Set<ProviderKind>(), [.openAICompatible]] {
                let missing = KeyStatus.missing(needed: needed, stored: stored, environment: env, fromCommand: command)
                for p in needed {
                    let row = KeyStatus.row(p, stored: stored, environment: env, fromCommand: command)
                    #expect((row == .none) == missing.contains(p), "\(p) stored \(stored) env \(env) command \(command)")
                }
            }
        }
    }
    #expect(KeyStatus.row(.openAICompatible, stored: [.openAICompatible], environment: [], fromCommand: [.openAICompatible]) == .fromCommand,
            "an active command wins over the saved key")
    #expect(KeyStatus.needsLine([.anthropic]) == "Needs an Anthropic key.")
    #expect(KeyStatus.needsLine([.gemini]) == "Needs a Gemini key.")
    #expect(KeyStatus.needsLine([.anthropic, .openAI]) == "Needs Anthropic and OpenAI keys.")
    #expect(KeyStatus.needsLine([]) == nil)
}

@Test func aSwitchIsOfferedOnlyToABetterGradedSetup() {
    // Two untested presets: neither is offered for the other.
    let a = ModelChoice(provider: .openAICompatible, modelID: "a"), b = ModelChoice(provider: .openAICompatible, modelID: "b")
    let cat = ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: "a", displayName: "A", vision: true, firstTokenMs: 700, grounding: .B),
        CatalogModel(provider: .openAICompatible, modelID: "b", displayName: "B", vision: true, firstTokenMs: 700, grounding: .B),
    ], presets: [CatalogPreset(id: "a", name: "A", summary: "s", setup: ModelSetup(actor: a)),
                 CatalogPreset(id: "b", name: "B", summary: "s", setup: ModelSetup(actor: b))])
    let banner = ReadinessBanner(SetupGrader.grade(ModelSetup(actor: a), catalog: cat), catalog: cat)
    #expect(banner.recommendation == nil && banner.recommendationLine == nil, "no better setup: nothing to switch to")
}

@Test func aCommandDroppedBeforeItRanSaysWhyTheAgentLookedAgain() {
    func receipt(_ reason: String) -> Receipt { Receipt(seq: 2, outcome: .failed(reason: reason), startedAt: .now(), finishedAt: .now()) }
    let used = receipt("not run: the user clicked, typed or scrolled while the prompt was open or after answering")
    let changed = receipt("not run: the screen or focus changed after it was approved")
    #expect(LookAgainReason(used) == .usedTheMac && LookAgainReason(changed) == .screenChanged)
    #expect(LookAgainReason(receipt("not run: what you held was released while waiting for the user")) == nil)
    #expect(HUDState.shows(.receipt(changed)))
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.receipt(changed))
    #expect(h.subtitle == "The screen changed, so I looked again.")
    h.apply(.receipt(used))
    #expect(h.subtitle == "You used the Mac, so I looked again.")
}

@Test func aResultNobodyCheckedSaysSoAndAFailedCheckReadsPlainly() {
    let unchecked = RunResult(.done(summary: "Typed it", verified: nil))
    #expect(unchecked.headline == "Done, not checked" && unchecked.unchecked)
    #expect(unchecked.note == "The agent says it finished. The check of the result did not run.")
    #expect(unchecked.fullText == "Done, not checked: The agent says it finished. The check of the result did not run. Typed it")
    #expect(!RunResult(.done(summary: "Typed it", verified: true)).unchecked)
    #expect(RunResult(.done(summary: "Typed it", verified: true)).headline == "Done")
    #expect(HUDState.plainWarning("watcher check failed: HTTP 529: overloaded_error: Overloaded")
            == "Could not check the result. The model provider is having trouble. Try again.")
    #expect(HUDState.plainWarning("safety check failed: something odd") == "Could not get the safety review.")
    #expect(HUDState.plainWarning("Planner unavailable") == "Planner unavailable.")
    var h = HUDState(task: "t")
    h.apply(.warning("watcher check failed: The model session closed"))
    #expect(h.warning == "Could not check the result.", "no raw text in the pill")
}

/// One rule, three kinds (it replaces "this Mac and `.local` need no key"): this Mac
/// needs no key; the local network (`.local`, private ranges, link-local) may take one;
/// anything else needs one, over https.
@Test func theKeyRuleHasThreeKindsOfServer() throws {
    func use(_ address: String) throws -> ServerKeyUse {
        switch ServerAddress.resolve(settings: address) {
        case .success(let a): return a.keyUse
        case .failure(let e): throw e
        }
    }
    for local in ["http://localhost:11434/v1", "http://127.0.0.1:8000/v1", "http://[::1]:11434/v1", "https://127.3.4.5/v1"] {
        #expect(try use(local) == .notNeeded, "\(local)")
    }
    for network in ["https://gpu-box.local:8443/v1", "https://192.168.1.20/v1", "https://10.0.0.5:8000/v1", "https://172.16.4.2/v1",
                    "https://169.254.10.1/v1", "https://[fe80::1]:11434/v1", "https://[fd12:3456::1]/v1"] {
        #expect(try use(network) == .optional, "\(network)")
    }
    #expect(try use("http://192.168.1.20:11434/v1") == .notOverHTTP(blocksRun: false), "no key over http, and the run goes on")
    #expect(try use("http://gateway.example.com/v1") == .notOverHTTP(blocksRun: true))
    #expect(try use("https://gateway.example.com/v1") == .required)
    var s = AppSettings(presetID: "fast")
    s.setOverride(ModelChoice(provider: .openAICompatible, modelID: "q"), for: .actor)
    s.savedAddress = "https://192.168.1.20:11434/v1"
    #expect(s.providersNeedingKeys(catalog: TestCatalog.catalog).isEmpty, "a key is optional on the local network")
    #expect(s.liveConfiguration(catalog: TestCatalog.catalog).endpoints.openAICompatible?.requiresKey == false)
    s.savedAddress = "https://gateway.example.com/v1"
    #expect(s.providersNeedingKeys(catalog: TestCatalog.catalog) == [.openAICompatible])
    #expect(s.liveConfiguration(catalog: TestCatalog.catalog).endpoints.openAICompatible?.requiresKey == true)
    s.savedAddress = "http://gateway.example.com/v1"
    let snap = SetupSnapshot(settings: s, catalog: TestCatalog.catalog)
    #expect(snap.serverProblem == "This setup cannot run until the address is https. Second Hand does not send a key over http.")
    #expect(snap.providersNeedingKeys.isEmpty, "the http line, not \"add a key\"")
    s.savedAddress = "http://192.168.1.20/v1"
    #expect(SetupSnapshot(settings: s, catalog: TestCatalog.catalog).serverProblem == nil, "on the local network it runs without a key")
}

@Test func stepFourSaysToAddTheKeyBeforeAnyCheck() {
    #expect(OnboardingCopy.notTestedLine(missingKeys: [.openAICompatible]) == "Not tested yet. Add the OpenAI-compatible key first (step 3).")
    #expect(OnboardingCopy.notTestedLine(missingKeys: []) == nil, "with the key in place the usual line shows")
    #expect(ReadinessBanner.notTestedShort + " " + ReadinessBanner.notTestedAction == ReadinessBanner.notTestedTitle)
}

@Test func anUncheckedDoneHasANeutralSymbol() {
    var h = HUDState(task: "t")
    h.apply(.finished(.done(summary: "ok", verified: nil)))
    #expect(h.symbol == "questionmark.circle")
    var v = HUDState(task: "t")
    v.apply(.finished(.done(summary: "ok", verified: true)))
    #expect(v.symbol == "checkmark.circle")
}
