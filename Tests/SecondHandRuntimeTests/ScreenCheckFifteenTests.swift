import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandRuntime

// Screen check 15: a refused address says in one line that it is kept and why it is not
// used; a setup that cannot run now draws its grade neutral, with the way to its key; the
// pill says a failed step is being worked around, names the app that is not in front, says
// what Deny does, and names the cause of a provider failure; small wording fixes.

private let bundled = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())

private func local(at address: String) -> AppSettings {
    var s = AppSettings(presetID: "local")
    s.setSavedAddress(address, for: "local")
    return s
}

// MARK: - 2. A kept address that is refused: one line

@Test func aRefusedAddressThatIsStoredSaysSoInOneLine() throws {
    // The field saves any valid address (`AppModel.setServerAddress` saves what parses):
    // both refusals are valid addresses, so they are stored, and the setup will not use them.
    for address in ["http://gateway.example.com/v1", "https://gate%7Cway.example.com/v1"] {
        #expect(ServerAddress.parse(address, source: .settings).isValid, "\(address) is saved")
    }
    let http = SetupSnapshot(settings: local(at: "http://gateway.example.com/v1"), catalog: bundled)
    #expect(http.serverProblem == ServerKeyText.httpBlocked)
    let odd = SetupSnapshot(settings: local(at: "https://gate%7Cway.example.com/v1"), catalog: bundled)
    #expect(odd.serverProblem == ServerKeyText.cannotHoldKey)

    #expect(ServerKeyText.keptButNotUsed(ServerKeyText.httpBlocked, saved: true)
            == "Saved, but Second Hand will not use it: no key goes over http to a server elsewhere. Change it to https.")
    #expect(ServerKeyText.keptButNotUsed(ServerKeyText.cannotHoldKey, saved: true)
            == "Saved, but Second Hand will not use it: its host has characters a key cannot be saved for. Use the server's plain name.")
    #expect(ServerKeyText.keptButNotUsed(ServerKeyText.httpBlocked, saved: false)?.hasPrefix("Set by this setup, but Second Hand will not use it: ") == true)
    // An address that was not saved says "Not saved: ..." in its own words instead.
    guard case .failure(let notSaved) = ServerAddress.parse("not a url", source: .settings) else {
        Issue.record("\"not a url\" parsed as an address")
        return
    }
    #expect(ServerKeyText.keptButNotUsed(notSaved.notSavedMessage, saved: true) == nil)
    #expect(ServerKeyText.keptButNotUsed(notSaved.message, saved: true) == nil)
    #expect(ServerKeyText.keptButNotUsed("The setup \"x\" is not in the model catalog. Choose a setup.", saved: true) == nil)
}

// MARK: - 3. Needs a key: a neutral grade, and the way to the key

@Test func aSetupThatCannotRunNowDrawsItsGradeNeutral() {
    var banner = SetupSnapshot(settings: AppSettings(presetID: "anthropic-fast"), catalog: bundled).banner
    #expect(!banner.blocksRunNow, "ready: the grade in its colour")
    banner.applyKeyState(missingKeys: [.anthropic], draft: .none, commandFailed: false, server: nil)
    #expect(banner.blocksRunNow, "needs a key: neutral")
    #expect(SetupSnapshot(settings: local(at: "http://gateway.example.com/v1"), catalog: bundled).banner.blocksRunNow)
}

@Test func addTheKeyOffersTheAPIKeysTabOnlyForAProvidersOwnKey() {
    #expect(KeyNeed.openKeysTitle == "Open API Keys")
    #expect(KeyNeed.addedOnKeysTab(missingKeys: [.anthropic], draft: .none, commandFailed: false))
    #expect(KeyNeed.addedOnKeysTab(missingKeys: [.gemini, .openAICompatible], draft: .none, commandFailed: false))
    // The server's key is added with its address on the Setup tab; a key command there too.
    #expect(!KeyNeed.addedOnKeysTab(missingKeys: [.openAICompatible], draft: .none, commandFailed: false))
    #expect(!KeyNeed.addedOnKeysTab(missingKeys: [.anthropic], draft: .unsaved, commandFailed: false))
    #expect(!KeyNeed.addedOnKeysTab(missingKeys: [.anthropic], draft: .none, commandFailed: true))
    #expect(!KeyNeed.addedOnKeysTab(missingKeys: [], draft: .none, commandFailed: false))
}

// MARK: - 6. A failed step: trying another way, the failure under it

