import CoreGraphics
import Foundation
import Observation

// The permission flow: one honest state per permission, the system's own request
// shown at most once per build, and a grant this process cannot use yet told apart from
// no grant.
//
// macOS keeps each grant with the code requirement of the build that asked. An ad-hoc
// signed build's requirement is its code directory hash, so after an update the stored
// grant belongs to the old build: the switch in System Settings may show on, and turning
// it off and on does not rewrite it. Only clearing the entry (`tccutil reset`) and asking
// again works, so the row's own button does that when the build that asked is not this one.
//
// What rests on Apple's documented behaviour, and what the owner must check on a real
// build, is listed in docs comments where it matters:
// - `CGRequestScreenCaptureAccess` / `CGRequestListenEventAccess` /
//   `AXIsProcessTrustedWithOptions(prompt)` / `AVCaptureDevice.requestAccess` show the
//   system's request; a second call does not show it again.
// - `CGPreflight*` answers for the calling process. A grant made while the app runs is
//   not seen by that process (observed for Screen Recording; Apple's text says the
//   change applies after relaunch). A fresh process sees it, which is what the live
//   probe relies on.

/// A permission the app asks for, in the order the Permissions window lists them.
public enum AppPermission: String, CaseIterable, Identifiable, Hashable, Sendable {
    case screenRecording
    case accessibility
    case microphone
    case inputMonitoring

    public var id: String { rawValue }

    public init(_ p: RunPermission) {
        switch p {
        case .screenRecording: self = .screenRecording
        case .accessibility: self = .accessibility
        case .inputMonitoring: self = .inputMonitoring
        }
    }

    /// The run permission this is, nil for the microphone (voice is optional).
    public var runPermission: RunPermission? {
        switch self {
        case .screenRecording: .screenRecording
        case .accessibility: .accessibility
        case .inputMonitoring: .inputMonitoring
        case .microphone: nil
        }
    }

    public var neededForRun: Bool { runPermission != nil }

    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .microphone: "Microphone"
        case .inputMonitoring: "Input Monitoring"
        }
    }

    /// The row's one line: what the permission is for.
    public var detail: String {
        switch self {
        case .screenRecording: "See your screen"
        case .accessibility: "Click and type for you"
        case .microphone: "Hear you"
        case .inputMonitoring: "Let you interrupt it"
        }
    }

    public var symbol: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "accessibility"
        case .microphone: "mic"
        case .inputMonitoring: "keyboard"
        }
    }

    /// The Privacy & Security pane for this permission.
    public var settingsURL: URL {
        let anchor = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    /// The TCC services `tccutil reset <service> <bundle id>` clears for this row: the
    /// `kTCCService` names without the prefix (tccutil(1): "tccutil reset AddressBook").
    /// Accessibility covers posting events too, as Hands need both.
    public var tccServices: [String] {
        switch self {
        case .screenRecording: ["ScreenCapture"]
        case .accessibility: ["Accessibility", "PostEvent"]
        case .microphone: ["Microphone"]
        case .inputMonitoring: ["ListenEvent"]
        }
    }

    /// Whether a fresh-process probe can tell the real state. The microphone's
    /// status is not cached per process, so it needs none.
    public var hasLiveProbe: Bool { self != .microphone }

    /// The system's own request is a prompt whose way on is its Open System Settings button
    /// (Screen Recording, Accessibility, Input Monitoring); the microphone's has Allow
    /// (`PermissionRowLook.waitingOnAllowDetail`).
    public var requestOpensSettings: Bool { self != .microphone }
}

public enum PermissionStatus: String, Hashable, Sendable, CustomStringConvertible {
    case notGranted
    /// Grant was pressed: waiting for the user's switch in System Settings.
    case waiting
    /// The system says granted, but this process cannot use it until it restarts.
    case restartNeeded
    case granted

    public var description: String { rawValue }
}

/// One permission's state machine. Pure: the caller does the system calls.
public struct PermissionFlow: Hashable, Sendable {
    /// After this long waiting with no change, the row offers Fix.
    public static let fixAfter: TimeInterval = 15

    public enum GrantStep: Hashable, Sendable {
        /// The system's own request (never asked before). Settings is not opened too.
        case showSystemRequest
        /// Asked before by this build: the right Settings pane.
        case openSettings
        /// Asked before by another build (or by a version that did not store its build):
        /// clear this app's entry (`tccutil reset`), then the system's request.
        case resetThenAsk
    }

