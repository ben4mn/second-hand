import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// MARK: - How often permission state is checked

@Test func permissionsArePolledOnlyWhileAWindowShowsThem() {
    #expect(PermissionPolling.interval(viewerVisible: false) == nil,
            "no window that shows permissions: no timer at all (the app checks on activation and when the menu opens)")
    #expect(PermissionPolling.interval(viewerVisible: true) == 1, "a window that says it updates live")
    #expect(PermissionPolling.liveProbeEvery == 2)
}

// MARK: - One permission's flow

private let t0 = Date(timeIntervalSince1970: 1_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

@Test func grantShowsTheSystemRequestOnceThenOpensSettings() {
    var f = PermissionFlow(.screenRecording, asked: false)
    #expect(f.status == .notGranted)
    #expect(f.grant(now: at(0), build: "b") == .showSystemRequest, "never asked: the system's own request, and not Settings too")
    #expect(f.status == .waiting && f.asked && f.askedBuild == "b")
    var g = PermissionFlow(.screenRecording, asked: true, askedBuild: "b")
    #expect(g.grant(now: at(0), build: "b") == .openSettings, "asked by this build: straight to the right Settings pane")
}

@Test func aGrantThisProcessCannotUseYetAsksForARestart() {
    var f = PermissionFlow(.screenRecording, asked: true, askedBuild: "b")
    _ = f.grant(now: at(0), build: "b")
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

@Test func aLongWaitOffersFix() {
    var f = PermissionFlow(.inputMonitoring, asked: true, askedBuild: "b")
    _ = f.grant(now: at(0), build: "b")
    #expect(!f.showsFix(now: at(PermissionFlow.fixAfter - 1)))
    #expect(f.showsFix(now: at(PermissionFlow.fixAfter)))
    f.didReset()
    #expect(f.status == .notGranted && !f.asked && f.askedBuild == nil, "after tccutil reset the system asks again")
    #expect(f.grant(now: at(30), build: "b") == .showSystemRequest)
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
    /// What `tccutil` would answer.
    var resetSucceeds = true
    /// Requests, Settings panes and resets, in order ("request x", "settings x", "reset <service> <id>").
    private(set) var events: [String] = []
    private(set) var probes: [AppPermission] = []
    var requests: [AppPermission] { events.compactMap { $0.hasPrefix("request ") ? AppPermission(rawValue: String($0.dropFirst(8))) : nil } }
    var settingsOpened: [AppPermission] { events.compactMap { $0.hasPrefix("settings ") ? AppPermission(rawValue: String($0.dropFirst(9))) : nil } }
    var resets: [String] { events.filter { $0.hasPrefix("reset ") }.map { String($0.dropFirst(6)) } }

    func isUsable(_ p: AppPermission) -> Bool { usable.contains(p) }
    func liveState(_ p: AppPermission) async -> Bool? { probes.append(p); return live[p] }
    func neverAsked(_ p: AppPermission) -> Bool? { neverAskedAnswers[p] }
    func showSystemRequest(_ p: AppPermission) { events.append("request \(p.rawValue)") }
    func openSettings(_ p: AppPermission) { events.append("settings \(p.rawValue)") }
    func reset(_ p: AppPermission, bundleID: String) async -> Bool {
        events += p.tccServices.map { "reset \($0) \(bundleID)" }
        return resetSucceeds
    }
}

final class MemoryAsked: AskedStore, @unchecked Sendable {
    var asked: Set<AppPermission> = []
    var builds: [AppPermission: String] = [:]
    var grantPending = false
    func wasAsked(_ p: AppPermission) -> Bool { asked.contains(p) }
    func setAsked(_ p: AppPermission, _ value: Bool) { if value { asked.insert(p) } else { asked.remove(p) } }
    func askedBuild(_ p: AppPermission) -> String? { builds[p] }
    func setAskedBuild(_ p: AppPermission, _ build: String?) { builds[p] = build }
    func setGrantPending(_ value: Bool) { grantPending = value }
}

@MainActor
private func newCenter(_ sys: FakePermissionSystem, _ asked: MemoryAsked = MemoryAsked(), bundleID: String? = "com.example.app",
                    now: @escaping () -> Date = { at(0) }) -> PermissionCenter {
    PermissionCenter(system: sys, asked: asked, build: FixedBuildIdentity("this-build"), bundleID: bundleID, autoPoll: false, now: now)
}

@MainActor
@Test func theCenterAsksOnceWaitsProbesAndReportsChanges() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .microphone]
    let asked = MemoryAsked()
    var clock = at(0)
    let center = newCenter(sys, asked, now: { clock })
    var changes: [String] = []
    center.onStatusChange = { p, s in changes.append("\(p.rawValue):\(s)") }
    #expect(center.missingForRun == [.screenRecording, .inputMonitoring])
    #expect(!center.allNeededGranted)
    #expect(center.pollInterval == nil, "a needed permission is missing, but no window shows it: no timer")

    await center.grant(.screenRecording)
    #expect(sys.requests == [.screenRecording] && sys.settingsOpened.isEmpty, "first time: the system's request only")
    #expect(asked.wasAsked(.screenRecording), "remembered, so it is never shown twice")
    #expect(center.status(.screenRecording) == .waiting && center.anyWaiting)
    #expect(center.pollInterval == nil, "the timer belongs to the window that shows the row")
    center.setLive(true, for: "permissions")
    #expect(center.pollInterval == 1)
    await center.grant(.screenRecording)
    #expect(sys.requests == [.screenRecording] && sys.settingsOpened == [.screenRecording], "second time: Settings")

    clock = at(1)
    await center.tick()
    #expect(Set(sys.probes) == [.screenRecording, .inputMonitoring], "every row this process cannot use is probed")
    clock = at(3)
    await center.tick()
    #expect(sys.probes.filter { $0 == .screenRecording }.count == 2, "every 2 s")

    sys.live[.screenRecording] = true
    clock = at(5)
    await center.tick()
    #expect(center.status(.screenRecording) == .restartNeeded)
    #expect(center.restartNeeded == [.screenRecording])
    #expect(changes.contains("screenRecording:restartNeeded"))
    #expect(!sys.probes.contains(.accessibility), "granted rows are not probed")
    #expect(!sys.probes.contains(.microphone), "the microphone's own answer is live: no probe")
}