@Test func aFailedStepReadsAsTryingAnotherWayWithTheFailureUnderIt() {
    let start = Date()
    var h = HUDState(task: "t", startedAt: start)
    h.apply(.started(task: "t"), now: start)
    h.apply(.state(.acting))
    h.apply(.command(ParsedCommand(seq: 0, frame: nil, sourceLine: Command.openApp("Notez").line, command: .openApp("Notez"))))
    #expect(h.title == "Working" && h.subtitle == "Opening Notez")
    h.apply(.receipt(Receipt(seq: 0, outcome: .failed(reason: AgentLoop.noSuchApp("Notez")), startedAt: .now(), finishedAt: .now())))
    #expect(h.stepFailed)
    #expect(h.title == "Thinking", "not \"Working\" over a failure")
    #expect(h.subtitle == SessionActivity.recovering.label && h.subtitleIsCommand)
    #expect(h.warning == "No app named Notez is installed.")
    #expect(h.symbol == "sparkles")
    // The next step ends it.
    h.apply(.command(ParsedCommand(seq: 1, frame: nil, sourceLine: "click 5,5", command: .click(at: ActionPoint(5, 5), button: .left, count: 1))))
    #expect(!h.stepFailed && h.title == "Working" && h.subtitle == "Clicking")
    // A receipt that is not a failed step changes nothing.
    var other = HUDState(task: "t")
    other.apply(.started(task: "t"))
    other.apply(.receipt(Receipt(seq: 2, outcome: .ok, startedAt: .now(), finishedAt: .now())))
    #expect(!other.stepFailed)
}

// MARK: - 7. The app that is not in front, by name

@Test func aTargetPauseNamesTheAppWhenItIsKnown() {
    #expect(LoopWording.targetAppNotInFront == AgentLoop.targetChangedMessage(.app))
    #expect(LoopWording.targetChanged(AgentLoop.targetChangedMessage(.app), app: "Finder") == "Finder is not in front. Click it, then Resume.")
    #expect(LoopWording.targetChanged(AgentLoop.targetChangedMessage(.app), app: nil)
            == "The app the agent was working in is no longer in front. Click its window, then Resume.")
    #expect(LoopWording.targetChanged(AgentLoop.targetChangedMessage(.app), app: "  ") == LoopWording.notInFront(app: nil))
    // The other pauses keep their words.
    for m in [AgentLoop.targetChangedMessage(.field), AgentLoop.targetChangedMessage(.pointer), AgentLoop.systemPromptMessage] {
        #expect(LoopWording.targetChanged(m, app: "Finder") == m)
    }
    // Resuming still tells the model the target came back.
    #expect(Session.resumeNote(.targetChanged(LoopWording.notInFront(app: "Finder")))?.contains("brought the target back") == true)
}

@Test func theAuditTrailKeepsTheAppTheNewestCommandReached() async {
    let inner = MemoryAudit()
    let trail = ObservingAudit(inner: inner)
    #expect(trail.lastBundleID == nil)
    let click = ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "click 5,5", command: .click(at: ActionPoint(5, 5), button: .left, count: 1))
    await trail.record(AuditRecord(session: "s", command: click, verdict: .allow,
                                   context: ActionContext(frontmostBundleID: "com.apple.finder", pointerTargetBundleIDs: ["com.apple.finder"]),
                                   receipt: nil))
    #expect(trail.lastBundleID == "com.apple.finder")
    // A command with no owner (a mark, a wait) leaves the last app as it was.
    let wait = ParsedCommand(seq: 2, frame: nil, sourceLine: "wait 100", command: .wait(ms: 100))
    await trail.record(AuditRecord(session: "s", command: wait, verdict: nil, context: nil, receipt: nil))
    #expect(trail.lastBundleID == "com.apple.finder")
    #expect(await inner.records.count == 2, "every record still goes to the log")
    // Without a log, it still keeps the app.
    let alone = ObservingAudit(inner: nil)
    await alone.record(AuditRecord(session: "s", command: click, verdict: nil, context: ActionContext(frontmostBundleID: "com.apple.Notes"), receipt: nil))
    #expect(alone.lastBundleID == "com.apple.Notes")
}

// MARK: - 8. What Deny does

@Test func theDenyCaptionSaysWhatTheLoopDoes() throws {
    #expect(ConfirmCopy.denyCaption == "Deny skips this action, and the agent goes on without it. Stop ends the task.")
    // The loop on Deny: the turn ends as declined, the model is told, and the run goes on
    // (`SessionTests.confirmGateDenySkipsTheCommandAndTellsTheModel` runs it to "done").
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let loop = try String(contentsOf: root.appending(path: "Sources/SecondHandAgent/AgentLoop.swift"), encoding: .utf8)
    #expect(loop.contains("case .confirmed(false, _, _):\n            handle(.userConfirmed(approved: false))\n            t.declined = true"))
    #expect(loop.contains("if state.declined { pendingNotes.append(.confirmation(approved: false)) }"))
}

// MARK: - 9. A provider failure names its cause

