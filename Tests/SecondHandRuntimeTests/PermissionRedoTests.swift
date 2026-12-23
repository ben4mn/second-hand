import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// The permission flow after an update: the build that asked is remembered, a grant
// stored for another build is cleared and asked again by the row's own button, a switch
// flipped in System Settings shows without a press, one Restart for every row, and the
// app comes back to the list when macOS quits it.

private let t0 = Date(timeIntervalSince1970: 5_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

/// A center on fakes: this build is "build-new", the bundle id a valid one.
@MainActor
private func makeCenter(_ sys: FakePermissionSystem, _ asked: MemoryAsked = MemoryAsked(), build: String = "build-new",
                        bundleID: String? = "com.example.app", clock: @escaping () -> Date = { at(0) }) -> PermissionCenter {
    PermissionCenter(system: sys, asked: asked, build: FixedBuildIdentity(build), bundleID: bundleID, autoPoll: false, now: clock)
}

// MARK: - B3. The main button's one decision

@Test func theMainButtonDecidesFromWhoAskedBefore() {
    func step(_ asked: Bool, _ build: String?) -> PermissionFlow.GrantStep {
        PermissionFlow.step(asked: asked, askedBuild: build, currentBuild: "build-new")
    }
    // Never asked: the system's own request, whatever an earlier build left behind.
    #expect(step(false, nil) == .showSystemRequest)
    #expect(step(false, "build-old") == .showSystemRequest)
    #expect(step(false, "build-new") == .showSystemRequest)
    // Asked by this build: the request was shown, so the Settings pane.
    #expect(step(true, "build-new") == .openSettings)
    // Asked by another build, or by a version that did not store its build: clear and ask again.
    #expect(step(true, "build-old") == .resetThenAsk)
    #expect(step(true, nil) == .resetThenAsk)
    #expect(step(true, "") == .resetThenAsk)
}

@MainActor
@Test func neverAskedShowsTheRequestAndRemembersThisBuild() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    let center = makeCenter(sys, asked)
    await center.grant(.screenRecording)
    #expect(sys.events == ["request screenRecording"], "no reset, no Settings")
    #expect(asked.wasAsked(.screenRecording) && asked.askedBuild(.screenRecording) == "build-new")
    #expect(center.status(.screenRecording) == .waiting)
    // Pressed again by the same build: the Settings pane, the request is never shown twice.
    await center.grant(.screenRecording)
    #expect(sys.events == ["request screenRecording", "settings screenRecording"])
}

@MainActor
@Test func aGrantStoredForAnotherBuildIsClearedThenAskedAgain() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    asked.asked = [.screenRecording]
    asked.builds[.screenRecording] = "build-old"
    var clock = at(0)
    let center = makeCenter(sys, asked, clock: { clock })
    center.setLive(true, for: "permissions")
    // The old build's entry: the live probe says off, as macOS checks this build's code.
    sys.live[.screenRecording] = false
    await center.tick()
    #expect(center.status(.screenRecording) == .notGranted)
    #expect(center.showsUpdateCaption, "asked by another build and still off")

    clock = at(1)
    await center.grant(.screenRecording)
    #expect(sys.events.suffix(2) == ["reset ScreenCapture com.example.app", "request screenRecording"],
            "the reset first, for this app's bundle id only, then the system's request")
    #expect(!sys.events.contains("settings screenRecording"), "no Settings pane on the reset path")
    #expect(asked.wasAsked(.screenRecording) && asked.askedBuild(.screenRecording) == "build-new", "this build asked now")
    #expect(center.status(.screenRecording) == .waiting)
    #expect(center.flows[.screenRecording]?.waitingSince == at(1), "the wait starts at the press")
    #expect(!center.showsUpdateCaption, "this build has asked: nothing left to explain")
}

@MainActor
@Test func settingsFromBeforeTheBuildWasStoredTakeTheResetPath() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    asked.asked = [.accessibility] // an older version: asked, no build stored
    let center = makeCenter(sys, asked)
    #expect(center.showsUpdateCaption)
    await center.grant(.accessibility)
    #expect(sys.events == ["reset Accessibility com.example.app", "reset PostEvent com.example.app", "request accessibility"])
    #expect(asked.askedBuild(.accessibility) == "build-new")
}