    /// The main button's one decision.
    public static func step(asked: Bool, askedBuild: String?, currentBuild: String) -> GrantStep {
        guard asked else { return .showSystemRequest }
        return askedBuild == currentBuild ? .openSettings : .resetThenAsk
    }

    public let permission: AppPermission
    public private(set) var status: PermissionStatus = .notGranted
    public private(set) var waitingSince: Date?
    /// The system's request was shown once.
    public private(set) var asked: Bool
    /// The build that showed it (nil: not known, an earlier version did not store it).
    public private(set) var askedBuild: String?
    /// The wait follows the system's own request (its prompt is on screen), not a Settings
    /// pane the app opened.
    public private(set) var waitsOnRequest = false

    public init(_ permission: AppPermission, asked: Bool, askedBuild: String? = nil) {
        self.permission = permission
        self.asked = asked
        self.askedBuild = askedBuild
    }

    /// The system's own answer to "was it ever asked?", where it has one.
    public mutating func noteAsked(_ asked: Bool) { self.asked = asked }

    /// Grant was pressed by `build`: the row waits, and says what to do. On the reset path
    /// the build is noted only once the reset worked (`didAsk`).
    public mutating func grant(now: Date, build: String) -> GrantStep {
        let step = Self.step(asked: asked, askedBuild: askedBuild, currentBuild: build)
        if step != .resetThenAsk { didAsk(build: build) }
        startWaiting(now: now)
        waitsOnRequest = step == .showSystemRequest
        return step
    }

    /// What the wait follows: the system's request (`true`) or a Settings pane the app opened.
    public mutating func noteRequestShown(_ shown: Bool) { waitsOnRequest = shown }

    /// The system's request was shown by `build`.
    public mutating func didAsk(build: String) {
        asked = true
        askedBuild = build
    }

    /// Waiting for the user's switch, from `now`.
    public mutating func startWaiting(now: Date) {
        status = .waiting
        waitingSince = now
        waitsOnRequest = false
    }

    /// A check. `usable`: this process can use it now. `live`: the system's real answer
    /// from outside this process's cache, nil when unknown.
    public mutating func observe(usable: Bool, live: Bool?, now: Date) {
        if usable {
            status = .granted
            waitingSince = nil
        } else if live == true {
            status = .restartNeeded
            waitingSince = nil
        } else if status != .waiting {
            status = .notGranted
        }
    }

    /// Waited a while with no change: the row offers Fix.
    public func showsFix(now: Date) -> Bool {
        guard status == .waiting, let since = waitingSince else { return false }
        return now.timeIntervalSince(since) >= Self.fixAfter
    }

    /// `tccutil reset` ran for this permission: the system will ask again.
    public mutating func didReset() {
        asked = false
        askedBuild = nil
        status = .notGranted
        waitingSince = nil
    }
}

/// What a permission row shows: its name, one line, and one thing on the right.
public struct PermissionRowLook: Hashable, Sendable {
    public enum Tone: Hashable, Sendable { case neutral, amber, green }
    /// The right-hand side: a Turn on button, a spinner, the restart symbol, or the check.
    public enum Trailing: Hashable, Sendable { case turnOn, waiting, restartNeeded, on }

    public static let turnOnTitle = "Turn on"
    public static let waitingText = "Waiting…"
    public static let waitingDetail = "Switch on Second Hand in the list that opened."
    /// While the system's request is on screen: System Settings has not opened yet.
    public static let waitingOnRequestDetail = "Choose Open System Settings, then switch it on."
    /// While the microphone's request is on screen: it has Allow, and no list opens.
    public static let waitingOnAllowDetail = "Choose Allow in the prompt."
    public static let fixTitle = "Fix"
    public static let fixHelp = "Clears this permission for Second Hand and asks macOS again"

    public var title: String
    /// The secondary line: what it is for, or what to do while waiting.
    public var detail: String
    public var trailing: Trailing
    /// "Waiting…", "Restart needed", "On"; nil when the Turn on button says it.
    public var statusText: String?
    /// The status symbol (nil with the Turn on button). While waiting it stands in for the
    /// spinner when Reduce Motion is on.
    public var symbol: String?
    public var tone: Tone
    /// The small Fix button beside the spinner, after `PermissionFlow.fixAfter`.
    public var showsFix: Bool
    /// The microphone: tagged Optional, listed apart.
    public var isOptional: Bool
    /// What a screen reader reads for the row: "Screen Recording, on".
    public var accessibilityLabel: String
    /// The Turn on button's name for a screen reader: "Turn on Screen Recording".
    public var turnOnLabel: String

