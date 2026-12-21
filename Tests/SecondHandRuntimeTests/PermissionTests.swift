import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// MARK: - How often permission state is checked

@Test func permissionsArePolledOnlyWhileAWindowShowsThem() {
    #expect(PermissionPolling.interval(viewerVisible: false) == nil,
            "no window that shows permissions: no timer at all (the app checks on activation and when the menu opens)")
    #expect(PermissionPolling.interval(viewerVisible: true) == 1, "a window that says it updates live")
    #expect(PermissionPolling.liveProbeEvery == 1)
}

// MARK: - One permission's flow

private let t0 = Date(timeIntervalSince1970: 1_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

@Test func grantShowsTheSystemRequestOnceThenOpensSettings() {
    var f = PermissionFlow(.screenRecording, asked: false)
    #expect(f.status == .notGranted)
    #expect(f.grant(now: at(0)) == .showSystemRequest, "never asked: the system's own request, and not Settings too")
    #expect(f.status == .waiting && f.asked)
    var g = PermissionFlow(.screenRecording, asked: true)
    #expect(g.grant(now: at(0)) == .openSettings, "asked before: straight to the right Settings pane")
}

@Test func aGrantThisProcessCannotUseYetAsksForARestart() {
    var f = PermissionFlow(.screenRecording, asked: true)
    _ = f.grant(now: at(0))
    f.observe(usable: false, live: false, now: at(1))
    #expect(f.status == .waiting, "still waiting for the switch")
    f.observe(usable: false, live: true, now: at(2))
    #expect(f.status == .restartNeeded, "the system says yes; this process still cannot capture")
    f.observe(usable: false, live: false, now: at(3))
    #expect(f.status == .notGranted, "the switch went off again")
    f.observe(usable: true, live: nil, now: at(4))
    #expect(f.status == .granted)
    f.observe(usable: false, live: nil, now: at(5))
    #expect(f.status == .notGranted, "taken away")
}

@Test func aLongWaitOffersTheWayOutOfAStaleEntry() {
    var f = PermissionFlow(.inputMonitoring, asked: true)
    _ = f.grant(now: at(0))
    #expect(!f.showsStaleHelp(now: at(PermissionFlow.staleAfter - 1)))
    #expect(f.showsStaleHelp(now: at(PermissionFlow.staleAfter)))
    f.didReset()
    #expect(f.status == .notGranted && !f.asked, "after tccutil reset the system asks again")
    #expect(f.grant(now: at(30)) == .showSystemRequest)
}

@Test func eachStatusHasItsOwnLook() {
    var f = PermissionFlow(.screenRecording, asked: true)
    var look = PermissionRowLook(f, now: at(0))
    #expect(look.statusText == "Not granted" && look.tone == .neutral && look.action == .grant && !look.showsProgress)
    #expect(look.actionTitle == "Open System Settings", "asked before: the one button opens the pane")
    #expect(PermissionRowLook(PermissionFlow(.screenRecording, asked: false), now: at(0)).actionTitle == "Grant", "never asked: the system's own request")
    _ = f.grant(now: at(0))
    look = PermissionRowLook(f, now: at(1))
    #expect(look.statusText == "Waiting for you" && look.tone == .amber && look.showsProgress && look.action == nil)
    #expect(look.steps == ["1. Turn on Second Hand in System Settings.", "2. Come back here."])
    #expect(look.help == nil && !look.showsReset)
    look = PermissionRowLook(f, now: at(25))
    #expect(look.help?.contains("older build") == true && look.showsReset)
    f.observe(usable: false, live: true, now: at(26))
    look = PermissionRowLook(f, now: at(26))
    #expect(look.statusText == "Granted, restart needed" && look.tone == .amber && look.action == .restart && look.actionTitle == "Restart")
    f.observe(usable: true, live: nil, now: at(27))
    look = PermissionRowLook(f, now: at(27))
    #expect(look.statusText == "Granted" && look.tone == .green && look.action == nil && look.steps.isEmpty)
    #expect(Set([PermissionRowLook.Tone.neutral, .amber, .green]).count == 3)
}

@Test func permissionFacts() {
    #expect(AppPermission.screenRecording.tccServices == ["ScreenCapture"])
    #expect(AppPermission.accessibility.tccServices == ["Accessibility", "PostEvent"])
    #expect(AppPermission.inputMonitoring.tccServices == ["ListenEvent"])
    #expect(AppPermission.microphone.tccServices == ["Microphone"])
    #expect(AppPermission.allCases.filter(\.neededForRun).compactMap(\.runPermission) == RunPreflight.required)
    #expect(AppPermission.screenRecording.settingsURL.absoluteString.hasSuffix("Privacy_ScreenCapture"))
}

// MARK: - The coordinator, against a fake system

@MainActor
final class FakePermissionSystem: PermissionSystem {
    var usable: Set<AppPermission> = []
    var live: [AppPermission: Bool] = [:]
    var neverAskedAnswers: [AppPermission: Bool] = [:]
    private(set) var requests: [AppPermission] = []
    private(set) var settingsOpened: [AppPermission] = []
    private(set) var probes: [AppPermission] = []
    private(set) var resets: [String] = []

    func isUsable(_ p: AppPermission) -> Bool { usable.contains(p) }
    func liveState(_ p: AppPermission) async -> Bool? { probes.append(p); return live[p] }
    func neverAsked(_ p: AppPermission) -> Bool? { neverAskedAnswers[p] }
    func showSystemRequest(_ p: AppPermission) { requests.append(p) }
    func openSettings(_ p: AppPermission) { settingsOpened.append(p) }
    func reset(_ p: AppPermission, bundleID: String) async -> Bool { resets += p.tccServices.map { "\($0) \(bundleID)" }; return true }
}

final class MemoryAsked: AskedStore, @unchecked Sendable {
    var asked: Set<AppPermission> = []
    func wasAsked(_ p: AppPermission) -> Bool { asked.contains(p) }
    func setAsked(_ p: AppPermission, _ value: Bool) { if value { asked.insert(p) } else { asked.remove(p) } }
}

@MainActor
@Test func theCenterAsksOnceWaitsProbesAndReportsChanges() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .microphone]
    let asked = MemoryAsked()
    var clock = at(0)
    let center = PermissionCenter(system: sys, asked: asked, autoPoll: false, now: { clock })
    var changes: [String] = []
    center.onStatusChange = { p, s in changes.append("\(p.rawValue):\(s)") }
    #expect(center.missingForRun == [.screenRecording, .inputMonitoring])
    #expect(!center.allNeededGranted)
    #expect(center.pollInterval == nil, "a needed permission is missing, but no window shows it: no timer")

    center.grant(.screenRecording)
    #expect(sys.requests == [.screenRecording] && sys.settingsOpened.isEmpty, "first time: the system's request only")
    #expect(asked.wasAsked(.screenRecording), "remembered, so it is never shown twice")
    #expect(center.status(.screenRecording) == .waiting && center.anyWaiting)
    #expect(center.pollInterval == nil, "the timer belongs to the window that shows the row")
    center.setLive(true, for: "permissions")
    #expect(center.pollInterval == 1)
    center.grant(.screenRecording)
    #expect(sys.requests == [.screenRecording] && sys.settingsOpened == [.screenRecording], "second time: Settings")

    clock = at(1)
    await center.tick()
    #expect(sys.probes == [.screenRecording], "only the row waiting for a grant starts a probe")
    clock = at(2)
    await center.tick()
    #expect(sys.probes.filter { $0 == .screenRecording }.count == 2, "a waiting row is probed every second")

    sys.live[.screenRecording] = true
    clock = at(3)
    await center.tick()
    #expect(center.status(.screenRecording) == .restartNeeded)
    #expect(center.restartNeeded == [.screenRecording])
    #expect(changes.contains("screenRecording:restartNeeded"))
    #expect(!sys.probes.contains(.accessibility), "granted rows are not probed")
    clock = at(30)
    await center.tick()
    #expect(!sys.probes.contains(.inputMonitoring), "a missing row that is not waiting is never probed")
}

