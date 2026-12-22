import Foundation
import SecondHandProtocol
import SecondHandProviders
import Testing
@testable import SecondHandRuntime

// The r6 screen check: a setup that cannot run shows no grade, the welcome guide says
// how to go on, the old key's row, and the version label.

private let cat = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())

private func local(_ address: String) -> AppSettings {
    var s = AppSettings(presetID: "local")
    s.savedAddress = address
    return s
}

// MARK: - 1. A setup that cannot run shows no grade and never "Ready"

@Test func aSetupThatCannotRunShowsNoGradeAndNeverReady() {
    let snap = SetupSnapshot(settings: local("http://gateway.example.com/v1"), catalog: cat)
    #expect(snap.banner.cannotRun == ServerKeyText.httpBlocked)
    // Screen check 12: the address field says the reason in full; the card points to it.
    #expect(snap.banner.title == "Cannot run" && snap.banner.basis == ReadinessBanner.fixAddressLine)
    #expect(snap.banner.chipGrade == nil && !snap.banner.showsGrade, "no badge, not even a dash")
    #expect(snap.banner.messages.isEmpty)
    #expect(snap.presetDetail?.cannotRun == true && snap.presetDetail?.chipGrade == nil)
    #expect(ReadinessBanner.cannotCheckLine == "Change the address to check this setup.")
    #expect(!snap.banner.notTested, "it says it cannot run, not that it is untested")
    #expect(RunPreflight.statusLine(missing: [], restartNeeded: [], setupName: "Local (Ollama)", cannotRun: true) == "Cannot run · Local (Ollama)")
    // An address that is not valid cannot run either.
    let broken = SetupSnapshot(settings: local("gateway.example.com"), catalog: cat)
    #expect(broken.banner.cannotRun != nil && broken.banner.title == "Cannot run")
    // A setup that can run keeps its grade.
    let fine = SetupSnapshot(settings: local(RuntimeCatalog.localBaseURL.absoluteString), catalog: cat)
    #expect(fine.banner.cannotRun == nil && fine.banner.showsGrade && fine.presetDetail?.cannotRun == false)
}

@Test func theNoKeyHintShowsOnlyForAnAddressOnThisMac() throws {
    func caption(_ a: String) throws -> String { ServerKeyText.addressCaption(try ServerAddress.parse(a, source: .settings).get()) }
    #expect(try caption("http://localhost:11434/v1") == "Ollama, LM Studio, vLLM or OpenRouter. A server on this Mac needs no key.")
    #expect(try caption("http://gateway.example.com/v1") == "Ollama, LM Studio, vLLM or OpenRouter.")
    #expect(try caption("https://192.168.1.20/v1") == "Ollama, LM Studio, vLLM or OpenRouter.")
    #expect(ServerKeyText.addressCaption(nil) == "Ollama, LM Studio, vLLM or OpenRouter.")
}

// MARK: - 2-4. The welcome guide says how to go on

@Test func theGuideHoldsContinueAndSaysHowToGoOn() {
    #expect(OnboardingCopy.continueHold(serverProblem: ServerKeyText.httpBlocked, draft: .none)
        == "Change the address to https, or choose another setup.")
    #expect(OnboardingCopy.continueHold(serverProblem: "The server address in Settings is not valid.", draft: .none)
        == "Change the address, or choose another setup.")
    // Screen check 11: about continuing, and never the command notice's own words again.
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .empty) == "Enter a command and press Save to continue.")
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .unsaved) == "Save the command to continue.")
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none) == nil)
    #expect(OnboardingCopy.changeAddressTitle == "Change the address")
    #expect(OnboardingCopy.cannotRunWhere == "Change the address in step 3, or choose another setup in step 2.")
}

// MARK: - 5. The old key's row

@Test func theOldKeyRowSaysWhatToEnterAndWhyItCannotBeUsedYet() {
    #expect(ServerKeyText.oldKeyRow
        == "An earlier version saved an OpenAI-compatible key that is not tied to a server. Enter the address of the server it belongs to, or remove it.")
    #expect(ServerKeyText.oldKeyPlaceholder == "Server address, like https://gateway.example.com/v1")
    #expect(CompatibleKeyMigration.problem(with: "  ") == "Enter the server's address first.")
    #expect(CompatibleKeyMigration.problem(with: "gateway") == ServerAddressError(source: .settings, text: "gateway").message)
    #expect(CompatibleKeyMigration.problem(with: "http://gateway.example.com/v1") == ServerKeyText.httpRefusal)
    #expect(CompatibleKeyMigration.problem(with: "https://gate%7Cway.example.com/v1") == ServerKeyText.cannotHoldKey)
    #expect(CompatibleKeyMigration.problem(with: "https://gateway.example.com/v1") == nil)
}

// MARK: - 8k. The version label

@Test func theMenuShowsTheVersionAndTheTestBuildMarker() throws {
    #expect(AppVersionLine.text(version: "0.3.0", marker: "test build 1") == "Second Hand 0.3.0 (test build 1)")
    #expect(AppVersionLine.text(version: "0.3.0", marker: " ") == "Second Hand 0.3.0", "a release has no marker")
    #expect(AppVersionLine.text(version: nil, marker: nil) == "Second Hand")
    // What this build's Info.plist gives the menu: the 0.3.0 release, no marker.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "App/SecondHand/Info.plist"))
    let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(AppVersionLine.text(version: plist["CFBundleShortVersionString"] as? String, marker: plist["SHBuildMarker"] as? String)
        == "Second Hand 0.3.0")
}

// MARK: - A QA copy keeps to itself

@Test func aQACopyHasItsOwnFolderKeychainServiceAndName() {
    #expect(AppIdentity.supportFolderName(bundleID: nil) == "SecondHand", "the CLI")
    #expect(AppIdentity.supportFolderName(bundleID: "com.ben4mn.secondhand") == "SecondHand")
    #expect(AppIdentity.supportFolderName(bundleID: "com.ben4mn.secondhand.qa") == "SecondHand-QA")
    #expect(AppIdentity.keychainService(bundleID: "com.ben4mn.secondhand") == KeychainStore().service, "the real app's, as before")
    #expect(AppIdentity.keychainService(bundleID: "com.ben4mn.secondhand.qa") == "com.ben4mn.secondhand.qa.apikeys")
    #expect(AppIdentity.isTestCopy(bundleID: "com.ben4mn.secondhand.qa") && !AppIdentity.isTestCopy(bundleID: "com.ben4mn.secondhand"))
    #expect(!AppIdentity.supportFolder(bundleID: "com.ben4mn.secondhand.qa").path.hasSuffix("/SecondHand"))
    #expect(AppVersionLine.text(name: "Second Hand QA", version: "0.3.0", marker: "test build 1") == "Second Hand QA 0.3.0 (test build 1)")
    #expect(AppVersionLine.text(name: "$(SH_DISPLAY_NAME)", version: "0.3.0", marker: nil) == "Second Hand 0.3.0")
}