    public init(_ flow: PermissionFlow, now: Date) {
        let p = flow.permission
        title = p.title
        detail = p.detail
        isOptional = !p.neededForRun
        turnOnLabel = "\(Self.turnOnTitle) \(p.title)"
        showsFix = false
        let state: String
        switch flow.status {
        case .notGranted:
            trailing = .turnOn
            statusText = nil
            symbol = nil
            tone = .neutral
            state = "off"
        case .waiting:
            trailing = .waiting
            statusText = Self.waitingText
            symbol = "hourglass"
            tone = .neutral
            detail = !flow.waitsOnRequest ? Self.waitingDetail : p.requestOpensSettings ? Self.waitingOnRequestDetail : Self.waitingOnAllowDetail
            showsFix = flow.showsFix(now: now)
            state = "waiting"
        case .restartNeeded:
            trailing = .restartNeeded
            statusText = "Restart needed"
            symbol = "arrow.clockwise.circle.fill"
            tone = .amber
            state = "restart needed"
        case .granted:
            trailing = .on
            statusText = "On"
            symbol = "checkmark.circle.fill"
            tone = .green
            state = "on"
        }
        accessibilityLabel = isOptional ? "\(p.title), optional, \(state)" : "\(p.title), \(state)"
    }
}

/// How often permission state is checked. Only a window that shows permissions keeps a
/// timer; with none open, the app checks when it becomes active and when the menu opens.
public enum PermissionPolling {
    /// 1 s while a window that shows permissions is open, else no timer at all.
    public static func interval(viewerVisible: Bool) -> TimeInterval? {
        viewerVisible ? 1 : nil
    }

    /// The live probe (a short-lived process) runs for every permission this process
    /// cannot use, at most this often per permission.
    public static let liveProbeEvery: TimeInterval = 2
}

// MARK: - The system, behind a protocol

/// The system calls the flow needs. The app uses the real one; tests use fakes.
@MainActor
public protocol PermissionSystem: AnyObject {
    /// What this process can use now (cached per process for some kinds).
    func isUsable(_ p: AppPermission) -> Bool
    /// The real state, checked outside this process's cache; nil when unknown.
    func liveState(_ p: AppPermission) async -> Bool?
    /// The system's own "never asked", where it has one (the microphone); nil otherwise.
    func neverAsked(_ p: AppPermission) -> Bool?
    func showSystemRequest(_ p: AppPermission)
    func openSettings(_ p: AppPermission)
    /// `tccutil reset <service> <bundleID>` for this permission's services.
    func reset(_ p: AppPermission, bundleID: String) async -> Bool
}

/// What the app remembers about its permission requests: which permissions it showed the
/// system's request for (no request twice), which build did, and whether a grant may be
/// in progress (macOS may quit the app for it; the next launch comes back to the list).
public protocol AskedStore: Sendable {
    func wasAsked(_ p: AppPermission) -> Bool
    func setAsked(_ p: AppPermission, _ value: Bool)
    /// The build that showed the request; nil when not known.
    func askedBuild(_ p: AppPermission) -> String?
    func setAskedBuild(_ p: AppPermission, _ build: String?)
    /// A permission button was pressed and not everything needed is on yet.
    var grantPending: Bool { get }
    func setGrantPending(_ value: Bool)
}

/// `permissions.asked.<permission>`, `permissions.askedBuild.<permission>` and
/// `permissions.grantPending` in `UserDefaults`.
public struct UserDefaultsAskedStore: AskedStore, @unchecked Sendable {
    public let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func wasAsked(_ p: AppPermission) -> Bool { defaults.bool(forKey: "permissions.asked.\(p.rawValue)") }
    public func setAsked(_ p: AppPermission, _ value: Bool) { defaults.set(value, forKey: "permissions.asked.\(p.rawValue)") }
    public func askedBuild(_ p: AppPermission) -> String? { defaults.string(forKey: "permissions.askedBuild.\(p.rawValue)") }
    public func setAskedBuild(_ p: AppPermission, _ build: String?) {
        if let build { defaults.set(build, forKey: "permissions.askedBuild.\(p.rawValue)") } else {
            defaults.removeObject(forKey: "permissions.askedBuild.\(p.rawValue)")
        }
    }
    public var grantPending: Bool { defaults.bool(forKey: "permissions.grantPending") }
    public func setGrantPending(_ value: Bool) {
        if value { defaults.set(true, forKey: "permissions.grantPending") } else { defaults.removeObject(forKey: "permissions.grantPending") }
    }
}