@MainActor
@Test func resetAsksAgainForOnePermissionOfThisAppOnly() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    asked.asked = [.inputMonitoring]
    let center = PermissionCenter(system: sys, asked: asked, autoPoll: false, now: { at(0) })
    await center.reset(.inputMonitoring, bundleID: "com.example.app")
    #expect(sys.resets == ["ListenEvent com.example.app"])
    #expect(sys.requests == [.inputMonitoring], "then the system's request again")
    #expect(center.status(.inputMonitoring) == .waiting)
}

@MainActor
@Test func resetRefusesAnEmptyBundleID() async {
    let sys = FakePermissionSystem()
    let center = PermissionCenter(system: sys, asked: MemoryAsked(), autoPoll: false, now: { at(0) })
    for id in ["", "   ", "\n", "not an id", "com.example.app; rm"] {
        await center.reset(.inputMonitoring, bundleID: id)
    }
    #expect(sys.resets.isEmpty, "tccutil reset <service> alone would clear every app's entry")
    #expect(sys.requests.isEmpty)
    #expect(PermissionReset.isValid(bundleID: "com.ben4mn.secondhand") && !PermissionReset.isValid(bundleID: nil))
}

@MainActor
@Test func theMicrophoneUsesTheSystemsOwnNeverAskedAnswer() {
    let sys = FakePermissionSystem()
    sys.neverAskedAnswers[.microphone] = false
    let center = PermissionCenter(system: sys, asked: MemoryAsked(), autoPoll: false, now: { at(0) })
    center.grant(.microphone)
    #expect(sys.requests.isEmpty && sys.settingsOpened == [.microphone], "the system says it asked already")
}