@MainActor
@Test func aResetThatCannotRunOpensSettingsAndTriesAgainNextTime() async {
    for id: String? in [nil, "", "   ", "not an id", "com.example.app; rm"] {
        let sys = FakePermissionSystem()
        let asked = MemoryAsked()
        asked.asked = [.inputMonitoring]
        asked.builds[.inputMonitoring] = "build-old"
        let center = makeCenter(sys, asked, bundleID: id)
        #expect(!center.canFix)
        await center.grant(.inputMonitoring)
        #expect(sys.resets.isEmpty, "tccutil reset <service> without this app's id would clear every app's entry")
        #expect(sys.events == ["settings inputMonitoring"], "the pane, where the entry can be removed by hand")
        #expect(asked.askedBuild(.inputMonitoring) == "build-old", "not marked as asked by this build: the next press tries again")
    }
    // tccutil itself failed: the same.
    let sys = FakePermissionSystem()
    sys.resetSucceeds = false
    let asked = MemoryAsked()
    asked.asked = [.inputMonitoring]
    let center = makeCenter(sys, asked)
    await center.grant(.inputMonitoring)
    #expect(sys.events == ["reset ListenEvent com.example.app", "settings inputMonitoring"])
    #expect(asked.askedBuild(.inputMonitoring) == nil)
}

// MARK: - B4. Fix, after 15 s

@Test func fixShowsAfterFifteenSecondsOfWaiting() {
    #expect(PermissionFlow.fixAfter == 15)
    var f = PermissionFlow(.inputMonitoring, asked: true, askedBuild: "b")
    _ = f.grant(now: at(0), build: "b")
    #expect(!PermissionRowLook(f, now: at(14.9)).showsFix)
    #expect(PermissionRowLook(f, now: at(15)).showsFix)
    #expect(PermissionRowLook.fixTitle == "Fix")
    #expect(PermissionRowLook.fixHelp == "Clears this permission for Second Hand and asks macOS again")
    f.observe(usable: false, live: true, now: at(16))
    #expect(!PermissionRowLook(f, now: at(16)).showsFix, "only while waiting")
}

@MainActor
@Test func fixClearsAndAsksAgainAndTheWaitStartsOver() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    var clock = at(0)
    let center = makeCenter(sys, asked, clock: { clock })
    await center.grant(.inputMonitoring)
    clock = at(20)
    center.refresh()
    #expect(center.look(.inputMonitoring).showsFix)
    await center.fix(.inputMonitoring)
    #expect(sys.events == ["request inputMonitoring", "reset ListenEvent com.example.app", "request inputMonitoring"])
    #expect(center.status(.inputMonitoring) == .waiting && !center.look(.inputMonitoring).showsFix, "15 s more before Fix shows again")
    #expect(asked.askedBuild(.inputMonitoring) == "build-new")
}

// MARK: - B5. A switch flipped in System Settings shows without a press

@MainActor
@Test func theProbeRunsForEveryRowThisProcessCannotUseOnlyWhileAViewerIsVisible() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility]
    var clock = at(0)
    let center = makeCenter(sys, clock: { clock })
    await center.tick()
    #expect(sys.probes.isEmpty, "no window shows permissions: no probe")

    center.setLive(true, for: "permissions")
    await center.tick()
    #expect(Set(sys.probes) == [.screenRecording, .inputMonitoring], "rows never pressed are probed too; usable rows and the microphone are not")
    clock = at(1.5)
    await center.tick()
    #expect(sys.probes.count == 2, "at most once every 2 s per permission")
    clock = at(2)
    await center.tick()
    #expect(sys.probes.count == 4)
    #expect(PermissionPolling.liveProbeEvery == 2 && PermissionPolling.interval(viewerVisible: true) == 1)

    // Turned on in System Settings, the app's button never pressed.
    sys.live[.inputMonitoring] = true
    clock = at(4)
    await center.tick()
    #expect(center.status(.inputMonitoring) == .restartNeeded)
    sys.usable.insert(.screenRecording)
    center.refresh()
    #expect(center.status(.screenRecording) == .granted)

    center.setLive(false, for: "permissions")
    clock = at(10)
    let before = sys.probes.count
    await center.tick()
    #expect(sys.probes.count == before, "the window closed: no more probes")
}

@MainActor
@Test func becomingActiveProbesOnceEvenWithNoWindowOpen() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .inputMonitoring]
    sys.live[.screenRecording] = true
    let center = makeCenter(sys)
    await center.appBecameActive()
    #expect(sys.probes == [.screenRecording])
    #expect(center.status(.screenRecording) == .restartNeeded, "seen without a press and with no window open")
}

// MARK: - B6. One restart action