@Test func aProviderFailureNamesItsKindAndWhetherToWait() throws {
    func words(_ m: String) throws -> String { try #require(ProviderProblem(message: m)).text(message: m) }
    #expect(try words("HTTP 529: overloaded_error: Overloaded") == "The model provider is overloaded (HTTP 529). Wait a minute, then try again.")
    #expect(try words("overloaded_error: Overloaded") == "The model provider is overloaded. Wait a minute, then try again.")
    #expect(try words("HTTP 500: api_error: Internal server error") == "The model provider's server had an error (HTTP 500). Wait a moment, then try again.")
    #expect(try words("HTTP 502") == "The model provider's server had an error (HTTP 502). Wait a moment, then try again.")
    #expect(try words("HTTP 503") == "The model provider's server is unavailable (HTTP 503). Wait a minute, then try again.")
    #expect(try words("HTTP 429: rate_limit_error: slow down") == "Too many requests to the model provider (HTTP 429). Wait a minute, then try again.")
    #expect(try words("No reply from the model within 30 s") == "The model did not answer in time. You can try again right away.")
    #expect(try words("HTTP 408") == "The model did not answer in time (HTTP 408). You can try again right away.")
    #expect(try words("Network error: The Internet connection appears to be offline.")
            == "No connection to the model server. Check the network and the server address, then try again.")
    #expect(try words("HTTP 401: invalid_api_key") == ProviderProblem.keyRefused.text, "a refused key reads as before")
    // A kind with no cause in the message keeps the general sentence.
    #expect(ProviderProblem.providerTrouble.text(message: "boom") == "The model provider is having trouble. Try again.")

    // The failed result and the paused pill say it.
    let failed = RunResult(.failed("HTTP 529: overloaded_error: Overloaded"))
    #expect(failed.detail == "The model provider is overloaded (HTTP 529). Wait a minute, then try again.")
    #expect(failed.technical == "HTTP 529: overloaded_error: Overloaded", "Copy keeps the provider's words")
    var h = HUDState(task: "t")
    h.apply(.paused(.error("HTTP 429: rate_limit_error: slow down")))
    #expect(h.pausedErrorText == "Too many requests to the model provider (HTTP 429). Wait a minute, then try again.")
}

// MARK: - 10 to 13. Wording

@Test func aCheckThatRunsSaysCheckingAgainOverTheOldResult() {
    var ready = SetupSnapshot(settings: AppSettings(presetID: "anthropic-fast"), catalog: bundled).banner
    #expect(ready.headline(checking: false) == "Ready")
    #expect(ready.headline(checking: true) == "Checking again")
    let untested = SetupSnapshot(settings: AppSettings(presetID: "openai"), catalog: bundled).banner
    if untested.notTested { #expect(untested.headline(checking: true) == "Checking") }
    ready.applyKeyState(missingKeys: [.anthropic], draft: .none, commandFailed: false, server: nil)
    #expect(ready.headline(checking: true) == "Needs a key", "a state the check cannot change keeps its headline")
}

@Test func datesReadTheSameEverywhere() throws {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = try #require(TimeZone(identifier: "UTC"))
    let d = Date(timeIntervalSince1970: 1_797_000_000) // 11 Dec 2026, 13:20 UTC
    #expect(HumanDate.format(d, calendar: utc) == "11 Dec 2026")
    #expect(HumanDate.format("2026-12-14") == "14 Dec 2026")
    // A check measured on the gateway, as the Setup tab shows it (`settings-setup-measured`).
    var s = local(at: "https://gateway.example.com/v1")
    s.roleOverrides = [ModelRole.actor.rawValue: ModelChoice(provider: .openAICompatible, modelID: "qwen2.5vl:7b")]
    let setup = s.setup(catalog: bundled)
    s.record(ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 900, frameToFirstCommandP50Ms: 1900, groundingHits: 9,
                                  groundingTargets: 10, measuredAt: d, server: "https://gateway.example.com:443"))
    let basis = SetupSnapshot(settings: s, catalog: bundled).banner.basis
    #expect(basis == "Measured on this Mac on \(HumanDate.format(d))", "\(basis)")
}

@Test func stepThreeNamesTheModelOnce() {
    #expect(OnboardingCopy.modelLine("Gateway Fast Model") == "Model: Gateway Fast Model.")
}

@Test func theCommandBarNamesTheRefusedAddressAndTheFix() {
    #expect(ServerKeyText.runRefusal(ServerKeyText.httpBlocked, address: "http://gateway.example.com/v1")
            == "Second Hand will not use http://gateway.example.com/v1: no key goes over http to a server elsewhere. Change it to https in Settings.")
    #expect(ServerKeyText.runRefusal(ServerKeyText.cannotHoldKey, address: "https://gate%7Cway.example.com/v1")
            == "Second Hand will not use https://gate%7Cway.example.com/v1: its host has characters a key cannot be saved for. Use the server's plain name in Settings.")
    #expect(ServerKeyText.runRefusal(ServerKeyText.httpBlocked, address: nil) == ServerKeyText.httpBlocked)
    #expect(ServerKeyText.runRefusal("Something else.", address: "http://x") == "Something else.")
}
