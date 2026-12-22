import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// Screen check 11: one state name for a missing key, keys named by their server, the
// cannot-run rule for a host that cannot hold a key, one source for every grade, and the
// menu line while the saved keys are still being read.

private let bundled = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())

private func local(at address: String) -> AppSettings {
    var s = AppSettings(presetID: "local")
    s.setSavedAddress(address, for: "local")
    return s
}

// MARK: - 7. A host that cannot hold a key: cannot run, one form of the host

@Test func aHostThatCannotHoldItsNeededKeyCannotRun() throws {
    let snap = SetupSnapshot(settings: local(at: "https://gate%7Cway.example.com/v1"), catalog: bundled)
    #expect(snap.serverProblem == ServerKeyText.cannotHoldKey)
    #expect(snap.banner.cannotRun == ServerKeyText.cannotHoldKey && snap.banner.headline == "Cannot run")
    #expect(!snap.banner.showsGrade && snap.banner.chipGrade == nil, "no badge")
    #expect(snap.presetDetail?.cannotRun == true && snap.presetDetail?.chipGrade == nil)
    // The key label shows the host as the address field does.
    let b = try #require(snap.keyServer?.binding)
    #expect(b.displayHost == "gate%7Cway.example.com")
    #expect(ServerKeyText.keyFor(b) == "Key for gate%7Cway.example.com")
    #expect(ServerBinding(string: "https://gateway.example.com:8443")?.displayHost == "gateway.example.com:8443")
    #expect(ServerBinding(string: "http://[::1]:11434")?.displayHost == "[::1]:11434")
    // A key is only optional on the local network: such a setup still runs, without one.
    let network = SetupSnapshot(settings: local(at: "https://gate%7Cway.local/v1"), catalog: bundled)
    #expect(network.serverProblem == nil)
}

// MARK: - 8 and 9. "Needs a key", and the key named by its server

@Test func aSetupWithoutItsKeySaysNeedsAKeyEverywhere() {
    var gateway = AppSettings(presetID: "local")
    gateway.setSavedAddress("https://gateway.example.com/v1", for: "local")
    var banner = SetupSnapshot(settings: gateway, catalog: bundled).banner
    let server = ServerBinding(string: "https://gateway.example.com:443")
    let line = KeyName.addToCheck(.openAICompatible, server: server)
    #expect(line == "Add the key for gateway.example.com to check this setup.")
    banner.markNeedsKey(line)
    #expect(banner.headline == "Needs a key" && banner.subline == line)
    let menu = MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [.openAICompatible], cannotRun: nil, unknownSetup: nil)
    #expect(menu.line(setupName: "Local (Ollama)").hasPrefix(banner.headline + " · "), "the menu's words")
    // A provider people know keeps its name.
    #expect(KeyName.the(.anthropic, server: server) == "the Anthropic key")
    #expect(CommandBarLogic.hint(banner: banner, runAnyway: false, missingKeys: [.openAICompatible], server: server)
        == "Add the key for gateway.example.com in Settings.")
    #expect(CommandBarLogic.hint(banner: banner, runAnyway: false, missingKeys: [.anthropic]) == "Add your Anthropic API key in Settings.")
    #expect(OnboardingCopy.testNotice(missingKeys: [.openAICompatible], runHint: nil, banner: banner, server: server)
        == "Add the key for gateway.example.com in step 3 first (Back).")
    // A setup that cannot run says that, not "Needs a key".
    var cannot = SetupSnapshot(settings: local(at: "http://gateway.example.com/v1"), catalog: bundled).banner
    cannot.markNeedsKey(line)
    #expect(cannot.headline == "Cannot run" && cannot.needsKey == nil)
}

// MARK: - 10, 11, 12. Said once; Continue off after a failed command; step 4's first line