@MainActor
@Test func oneRestartActionForEveryRowThatNeedsIt() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .microphone]
    let center = makeCenter(sys)
    #expect(!center.showsRestart)
    sys.live = [.screenRecording: true, .inputMonitoring: true]
    await center.appBecameActive()
    #expect(center.restartNeeded == [.screenRecording, .inputMonitoring])
    #expect(center.showsRestart, "one button at the bottom of the list")
    for p in center.restartNeeded {
        let look = center.look(p)
        #expect(look.trailing == .restartNeeded && look.statusText == "Restart needed", "the row says it; it has no button of its own")
    }
    #expect(PermissionCopy.restartTitle == "Restart Second Hand")
    #expect(PermissionHeading.title(center) == "Restart to finish")
}

// MARK: - B7. Back to the list after macOS quits the app

@MainActor
@Test func aPermissionButtonSetsTheReturnFlagUntilAllIsOnOrTheWindowIsClosed() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .inputMonitoring]
    let asked = MemoryAsked()
    let center = makeCenter(sys, asked)
    #expect(!asked.grantPending)
    await center.grant(.screenRecording)
    #expect(asked.grantPending, "pressed: a macOS Quit & Reopen comes back here")
    sys.usable.insert(.screenRecording)
    center.refresh()
    #expect(!asked.grantPending, "all needed permissions on: nothing to come back for")

    sys.usable.remove(.inputMonitoring)
    center.refresh()
    await center.grant(.inputMonitoring)
    #expect(asked.grantPending)
    center.setLive(true, for: "permissions")
    center.setLive(true, for: "settings")
    center.closedByHand("settings")
    #expect(asked.grantPending, "another window still shows the list")
    center.closedByHand("permissions")
    #expect(!asked.grantPending, "closed by hand: nothing opens at the next launch")
    await center.grant(.inputMonitoring)
    #expect(asked.grantPending)
    center.forgetPendingGrant()
    #expect(!asked.grantPending, "quit by hand: the same")
}

@MainActor
@Test func theMicrophoneAloneSetsNoReturnFlag() async {
    let sys = FakePermissionSystem()
    sys.usable = [.screenRecording, .accessibility, .inputMonitoring]
    let asked = MemoryAsked()
    let center = makeCenter(sys, asked)
    await center.grant(.microphone)
    #expect(!asked.grantPending, "the needed ones are on: macOS has nothing to quit the app for")
}

@MainActor
@Test func theReturnFlagDecidesWhatOpensAtLaunch() {
    #expect(LaunchWindow.decide(resume: nil, grantPending: true, onboardingDone: true) == .permissions)
    #expect(LaunchWindow.decide(resume: nil, grantPending: true, onboardingDone: false) == .onboarding(step: 0), "the guide's step 1")
    #expect(LaunchWindow.decide(resume: nil, grantPending: false, onboardingDone: true) == nil)
    #expect(LaunchWindow.decide(resume: ResumePoint(window: .onboarding, step: 3), grantPending: true, onboardingDone: false)
        == .onboarding(step: 3), "our own restart reopens the window it left")
    #expect(LaunchWindow.decide(resume: ResumePoint(window: .settings, step: 0), grantPending: true, onboardingDone: true) == .settingsPermissions)

    // Read once at launch; cleared then if everything is on already (the window still opens once, saying All set).
    let sys = FakePermissionSystem()
    sys.usable = Set(AppPermission.allCases)
    let asked = MemoryAsked()
    asked.grantPending = true
    let center = makeCenter(sys, asked)
    #expect(center.launchedWithGrantPending)
    #expect(!asked.grantPending)
    sys.usable = []
    let pending = MemoryAsked()
    pending.grantPending = true
    #expect(makeCenter(sys, pending).launchedWithGrantPending)
    #expect(pending.grantPending, "still missing: kept until all is on or the window is closed")
}

@Test func theAskedStoreKeepsTheBuildAndTheFlagUnderTheirOwnKeys() throws {
    let suite = "sh-asked-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = UserDefaultsAskedStore(defaults: defaults)
    #expect(store.askedBuild(.screenRecording) == nil && !store.grantPending)
    store.setAsked(.screenRecording, true)
    store.setAskedBuild(.screenRecording, "abc123")
    store.setGrantPending(true)
    #expect(defaults.string(forKey: "permissions.askedBuild.screenRecording") == "abc123")
    #expect(defaults.bool(forKey: "permissions.asked.screenRecording"))
    #expect(defaults.bool(forKey: "permissions.grantPending"))
    store.setAskedBuild(.screenRecording, nil)
    store.setGrantPending(false)
    #expect(store.askedBuild(.screenRecording) == nil && !store.grantPending)
}

// MARK: - The words: headline, progress, rows, menu, command bar