// MARK: - The coordinator

/// Every permission's flow, its checks and its polling. The views read it directly.
@MainActor
@Observable
public final class PermissionCenter {
    public private(set) var flows: [AppPermission: PermissionFlow]
    /// The time of the last check (the Fix button reads it).
    public private(set) var checkedAt: Date
    /// The return flag as the app started: macOS may have quit the app during a grant.
    public let launchedWithGrantPending: Bool

    @ObservationIgnored public let system: any PermissionSystem
    @ObservationIgnored private let asked: any AskedStore
    /// This build's identity (`BuildIdentity`), read once.
    @ObservationIgnored public let build: String
    @ObservationIgnored private let bundleID: String?
    @ObservationIgnored private let autoPoll: Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var viewers: Set<String> = []
    @ObservationIgnored private var lastLive: [AppPermission: Bool] = [:]
    @ObservationIgnored private var lastProbe: [AppPermission: Date] = [:]
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var pollerInterval: TimeInterval?
    /// A row changed status (the app keeps its window in view and brings it forward).
    @ObservationIgnored public var onStatusChange: ((AppPermission, PermissionStatus) -> Void)?

    /// `bundleID`: this app's, for `tccutil reset` (nil or not valid: no reset ever runs).
    public init(system: any PermissionSystem, asked: any AskedStore, build: any BuildIdentity, bundleID: String?,
                autoPoll: Bool = true, now: @escaping () -> Date = Date.init) {
        self.system = system
        self.asked = asked
        self.build = build.current
        self.bundleID = bundleID
        self.autoPoll = autoPoll
        self.now = now
        launchedWithGrantPending = asked.grantPending
        checkedAt = now()
        flows = Dictionary(uniqueKeysWithValues: AppPermission.allCases.map {
            ($0, PermissionFlow($0, asked: asked.wasAsked($0), askedBuild: asked.askedBuild($0)))
        })
        refresh()
    }

    public func status(_ p: AppPermission) -> PermissionStatus { flows[p]?.status ?? .notGranted }
    public func look(_ p: AppPermission) -> PermissionRowLook { PermissionRowLook(flows[p] ?? PermissionFlow(p, asked: false), now: checkedAt) }

    /// Needed permissions this process cannot use yet (restart-needed included).
    public var missingForRun: [RunPermission] {
        RunPreflight.missing { status(AppPermission($0)) == .granted }
    }

    public var restartNeeded: [AppPermission] { AppPermission.allCases.filter { status($0) == .restartNeeded } }
    public var allNeededGranted: Bool { missingForRun.isEmpty }
    public var anyWaiting: Bool { flows.values.contains { $0.status == .waiting } }
    /// One Restart button under the list when any row needs it.
    public var showsRestart: Bool { !restartNeeded.isEmpty }
    /// The three needed permissions, in list order.
    public var progress: PermissionProgress { PermissionProgress(statuses: PermissionGroups.needed.map(status)) }
    /// This app's bundle id is one `tccutil reset` may take (Fix is offered).
    public var canFix: Bool { PermissionReset.isValid(bundleID: bundleID) }

    /// A needed permission is off and was asked by another build: macOS will ask again.
    public var showsUpdateCaption: Bool {
        PermissionGroups.needed.contains { p in
            guard let f = flows[p], f.status == .notGranted || f.status == .waiting else { return false }
            return f.asked && f.askedBuild != build
        }
    }

    public var pollInterval: TimeInterval? {
        PermissionPolling.interval(viewerVisible: !viewers.isEmpty)
    }

    /// Checks what this process can use (cheap; no probe).
    public func refresh() {
        let t = now()
        for p in AppPermission.allCases {
            update(p) { $0.observe(usable: system.isUsable(p), live: lastLive[p], now: t) }
        }
        checkedAt = t
        updatePolling()
    }

    /// One poll: what this process can use, then, while a window shows permissions, the
    /// live probe for every row this process cannot use (a switch flipped in System
    /// Settings shows without the row's button pressed).
    public func tick() async {
        refresh()
        if !viewers.isEmpty { await probe() }
        checkedAt = now()
        updatePolling()
    }