@MainActor
@Test func fixAsksAgainForOnePermissionOfThisAppOnly() async {
    let sys = FakePermissionSystem()
    let asked = MemoryAsked()
    asked.asked = [.inputMonitoring]
    asked.builds[.inputMonitoring] = "this-build"
    let center = newCenter(sys, asked)
    await center.fix(.inputMonitoring)
    #expect(sys.resets == ["ListenEvent com.example.app"])
    #expect(sys.requests == [.inputMonitoring], "then the system's request again")
    #expect(center.status(.inputMonitoring) == .waiting)
}

@MainActor
@Test func fixRefusesAnEmptyBundleID() async {
    for id: String? in [nil, "", "   ", "\n", "not an id", "com.example.app; rm"] {
        let sys = FakePermissionSystem()
        let center = newCenter(sys, bundleID: id)
        await center.fix(.inputMonitoring)
        #expect(sys.resets.isEmpty, "tccutil reset <service> alone would clear every app's entry")
        #expect(sys.requests.isEmpty)
    }
    #expect(PermissionReset.isValid(bundleID: "com.ben4mn.secondhand") && !PermissionReset.isValid(bundleID: nil))
}

@MainActor
@Test func theMicrophoneUsesTheSystemsOwnNeverAskedAnswer() async {
    let sys = FakePermissionSystem()
    sys.neverAskedAnswers[.microphone] = false
    let asked = MemoryAsked()
    asked.builds[.microphone] = "this-build"
    await newCenter(sys, asked).grant(.microphone)
    #expect(sys.requests.isEmpty && sys.settingsOpened == [.microphone], "the system says this build asked already")

    let older = FakePermissionSystem()
    older.neverAskedAnswers[.microphone] = false
    await newCenter(older).grant(.microphone)
    #expect(older.resets == ["Microphone com.example.app"] && older.requests == [.microphone], "asked, by a build that did not say")

    let fresh = FakePermissionSystem()
    fresh.neverAskedAnswers[.microphone] = true
    let stale = MemoryAsked()
    stale.asked = [.microphone]
    stale.builds[.microphone] = "older-build"
    await newCenter(fresh, stale).grant(.microphone)
    #expect(fresh.events == ["request microphone"], "the system says never asked: its request, no reset")
}

@MainActor
@Test func liveViewersPollEverySecond() {
    let sys = FakePermissionSystem()
    sys.usable = Set(AppPermission.allCases)
    let center = newCenter(sys)
    center.refresh()
    #expect(center.allNeededGranted && center.pollInterval == nil)
    center.setLive(true, for: "permissions")
    #expect(center.pollInterval == 1)
    center.setLive(false, for: "permissions")
    #expect(center.pollInterval == nil)
    #expect(PermissionHeading.title(center) == "All set")
}

@MainActor
@Test func theHeadingFollowsTheStateAndARestartIsSaidOnce() async {
    let sys = FakePermissionSystem()
    sys.usable = [.accessibility, .microphone, .inputMonitoring]
    let center = newCenter(sys)
    #expect(PermissionHeading.title(center) == "1 permission left")
    #expect(!center.showsRestart)
    sys.live[.screenRecording] = true
    await center.appBecameActive()
    #expect(center.status(.screenRecording) == .restartNeeded)
    #expect(PermissionHeading.title(center) == "Restart to finish")
    #expect(center.showsRestart, "one Restart button, under the list")
    sys.usable.insert(.screenRecording)
    center.refresh()
    #expect(PermissionHeading.title(center) == "All set" && !center.showsRestart)
    // The microphone is optional: without it a run still has what it needs.
    sys.usable.remove(.microphone)
    center.refresh()
    #expect(PermissionHeading.title(center) == "All set")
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
    let rightEdgeX: CGFloat = 1440 - 520 - 24
    #expect(p == CGPoint(x: rightEdgeX, y: 200), "the right edge, centred top to bottom")
}

// MARK: - What the command bar and the menu say

@Test func aGrantThatNeedsARestartIsNamedAsSuch() throws {
    #expect(RunPreflight.notice(missing: [], restartNeeded: []) == nil)
    let restart = try #require(RunPreflight.notice(missing: [.screenRecording], restartNeeded: [.screenRecording]))
    #expect(restart.text == "Restart Second Hand to finish." && restart.action == .restart)
    let both = try #require(RunPreflight.notice(missing: [.screenRecording, .inputMonitoring], restartNeeded: [.screenRecording]))
    #expect(both.text == "Turn on 1 permission first." && both.action == .openPermissions, "what is still off comes first")
    #expect(RunPreflight.statusLine(missing: [.screenRecording], restartNeeded: [.screenRecording], setupName: "x") == "Restart to finish…")
    #expect(RunPreflight.statusLine(missing: [.accessibility], restartNeeded: [], setupName: "x") == "1 permission needed…")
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
