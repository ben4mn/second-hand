import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandVoice
import Testing
@testable import SecondHandRuntime

// The shape of the words for the end of an utterance: a finished quick request ends after a
// short pause (`QuickSpeechShape`); anything else falls to the speech module's own rule.

private let installed = ["Slack", "Safari", "Safari Technology Preview", "Notes"]

@Test func aFinishedQuickRequestEndsAfterAShortPause() {
    for text in ["open slack", "Open Slack.", "scroll down", "press command k", "press delete", "hit return", "open notes and press command n"] {
        #expect(QuickSpeechShape.shape(text, installed: installed) == .complete, "\(text)")
    }
}

@Test func aShortcutOrAKeyNamedAloneEndsAtTheUsersPause() {
    // "Delete... the second paragraph": a hesitation must not press Delete.
    for text in ["delete", "save", "paste", "cut", "copy that", "close tab", "tab", "enter", "undo", "select all", "page down",
                 "open slack and paste"] {
        #expect(QuickSpeechShape.shape(text, installed: installed) == SpeechShape.trailingConnective(text), "\(text): not finished early")
    }
}

@Test func anAppWhoseNameMayGoOnOrIsNotOneAppIsNotFinished() {
    #expect(QuickSpeechShape.shape("open safari", installed: installed) == .unknown, "Safari Technology Preview is installed")
    #expect(QuickSpeechShape.shape("open safari technology preview", installed: installed) == .complete)
    #expect(QuickSpeechShape.shape("open slack", installed: installed + ["Slack"]) == .unknown, "two apps named Slack")
    #expect(QuickSpeechShape.shape("open figma", installed: installed) == .unknown, "not installed")
    #expect(QuickSpeechShape.shape("open slack", installed: nil) == .unknown, "the names are not known")
    #expect(QuickSpeechShape.shape("scroll down", installed: nil) == .complete, "no app in it: the names do not matter")
}

@Test func typingAndClicksAreNeverFinishedEarly() {
    #expect(QuickSpeechShape.shape("type hello", installed: installed) == .unknown, "people pause while they dictate")
    #expect(QuickSpeechShape.shape("click send", installed: installed) == .unknown, "the label may go on")
    #expect(QuickSpeechShape.shape("open slack and type hello", installed: installed) == .unknown)
}

@Test func anythingElseFallsToTheSpeechModulesRule() {
    #expect(QuickSpeechShape.shape("open slack and", installed: installed) == .unfinished)
    #expect(QuickSpeechShape.shape("search the web for the", installed: installed) == .unfinished)
    #expect(QuickSpeechShape.shape("find the report from last week", installed: installed) == .unknown)
    for text in ["open slack and", "find the report from last week", "um", ""] {
        #expect(QuickSpeechShape.shape(text, installed: installed) == SpeechShape.trailingConnective(text), "\(text)")
    }
}

@Test func theAppsTrackerReadsTheSharedNamesFromAnyThread() async {
    let names = InstalledAppNames()
    let shape = QuickSpeechShape.make { names.current }
    #expect(shape("open slack") == .unknown, "no names yet")
    names.set(["Slack"])
    let fromElsewhere = await Task.detached { shape("open slack") }.value
    #expect(fromElsewhere == .complete)
    let settings = VoiceSettings(endPauseMs: 1200).tracker(shape: shape)
    #expect(settings.endPause(for: "open slack") == 350, "a short pause")
    #expect(settings.endPause(for: "find the report") == 1200, "the user's pause")
    #expect(settings.endPause(for: "open slack and") == 1900, "the user's pause and 700 ms")
}

@Test func theAppSettingsTrackerUsesTheQuickRule() {
    let shared = InstalledAppNames.shared
    shared.set(["Slack"])
    #expect(VoiceSettings().tracker.endPause(for: "open slack") == 350, "the app's voice source gets the quick rule")
    #expect(VoiceSettings().tracker.endPause(for: "type hello") == 800)
}

/// A launcher that knows its installed names.
private struct NamedLauncher: AppLauncher {
    func apps(named name: String) async -> [LaunchableApp] { [] }
    func open(_ app: LaunchableApp) async -> Bool { false }
    func isInFront(_ app: LaunchableApp) async -> Bool { false }
    func installedAppNames() async -> [String]? { ["Slack", "Safari"] }
}

@Test func theSessionsLauncherPassesTheInstalledNamesOn() async {
    let observed = ObservingLauncher(inner: NamedLauncher(), emit: { _ in })
    #expect(await observed.installedAppNames() == ["Slack", "Safari"], "the early open-app sees them through the session's wrapper")
}

@Test func aSessionsFreshReadOfTheFoldersFillsTheSharedNames() {
    let names = InstalledAppNames()
    let hear = names.listener()
    hear([AppOpener.Candidate(url: URL(fileURLWithPath: "/Applications/Slack.app"), names: ["Slack"], bundleID: "com.tinyspeck.slackmacgap",
                              isRunning: false)])
    #expect(names.current == ["Slack"])
}