@Test func theHeadlineFollowsTheCountsSingularAndPlural() {
    #expect(PermissionHeading.title(on: 0, restart: 0) == "Second Hand needs 3 permissions")
    #expect(PermissionHeading.title(on: 1, restart: 0) == "2 permissions left")
    #expect(PermissionHeading.title(on: 2, restart: 0) == "1 permission left")
    #expect(PermissionHeading.title(on: 0, restart: 1) == "2 permissions left", "a restart does not count as off")
    #expect(PermissionHeading.title(on: 1, restart: 1) == "1 permission left", "what is still off comes first")
    #expect(PermissionHeading.title(on: 2, restart: 1) == "Restart to finish")
    #expect(PermissionHeading.title(on: 0, restart: 3) == "Restart to finish")
    #expect(PermissionHeading.title(on: 3, restart: 0) == "All set")
    #expect(PermissionHeading.isAllSet(on: 3, restart: 0) && !PermissionHeading.isAllSet(on: 2, restart: 1))
}

@Test func theProgressHasOneSegmentPerNeededPermission() {
    let p = PermissionProgress(statuses: [.granted, .restartNeeded, .waiting])
    #expect(p.segments == [.on, .restart, .off])
    #expect(p.accessibilityValue == "1 of 3 on")
    #expect(PermissionProgress(statuses: [.granted, .granted, .granted]).accessibilityValue == "3 of 3 on")
    #expect(PermissionProgress(statuses: [.notGranted, .notGranted, .notGranted]).segments == [.off, .off, .off])
    #expect(PermissionProgress.label == "Permissions turned on")
}

@MainActor
@Test func theCenterGivesTheHeadlineAndProgressOfItsRows() async {
    let sys = FakePermissionSystem()
    let center = makeCenter(sys)
    #expect(PermissionHeading.title(center) == "Second Hand needs 3 permissions")
    sys.usable = [.accessibility, .microphone]
    center.refresh()
    #expect(PermissionHeading.title(center) == "2 permissions left")
    #expect(center.progress.segments == [.off, .on, .off], "Screen Recording, Accessibility, Input Monitoring")
    sys.usable = [.screenRecording, .accessibility, .inputMonitoring]
    center.refresh()
    #expect(PermissionHeading.title(center) == "All set", "the microphone is optional")
    #expect(!center.showsUpdateCaption)
}

@Test func eachRowSaysOneShortLine() {
    #expect(AppPermission.screenRecording.detail == "See your screen")
    #expect(AppPermission.accessibility.detail == "Click and type for you")
    #expect(AppPermission.inputMonitoring.detail == "Let you interrupt it")
    #expect(AppPermission.microphone.detail == "Hear you")
    #expect(PermissionCopy.optionalTag == "Optional")
    #expect(PermissionGroups.optional == [.microphone])
    #expect(PermissionCopy.footer == "Your screen goes only to the model provider you choose. Audio stays on this Mac.")
    #expect(PermissionCopy.updateCaption == "macOS asks again after an update.")
}

/// Live: "Turn on" for Screen Recording makes macOS show its own prompt (Open System Settings,
/// Deny); System Settings does not open by itself. The row says so on the request path, and
/// "the list that opened" only once the app itself opened System Settings.
@MainActor
@Test func theWaitingLineSaysWhetherThePromptOrTheListIsUp() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    let center = makeCenter(sys, asked)
    let prompt = "Choose Open System Settings, then switch it on."
    let list = "Switch on Second Hand in the list that opened."
    #expect(PermissionRowLook.waitingOnRequestDetail == prompt && PermissionRowLook.waitingDetail == list)
    for p in [AppPermission.screenRecording, .accessibility, .inputMonitoring] {
        await center.grant(p)
        #expect(sys.events.last == "request \(p.rawValue)")
        #expect(center.look(p).detail == prompt, "\(p): the system's request is up")
        await center.grant(p) // asked by this build: the Settings pane
        #expect(sys.events.last == "settings \(p.rawValue)")
        #expect(center.look(p).detail == list, "\(p): the app opened the list")
    }
    // The microphone's request has Allow, and no list opens.
    await center.grant(.microphone)
    #expect(sys.events.last == "request microphone")
    #expect(center.look(.microphone).detail == "Choose Allow in the prompt.")
    #expect(PermissionRowLook.waitingOnAllowDetail == "Choose Allow in the prompt.")
    await center.grant(.microphone) // asked by this build: its Settings pane
    #expect(sys.events.last == "settings microphone")
    #expect(center.look(.microphone).detail == list)
}