@MainActor
@Test func liveViewersPollEverySecond() {
    let sys = FakePermissionSystem()
    sys.usable = Set(AppPermission.allCases)
    let center = PermissionCenter(system: sys, asked: MemoryAsked(), autoPoll: false, now: { at(0) })
    center.refresh()
    #expect(center.allNeededGranted && center.pollInterval == nil)
    center.setLive(true, for: "permissions")
    #expect(center.pollInterval == 1)
    center.setLive(false, for: "permissions")
    #expect(center.pollInterval == nil)
    #expect(PermissionSummary.line(center) == "All set. Second Hand has every permission it needs.")
}

@MainActor
@Test func theHeadingFollowsTheStateAndARestartIsSaidOnce() async {
    #expect(PermissionHeading.title(off: 3, restartNeeded: false) == "Second Hand needs a few permissions")
    #expect(PermissionHeading.title(off: 1, restartNeeded: true) == "One permission left", "what is still off comes first")
    #expect(PermissionHeading.title(off: 0, restartNeeded: true) == "Restart Second Hand to finish")
    #expect(PermissionHeading.title(off: 0, restartNeeded: false) == "Second Hand has what it needs")

    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .microphone, .inputMonitoring]
    let center = PermissionCenter(system: sys, asked: MemoryAsked(), autoPoll: false, now: { at(0) })
    #expect(PermissionHeading.title(center) == "One permission left")
    #expect(PermissionSummary.line(center) == nil)
    center.grant(.screenRecording) // waiting: the probe runs for it
    sys.live[.screenRecording] = true
    await center.tick()
    #expect(center.status(.screenRecording) == .restartNeeded)
    #expect(PermissionHeading.title(center) == "Restart Second Hand to finish")
    #expect(PermissionSummary.line(center) == nil, "the row says it, with its Restart button: no third time below")
    #expect(PermissionSummary.restartRow(center) == .screenRecording)
    sys.usable.insert(.screenRecording)
    center.refresh()
    #expect(PermissionHeading.title(center) == "Second Hand has what it needs")
    // The microphone is optional: without it a run still has what it needs.
    sys.usable.remove(.microphone)
    center.refresh()
    #expect(PermissionHeading.title(center) == "Second Hand has what it needs")
}

// MARK: - Coming back after a restart

@Test func aRestartRemembersOnlyTheWindowAndTheStep() throws {
    let suite = "sh-resume-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ResumeStore(defaults: defaults)
    #expect(store.load() == nil)
    store.save(ResumePoint(window: .onboarding, step: 1))
    #expect(store.load() == ResumePoint(window: .onboarding, step: 1))
    #expect(Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("resume.") }) == ["resume.window", "resume.step"])
    store.clear()
    #expect(store.load() == nil)
    store.save(ResumePoint(window: .permissions, step: 0))
    #expect(store.load()?.window == .permissions)
}

@Test func theWindowMovesBesideSystemSettings() {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let p = PanelPlacement.besideSystemSettings(in: visible, size: CGSize(width: 520, height: 500))
    #expect(p == CGPoint(x: 1440 - 520 - 24, y: 200), "the right edge, centred top to bottom")
}

// MARK: - What the command bar and the menu say

@Test func aGrantThatNeedsARestartIsNamedAsSuch() throws {
    #expect(RunPreflight.notice(missing: [], restartNeeded: []) == nil)
    let restart = try #require(RunPreflight.notice(missing: [.screenRecording], restartNeeded: [.screenRecording]))
    #expect(restart.text == "Screen Recording is on. Restart Second Hand to use it." && restart.action == .restart)
    let both = try #require(RunPreflight.notice(missing: [.screenRecording, .inputMonitoring], restartNeeded: [.screenRecording]))
    #expect(both.text == "Second Hand needs Input Monitoring before it can run a task." && both.action == .openPermissions,
            "what is still off comes first")
    #expect(RunPreflight.statusLine(missing: [.screenRecording], restartNeeded: [.screenRecording], setupName: "x")
        == "Restart to finish: Screen Recording")
    #expect(RunPreflight.statusLine(missing: [.accessibility], restartNeeded: [], setupName: "x") == "Needs permission: Accessibility")
}

@Test func runStartsOnlyWhenEverythingIsReady() {
    let cat = TestCatalog.catalog
    let ok = ReadinessBanner(SetupGrader.grade(TestCatalog.fastSetup, catalog: cat), catalog: cat)
    func decide(_ task: String = "open TextEdit", running: Bool = false, keys: [ProviderKind] = [], perms: [RunPermission] = []) -> RunStartCheck {
        RunStartCheck.decide(task: task, isRunning: running, banner: ok, runAnyway: false, missingKeys: keys, missingPermissions: perms)
    }
    #expect(decide() == .start)
    #expect(decide("  ") == .notReady)
    #expect(decide(running: true) == .notReady)
    #expect(decide(keys: [.anthropic]) == .notReady)
    #expect(decide(perms: [.screenRecording]) == .missingPermissions([.screenRecording]), "checked last, just before the start")
}
