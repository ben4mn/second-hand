import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// Findings of the first walk: the guide's choice, the menu's state line, a setup that is
// not in the catalog, the optional microphone and the first window.

// MARK: - 2. Selecting a setup in the guide saves nothing

@Test func selectingASetupInTheGuideSavesNothingUntilContinue() {
    var settings = AppSettings(presetID: "anthropic-fast")
    var choice = SetupChoice(saved: settings.presetID)
    choice.select("local")
    choice.select("anthropic-instant")
    #expect(choice.selected == "anthropic-instant" && settings.presetID == "anthropic-fast", "a click changes nothing saved")
    choice.apply(to: &settings) // Continue
    #expect(settings.presetID == "anthropic-instant")
    // Skip setup or closing the window applies nothing.
    let other = AppSettings(presetID: "anthropic-fast")
    var dropped = SetupChoice(saved: other.presetID)
    dropped.select("local")
    _ = dropped
    #expect(other.presetID == "anthropic-fast")
    choice.select("local")
    #expect(choice.selected == "local" && settings.presetID == "anthropic-instant")
}

// MARK: - 4. The menu says Ready only when the setup can run

@Test func theMenuSaysReadyOnlyWhenTheSetupCanRun() {
    func line(_ s: MenuSetupState) -> String { s.line(setupName: "Anthropic Fast") }
    #expect(line(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: nil))
        == "Ready · Anthropic Fast")
    #expect(line(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [.anthropic], cannotRun: nil, unknownSetup: nil))
        == "Needs a key · Anthropic Fast")
    #expect(line(MenuSetupState(missingPermissions: [.screenRecording], restartNeeded: [], missingKeys: [.anthropic], cannotRun: nil, unknownSetup: nil))
        == "Needs permission: Screen Recording")
    #expect(line(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: "x", unknownSetup: nil))
        == "Cannot run · Anthropic Fast")
    #expect(line(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: "gateway-fast"))
        == "Choose a setup")
    #expect(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [.anthropic], cannotRun: nil, unknownSetup: nil).fix == .apiKeys)
    #expect(MenuSetupState(missingPermissions: [.accessibility], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: nil).fix == .permissions)
    #expect(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: "x", unknownSetup: nil).fix == .setup)
    #expect(MenuSetupState(missingPermissions: [], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: nil).fix == nil)
}

@Test func aSetupThatIsNotInTheCatalogIsSaidAndNotReplaced() {
    let cat = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
    let s = AppSettings(presetID: "gateway-fast")
    let snap = SetupSnapshot(settings: s, catalog: cat)
    #expect(snap.unknownSetup == "gateway-fast")
    #expect(snap.setupProblem == "The setup \"gateway-fast\" is not in the model catalog. Choose a setup.")
    #expect(snap.banner.cannotRun == snap.setupProblem && !snap.banner.showsGrade)
    #expect(snap.name == "gateway-fast", "it does not pass for another provider's setup")
    #expect(SetupSnapshot(settings: AppSettings(presetID: "anthropic-fast"), catalog: cat).unknownSetup == nil)
}

// MARK: - 3. The microphone is optional

@Test func theMicrophoneIsListedApartAsOptional() {
    #expect(AppPermission.allCases.filter(\.neededForRun) == [.screenRecording, .accessibility, .inputMonitoring])
    #expect(PermissionGroups.optionalHeading == "Optional")
    #expect(PermissionGroups.optionalLine == "Only needed for voice.")
    #expect(PermissionGroups.optional == [.microphone])
}

// MARK: - 6. The first window opens by itself

@Test func theFirstWindowOpensByItselfWhenTheGuideIsNotDone() {
    #expect(LaunchWindow.decide(resume: nil, onboardingDone: false) == .onboarding(step: 0))
    #expect(LaunchWindow.decide(resume: nil, onboardingDone: true) == nil, "a finished guide opens nothing")
    #expect(LaunchWindow.decide(resume: ResumePoint(window: .permissions, step: 0), onboardingDone: true) == .permissions)
    #expect(LaunchWindow.decide(resume: ResumePoint(window: .onboarding, step: 2), onboardingDone: false) == .onboarding(step: 2))
}

// MARK: - 5. Every button has a name

/// The app is driven through Accessibility, so its own buttons must have names. A button
/// whose label is only a symbol needs `.accessibilityLabel` (a text label names itself).
/// SwiftUI builds no accessibility tree for an offscreen render, so this reads the source.
@Test func everySymbolOnlyButtonHasAnAccessibilityName() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let dir = root.appending(path: "App/SecondHand")
    var unnamed: [String] = []
    for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
        let lines = try String(contentsOf: dir.appending(path: file), encoding: .utf8).components(separatedBy: "\n")
        for (i, line) in lines.enumerated() where (line.contains("Button") || line.contains("Link(")) && line.contains("Image(systemName:")
            && !line.contains("Label(") && !line.contains("Text(") {
            let after = lines[i..<min(lines.count, i + 8)].joined(separator: "\n")
            if !after.contains(".accessibilityLabel(") { unnamed.append("\(file):\(i + 1)") }
        }
    }
    #expect(unnamed.isEmpty, "symbol-only buttons without a name: \(unnamed)")
}