/// The reset path ends in the system's request when the entry was cleared, and in the
/// Settings pane when it could not be.
@MainActor
@Test func theWaitingLineFollowsTheResetPath() async {
    for works in [true, false] {
        let sys = FakePermissionSystem()
        sys.resetSucceeds = works
        let asked = MemoryAsked()
        asked.asked = [.accessibility]
        asked.builds[.accessibility] = "build-old"
        let center = makeCenter(sys, asked)
        await center.grant(.accessibility)
        #expect(sys.events.last == (works ? "request accessibility" : "settings accessibility"))
        #expect(center.look(.accessibility).detail == (works ? PermissionRowLook.waitingOnRequestDetail : PermissionRowLook.waitingDetail), "\(works)")
        await center.fix(.accessibility)
        #expect(center.look(.accessibility).detail == (works ? PermissionRowLook.waitingOnRequestDetail : PermissionRowLook.waitingDetail),
                "Fix: \(works)")
    }
}

@Test func eachStateHasOneThingOnTheRight() {
    var f = PermissionFlow(.screenRecording, asked: false)
    var look = PermissionRowLook(f, now: at(0))
    #expect(look.trailing == .turnOn && look.statusText == nil && look.detail == "See your screen" && !look.showsFix)
    #expect(PermissionRowLook.turnOnTitle == "Turn on" && look.turnOnLabel == "Turn on Screen Recording")
    #expect(look.accessibilityLabel == "Screen Recording, off")

    _ = f.grant(now: at(0), build: "b")
    look = PermissionRowLook(f, now: at(1))
    #expect(look.trailing == .waiting && look.statusText == "Waiting…")
    #expect(look.detail == "Choose Open System Settings, then switch it on.",
            "the row's line says what to do: macOS shows its own prompt, System Settings is not open yet")
    #expect(look.accessibilityLabel == "Screen Recording, waiting")

    f.observe(usable: false, live: true, now: at(2))
    look = PermissionRowLook(f, now: at(2))
    #expect(look.trailing == .restartNeeded && look.statusText == "Restart needed" && look.tone == .amber)
    #expect(look.detail == "See your screen" && look.accessibilityLabel == "Screen Recording, restart needed")

    f.observe(usable: true, live: nil, now: at(3))
    look = PermissionRowLook(f, now: at(3))
    #expect(look.trailing == .on && look.statusText == "On" && look.tone == .green && look.symbol == "checkmark.circle.fill")
    #expect(look.accessibilityLabel == "Screen Recording, on")

    let mic = PermissionRowLook(PermissionFlow(.microphone, asked: false), now: at(0))
    #expect(mic.isOptional && mic.accessibilityLabel == "Microphone, optional, off")
    #expect(!look.isOptional)
}

@Test func theMenuLineCountsWhatIsLeft() {
    func line(_ missing: [RunPermission], restart: [RunPermission] = []) -> String {
        MenuSetupState(missingPermissions: missing, restartNeeded: restart, missingKeys: [], cannotRun: nil, unknownSetup: nil)
            .line(setupName: "Anthropic Fast")
    }
    #expect(line(RunPermission.allCases) == "3 permissions needed…")
    #expect(line([.screenRecording, .inputMonitoring]) == "2 permissions needed…")
    #expect(line([.accessibility]) == "1 permission needed…")
    #expect(line([.screenRecording, .inputMonitoring], restart: [.screenRecording]) == "1 permission needed…", "what is off comes first")
    #expect(line([.screenRecording], restart: [.screenRecording]) == "Restart to finish…")
    #expect(MenuSetupState(missingPermissions: [.accessibility], restartNeeded: [], missingKeys: [], cannotRun: nil, unknownSetup: nil).fix
        == .permissions, "it opens the Permissions window")
}

@Test func theCommandBarCountsWhatIsLeft() throws {
    let three = try #require(RunPreflight.notice(missing: RunPermission.allCases, restartNeeded: []))
    #expect(three.text == "Turn on 3 permissions first." && three.action == .openPermissions)
    let one = try #require(RunPreflight.notice(missing: [.inputMonitoring], restartNeeded: []))
    #expect(one.text == "Turn on 1 permission first." && one.action == .openPermissions)
    let mixed = try #require(RunPreflight.notice(missing: [.screenRecording, .inputMonitoring], restartNeeded: [.screenRecording]))
    #expect(mixed.text == "Turn on 1 permission first." && mixed.action == .openPermissions)
    let restart = try #require(RunPreflight.notice(missing: [.screenRecording], restartNeeded: [.screenRecording]))
    #expect(restart.text == "Restart Second Hand to finish." && restart.action == .restart)
    #expect(RunPreflight.notice(missing: [], restartNeeded: []) == nil)
}