    /// The app became active: one check with the probe, with or without a window open.
    public func appBecameActive() async {
        refresh()
        await probe()
        checkedAt = now()
    }

    private func probe() async {
        for p in AppPermission.allCases where p.hasLiveProbe && status(p) != .granted {
            let t = now()
            if let last = lastProbe[p], t.timeIntervalSince(last) < PermissionPolling.liveProbeEvery { continue }
            lastProbe[p] = t
            // Unknown (the probe did not answer): the last known answer stands.
            if let live = await system.liveState(p) { lastLive[p] = live }
            update(p) { $0.observe(usable: system.isUsable(p), live: lastLive[p], now: t) }
        }
    }

    /// The row's button: the system's own request if this build never asked; the Settings
    /// pane if it did; if another build asked, this app's entry cleared and asked again.
    public func grant(_ p: AppPermission) async {
        let t = now()
        var step: PermissionFlow.GrantStep = .openSettings
        update(p) { flow in
            if let never = system.neverAsked(p) { flow.noteAsked(!never) }
            step = flow.grant(now: t, build: build)
        }
        notePress()
        lastProbe[p] = nil
        switch step {
        case .showSystemRequest:
            remember(p)
            system.showSystemRequest(p)
        case .openSettings:
            remember(p)
            system.openSettings(p)
        case .resetThenAsk:
            await resetAndAsk(p)
        }
        updatePolling(restart: true)
    }

    public func openSettings(_ p: AppPermission) { system.openSettings(p) }

    /// Fix: clears this app's entry for one permission (`tccutil`), then asks again; the
    /// wait starts over. Refused without a valid bundle id.
    public func fix(_ p: AppPermission) async {
        guard canFix else { return }
        let t = now()
        update(p) { $0.startWaiting(now: t) }
        notePress()
        lastProbe[p] = nil
        await resetAndAsk(p)
        updatePolling(restart: true)
    }

    /// `tccutil reset` for this app only, then the system's request. When the entry cannot
    /// be cleared (no valid bundle id, or `tccutil` failed): the Settings pane, where it can
    /// be removed by hand, and this build is not noted, so the next press tries again.
    private func resetAndAsk(_ p: AppPermission) async {
        // An empty bundle id is refused: `tccutil reset <service>` alone would clear every app's.
        guard let id = bundleID, PermissionReset.isValid(bundleID: id), await system.reset(p, bundleID: id) else {
            update(p) { $0.noteRequestShown(false) }
            system.openSettings(p)
            return
        }
        lastLive[p] = nil
        update(p) {
            $0.didAsk(build: build)
            $0.noteRequestShown(true)
        }
        remember(p)
        system.showSystemRequest(p)
    }

    private func remember(_ p: AppPermission) {
        asked.setAsked(p, true)
        asked.setAskedBuild(p, build)
    }

    /// A permission button was pressed: a macOS Quit & Reopen comes back to the list.
    /// Nothing to come back for when every needed permission is on.
    private func notePress() {
        if !allNeededGranted, !asked.grantPending { asked.setGrantPending(true) }
    }

    /// A window that shows permission state live opened (`on`) or closed.
    public func setLive(_ on: Bool, for viewer: String) {
        if on { viewers.insert(viewer) } else { viewers.remove(viewer) }
        refresh()
    }

    /// The user closed a window that shows permissions: with no other one open, the next
    /// launch opens nothing for a grant.
    public func closedByHand(_ viewer: String) {
        viewers.remove(viewer)
        if viewers.isEmpty { forgetPendingGrant() }
        updatePolling()
    }

    /// The user quit the app by hand: the next launch opens nothing for a grant.
    public func forgetPendingGrant() {
        if asked.grantPending { asked.setGrantPending(false) }
    }

    private func update(_ p: AppPermission, _ change: (inout PermissionFlow) -> Void) {
        guard var flow = flows[p] else { return }
        let before = flow.status
        change(&flow)
        if flow != flows[p] { flows[p] = flow }
        guard flow.status != before else { return }
        onStatusChange?(p, flow.status)
        if allNeededGranted, asked.grantPending { asked.setGrantPending(false) } // nothing left to come back for
    }

    private func updatePolling(restart: Bool = false) {
        guard autoPoll else { return }
        let interval = pollInterval
        guard restart || interval != pollerInterval else { return }
        poller?.cancel()
        poller = nil
        pollerInterval = interval
        guard let interval else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                await self.tick()
            }
        }
    }
}

