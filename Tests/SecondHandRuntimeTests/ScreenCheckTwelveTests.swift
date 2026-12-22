import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// Screen check 12: the key and welcome flows the owner walks first. The Readiness card
// follows the saved key source, each instruction is said once, and the guide's buttons
// say what comes next.

private let bundled = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
private let gateway = ServerBinding(string: "https://gateway.example.com:443")

private func local(at address: String?) -> AppSettings {
    var s = AppSettings(presetID: "local")
    if let address { s.setSavedAddress(address, for: "local") }
    return s
}

/// The banner of a setup on the gateway, with the key state applied as the app applies it.
private func gatewayBanner(missing: [ProviderKind] = [], draft: KeyCommandDraft = .none, failed: Bool = false) -> ReadinessBanner {
    var b = SetupSnapshot(settings: local(at: "https://gateway.example.com/v1"), catalog: bundled).banner
    b.applyKeyState(missingKeys: missing, draft: draft, commandFailed: failed, server: gateway)
    return b
}

// MARK: - 1 and 2. The card follows the saved key source

@Test func aFailedKeyCommandMakesTheCardSayNeedsAKey() {
    let b = gatewayBanner(failed: true)
    #expect(b.headline == "Needs a key")
    #expect(b.subline == "The key command failed. Change it and press Test command.")
    #expect(!b.allowsCheck, "Check this setup is off until a Test passes or the command changes")
    let fine = gatewayBanner()
    #expect(fine.needsKey == nil && fine.allowsCheck)
}

@Test func anUnsavedOrEmptyCommandNeedsAKeyAndPressSaveIsSaidOnce() {
    for draft in [KeyCommandDraft.unsaved, .empty] {
        let b = gatewayBanner(draft: draft)
        #expect(b.headline == "Needs a key", "\(draft)")
        #expect(!b.allowsCheck)
        // What the screen shows: the command's own notice (only while unsaved), the card's
        // line, and the check line (not shown under "Needs a key").
        let shown = [draft == .unsaved ? KeyCommandText.unsavedNotice : nil, b.subline,
                     b.needsKey == nil ? draft.checkLine : nil].compactMap { $0 }
        #expect(shown.filter { $0.contains("Save") }.count == 1, "\(draft): \(shown)")
    }
    #expect(KeyCommandText.unsavedNotice == "Not saved yet. Press Save to use this command.")
}

// MARK: - 3. Step 4 without the key

@Test func stepFourWithoutTheKeySaysNeedsAKeyAndLeadsBack() {
    let intro = OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false, needsKey: true)
    #expect(!intro.contains("Run a short test"))
    #expect(OnboardingCopy.addKeyTitle == "Add the key")
    let b = gatewayBanner(missing: [.openAICompatible])
    #expect(b.headline == "Needs a key" && b.subline == "Add the key for gateway.example.com to check this setup.")
}

// MARK: - 4. Step 3 with nothing saved

@Test func stepThreeHoldsContinueUntilAKeyIsSaved() {
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none, missingKey: true, commandOffered: true)
        == "Paste the key and press Save, or choose Key from a command.")
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none, missingKey: true, commandOffered: false)
        == "Paste the key and press Save.")
    // A server on this Mac needs no key: Continue stays on.
    #expect(SetupSnapshot(settings: local(at: nil), catalog: bundled).providersNeedingKeys.isEmpty)
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none, missingKey: false, commandOffered: true) == nil)
}

// MARK: - 6. The refusal said once: in full under the address, short in the card

@Test func theCardPointsToTheAddressInsteadOfRepeatingIt() {
    for address in ["http://gateway.example.com/v1", "https://gate%7Cway.example.com/v1"] {
        let snap = SetupSnapshot(settings: local(at: address), catalog: bundled)
        #expect(snap.banner.headline == "Cannot run")
        #expect(snap.banner.subline == "Fix the address above.", "\(address)")
        #expect(snap.banner.cannotRun == snap.serverProblem, "the full reason stays for the menu, the bar and the guide")
    }
    // A setup the catalog does not have has no address to point to: its own reason.
    let unknown = SetupSnapshot(settings: AppSettings(presetID: "gone"), catalog: bundled)
    #expect(unknown.banner.subline == unknown.setupProblem)
}

// MARK: - 7. A server on this Mac: the key is optional, "needs no key" once

@Test func aKeyOnThisMacIsOptionalAndSaidOnce() throws {
    let mac = try #require(ServerBinding(string: "http://localhost:11434"))
    let network = try #require(ServerBinding(string: "https://gpu-box.local:8443"))
    #expect(ServerKeyText.keyLabel(mac) == "Key (optional)")
    #expect(ServerKeyText.keyLabel(network) == "Key for gpu-box.local:8443 (optional)")
    #expect(ServerKeyText.keyLabel(try #require(gateway)) == "Key for gateway.example.com")
    #expect(ServerKeyText.keyNote(mac, captionSaysNoKey: true) == nil, "the address caption says it")
    #expect(ServerKeyText.keyNote(mac, captionSaysNoKey: false) == ServerKeyText.thisMacNoKey)
    #expect(ServerKeyText.keyNote(network, captionSaysNoKey: false) == ServerKeyText.optionalNoKey)
}

// MARK: - 8. Step 4: Done is the main button only after the test passed

@Test func doneIsTheMainButtonOnlyAfterTheTestPassed() {
    var recent = RecentRuns()
    #expect(!OnboardingCopy.testPassed(recent))
    recent.record(task: OnboardingCopy.testTask, result: RunResult(.failed("x")), duration: 3)
    #expect(!OnboardingCopy.testPassed(recent))
    recent.record(task: OnboardingCopy.testTask, result: RunResult(.done(summary: "typed", verified: true)), duration: 6)
    #expect(OnboardingCopy.testPassed(recent))
    recent.record(task: "something else", result: RunResult(.failed("y")), duration: 1)
    #expect(OnboardingCopy.testPassed(recent), "the test's own newest run counts")
    #expect(OnboardingCopy.checkCaption == "Checks that the model answers. Does not touch your screen.")
    #expect(OnboardingCopy.testCaption == "Opens TextEdit and types hello.")
}