@Test func stepThreeSaysEachThingOnce() {
    let editorNotice = "Press Save to use this command"
    for draft in [KeyCommandDraft.empty, .unsaved] {
        #expect(!(draft.checkLine ?? "").contains(editorNotice), "the command's own notice says it")
        #expect(!(OnboardingCopy.continueHold(serverProblem: nil, draft: draft) ?? "").contains(editorNotice))
    }
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none) == nil)
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none, commandFailed: true) == OnboardingCopy.commandFailedHold)
    #expect(OnboardingCopy.commandFailedHold.contains("Test command"), "it says what to do")
    #expect(OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false).hasPrefix("Run a short test."))
    #expect(!OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: true).contains("Run a short test"))
}

// MARK: - 14. One source for every grade

@Test func everyPlaceGradesASetupTheSameWay() throws {
    // Two presets with the same models: only the first has test results.
    let tested = try #require(bundled.preset(id: "anthropic-fast"))
    let twin = CatalogPreset(id: "twin", name: "Twin", summary: "Same models.", setup: tested.setup)
    let catalog = bundled.merging(ModelCatalog(presets: [twin]))
    let settings = AppSettings(presetID: "twin")
    let snap = SetupSnapshot(settings: settings, catalog: catalog)
    let option = try #require(SetupPicker.presets(catalog, settings: settings).first { $0.id == "twin" })
    #expect(snap.banner.chipGrade == option.chipGrade, "the Readiness row and the pickers")
    #expect(snap.presetDetail?.chipGrade == option.chipGrade, "the card")
    #expect(option.chipGrade == nil, "the twin has no results of its own: not tested")

    // The local preset away from the server its results were run on: no results anywhere.
    let away = local(at: "https://gpu-box.local:8443/v1")
    let awaySnap = SetupSnapshot(settings: away, catalog: bundled)
    let awayOption = try #require(SetupPicker.presets(bundled, settings: away).first { $0.id == "local" })
    #expect(awaySnap.banner.chipGrade == awayOption.chipGrade && awaySnap.presetDetail?.chipGrade == awayOption.chipGrade)
    #expect(awayOption.grade == awaySnap.readiness.grade)
    // At its own server the results count, in the list too.
    let home = AppSettings(presetID: "local")
    let homeOption = try #require(SetupPicker.presets(bundled, settings: home).first { $0.id == "local" })
    #expect(homeOption.grade == SetupSnapshot(settings: home, catalog: bundled).readiness.grade)
}

// MARK: - 17. "Checking…" until the saved keys are read

@Test func theMenuSaysCheckingUntilTheKeyNamesHaveLoaded() {
    let checking = MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: nil, keysKnown: false)
    #expect(checking.line(setupName: "Anthropic Fast") == "Checking…" && checking.fix == nil)
    let missing = MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [.anthropic], cannotRun: nil, unknownSetup: nil, keysKnown: false)
    #expect(missing.line(setupName: "Anthropic Fast") == "Checking…", "never \"Needs a key\" before the names are read")
    let cannot = MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: "x", unknownSetup: nil, keysKnown: false)
    #expect(cannot.line(setupName: "Local") == "Cannot run · Local", "what does not depend on keys is said at once")
    let ready = MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: nil)
    #expect(ready.line(setupName: "Anthropic Fast") == "Ready · Anthropic Fast")
}

// MARK: - 13. What is still off, beside Continue

@MainActor
@Test func theGuideSaysWhichPermissionsAreStillOff() {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .microphone]
    let center = PermissionCenter(system: sys, asked: MemoryAsked(), autoPoll: false)
    #expect(PermissionSummary.stillOff(center) == "Still off: Screen Recording and Input Monitoring. You can grant them later from the menu bar.")
    sys.usable = [.accessibility, .screenRecording, .inputMonitoring]
    center.refresh()
    #expect(PermissionSummary.stillOff(center) == nil, "the microphone is optional")
}

// MARK: - 18. The send confirmation in a messaging app, in the policy's words

@Test func aReturnInMessagesAsksWithItsReason() {
    #expect(SendConfirmation.reason(bundleID: "com.apple.MobileSMS") == "This would send what is typed in Messages.")
    #expect(SendConfirmation.reason(bundleID: "com.apple.TextEdit") == nil)
}