/// `tccutil reset` takes one app's bundle id; without one it would reset every app.
public enum PermissionReset {
    public static func isValid(bundleID: String?) -> Bool {
        guard let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") } && id.contains(".")
    }
}

/// The list's one-line headline, which follows the state: what is still off comes first,
/// then a restart, then done. Only the permissions a run needs count.
public enum PermissionHeading {
    /// `on`: needed permissions granted; `restart`: granted but waiting for a restart.
    public static func title(on: Int, restart: Int, needed: Int = PermissionGroups.needed.count) -> String {
        let off = max(0, needed - on - restart)
        if off == 0 { return restart == 0 ? "All set" : "Restart to finish" }
        if off == needed { return "Second Hand needs \(PermissionCopy.count(needed))" }
        return "\(PermissionCopy.count(off)) left"
    }

    public static func isAllSet(on: Int, restart: Int, needed: Int = PermissionGroups.needed.count) -> Bool {
        on >= needed
    }

    @MainActor
    public static func title(_ center: PermissionCenter) -> String {
        let p = center.progress
        return title(on: p.onCount, restart: p.restartCount, needed: p.segments.count)
    }

    @MainActor
    public static func isAllSet(_ center: PermissionCenter) -> Bool { center.progress.onCount == center.progress.segments.count }
}

/// The small indicator under the headline: one segment per needed permission.
public struct PermissionProgress: Hashable, Sendable {
    public enum Segment: Hashable, Sendable { case off, restart, on }
    public static let label = "Permissions turned on"

    public let segments: [Segment]

    public init(statuses: [PermissionStatus]) {
        segments = statuses.map {
            switch $0 {
            case .granted: .on
            case .restartNeeded: .restart
            case .notGranted, .waiting: .off
            }
        }
    }

    public var onCount: Int { segments.filter { $0 == .on }.count }
    public var restartCount: Int { segments.filter { $0 == .restart }.count }
    /// "1 of 3 on".
    public var accessibilityValue: String { "\(onCount) of \(segments.count) on" }
}

/// The list's fixed words.
public enum PermissionCopy {
    public static let footer = "Your screen goes only to the model provider you choose. Audio stays on this Mac."
    public static let updateCaption = "macOS asks again after an update."
    public static let restartTitle = "Restart Second Hand"
    public static let restartHelp = "Quit and reopen Second Hand so it can use the permissions"
    public static let optionalTag = "Optional"

    /// "1 permission", "3 permissions".
    public static func count(_ n: Int) -> String { n == 1 ? "1 permission" : "\(n) permissions" }
}

// MARK: - Coming back after a restart

/// Where to come back to after a restart (ours, or macOS's "Quit & Reopen"): a window
/// and a step, nothing else.
public struct ResumePoint: Hashable, Sendable {
    public enum Window: String, Sendable { case permissions, onboarding, settings }
    public var window: Window
    public var step: Int

    public init(window: Window, step: Int) {
        self.window = window
        self.step = step
    }
}

/// `resume.window` and `resume.step` in `UserDefaults`.
public struct ResumeStore: @unchecked Sendable {
    public let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func save(_ point: ResumePoint) {
        defaults.set(point.window.rawValue, forKey: "resume.window")
        defaults.set(point.step, forKey: "resume.step")
    }

    public func load() -> ResumePoint? {
        guard let raw = defaults.string(forKey: "resume.window"), let w = ResumePoint.Window(rawValue: raw) else { return nil }
        return ResumePoint(window: w, step: defaults.integer(forKey: "resume.step"))
    }

    public func clear() {
        defaults.removeObject(forKey: "resume.window")
        defaults.removeObject(forKey: "resume.step")
    }
}

extension PanelPlacement {
    /// A window kept beside System Settings while a grant is in progress: the right
    /// edge of the screen, centred top to bottom.
    public static func besideSystemSettings(in visible: CGRect, size: CGSize) -> CGPoint {
        CGPoint(x: visible.maxX - size.width - 24, y: visible.midY - size.height / 2)
    }
}

/// The permissions a run needs, and apart from them, tagged Optional, the others: "All
/// set" is said about the needed ones only, so it agrees with an optional row that is off.
public enum PermissionGroups {
    public static let needed = AppPermission.allCases.filter(\.neededForRun)
    public static let optional = AppPermission.allCases.filter { !$0.neededForRun }
}
