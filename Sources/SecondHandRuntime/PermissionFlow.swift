import CoreGraphics
import Foundation
import Observation

// The permission flow: one honest state per permission, the system's own request
// shown at most once, and a grant this process cannot use yet told apart from no grant.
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

    public var detail: String {
        switch self {
        case .screenRecording: "Lets the agent see the screen."
        case .accessibility: "Lets the agent move the pointer and type."
        case .microphone: "Lets you talk to the agent (macOS 26 or later)."
        case .inputMonitoring: "Lets your own mouse and keyboard interrupt the agent."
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
    /// After this long waiting with no change, the row offers the stale-entry help.
    public static let staleAfter: TimeInterval = 20

    public enum GrantStep: Hashable, Sendable {
        /// The system's own request (never asked before). Settings is not opened too.
        case showSystemRequest
        /// Asked before: the right Settings pane.
        case openSettings
    }

    public let permission: AppPermission
    public private(set) var status: PermissionStatus = .notGranted
    public private(set) var waitingSince: Date?
    /// The system's request was shown once.
    public private(set) var asked: Bool

    public init(_ permission: AppPermission, asked: Bool) {
        self.permission = permission
        self.asked = asked
    }

    /// The system's own answer to "was it ever asked?", where it has one.
    public mutating func noteAsked(_ asked: Bool) { self.asked = asked }

    /// Grant was pressed.
    public mutating func grant(now: Date) -> GrantStep {
        let step: GrantStep = asked ? .openSettings : .showSystemRequest
        asked = true
        status = .waiting
        waitingSince = now
        return step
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

    /// Waited a while with no change: the switch may belong to an older build.
    public func showsStaleHelp(now: Date) -> Bool {
        guard status == .waiting, let since = waitingSince else { return false }
        return now.timeIntervalSince(since) >= Self.staleAfter
    }

    /// `tccutil reset` ran for this permission: the system will ask again.
    public mutating func didReset() {
        asked = false
        status = .notGranted
        waitingSince = nil
    }
}

/// What a permission row shows.
public struct PermissionRowLook: Hashable, Sendable {
    public enum Tone: Hashable, Sendable { case neutral, amber, green }
    public enum Action: Hashable, Sendable { case grant, restart }

    public var statusText: String
    public var symbol: String
    public var tone: Tone
    public var showsProgress: Bool
    /// Numbered steps while waiting.
    public var steps: [String]
    /// The stale-entry help after a long wait.
    public var help: String?
    public var showsReset: Bool
    public var action: Action?
    /// The one main button: "Grant" before the system has asked, "Open System Settings" after
    /// (both start the grant), "Restart".
    public var actionTitle: String? {
        switch action {
        case .grant?: asked ? "Open System Settings" : "Grant"
        case .restart?: "Restart"
        case nil: nil
        }
    }
    /// The system has shown its request for this permission before.
    public var asked: Bool

    public init(_ flow: PermissionFlow, now: Date) {
        asked = flow.asked
        steps = []
        help = nil
        showsReset = false
        showsProgress = false
        switch flow.status {
        case .notGranted:
            statusText = "Not granted"
            symbol = "circle"
            tone = .neutral
            action = .grant
        case .waiting:
            statusText = "Waiting for you"
            symbol = "hourglass"
            tone = .amber
            showsProgress = true
            action = nil
            steps = ["1. Turn on Second Hand in System Settings.", "2. Come back here."]
            if flow.showsStaleHelp(now: now) {
                help = "Still off? The switch may belong to an older build of Second Hand. Remove Second Hand from the list with the minus button and add it again, or press Reset this permission."
                showsReset = true
            }
        case .restartNeeded:
            statusText = "Granted, restart needed"
            symbol = "arrow.clockwise.circle.fill"
            tone = .amber
            action = .restart
        case .granted:
            statusText = "Granted"
            symbol = "checkmark.circle.fill"
            tone = .green
            action = nil
        }
    }
}

/// How often permission state is checked. Only a window that shows permissions keeps a
/// timer; with none open, the app checks when it becomes active and when the menu opens.
public enum PermissionPolling {
    /// 1 s while a window that shows permissions is open, else no timer at all.
    public static func interval(viewerVisible: Bool) -> TimeInterval? {
        viewerVisible ? 1 : nil
    }

    /// The live probe (a short-lived process) runs only for a row waiting for a grant,
    /// once a second at most.
    public static let liveProbeEvery: TimeInterval = 1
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

/// Which permissions the app has shown the system's request for (no request twice).
public protocol AskedStore: Sendable {
    func wasAsked(_ p: AppPermission) -> Bool
    func setAsked(_ p: AppPermission, _ value: Bool)
}

/// One flag per permission in `UserDefaults`.
public struct UserDefaultsAskedStore: AskedStore, @unchecked Sendable {
    public let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func wasAsked(_ p: AppPermission) -> Bool { defaults.bool(forKey: "permissions.asked.\(p.rawValue)") }
    public func setAsked(_ p: AppPermission, _ value: Bool) { defaults.set(value, forKey: "permissions.asked.\(p.rawValue)") }
}

// MARK: - The coordinator

/// Every permission's flow, its checks and its polling. The views read it directly.
@MainActor
@Observable
public final class PermissionCenter {
    public private(set) var flows: [AppPermission: PermissionFlow]
    /// The time of the last check (the stale-entry help reads it).
    public private(set) var checkedAt: Date

    @ObservationIgnored public let system: any PermissionSystem
    @ObservationIgnored private let asked: any AskedStore
    @ObservationIgnored private let autoPoll: Bool
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var viewers: Set<String> = []
    @ObservationIgnored private var lastLive: [AppPermission: Bool] = [:]
    @ObservationIgnored private var lastProbe: [AppPermission: Date] = [:]
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var pollerInterval: TimeInterval?
    /// A row changed status (the app keeps its window in view and brings it forward).
    @ObservationIgnored public var onStatusChange: ((AppPermission, PermissionStatus) -> Void)?

    public init(system: any PermissionSystem, asked: any AskedStore, autoPoll: Bool = true, now: @escaping () -> Date = Date.init) {
        self.system = system
        self.asked = asked
        self.autoPoll = autoPoll
        self.now = now
        checkedAt = now()
        flows = Dictionary(uniqueKeysWithValues: AppPermission.allCases.map { ($0, PermissionFlow($0, asked: asked.wasAsked($0))) })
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

    /// One poll: what this process can use, then the live probe for a row waiting for a
    /// grant (no other row starts a process).
    public func tick() async {
        refresh()
        for p in AppPermission.allCases where p.hasLiveProbe && status(p) == .waiting {
            let t = now()
            if let last = lastProbe[p], t.timeIntervalSince(last) < PermissionPolling.liveProbeEvery { continue }
            lastProbe[p] = t
            let live = await system.liveState(p)
            lastLive[p] = live
            update(p) { $0.observe(usable: system.isUsable(p), live: live, now: t) }
        }
        checkedAt = now()
        updatePolling()
    }

    /// Grant: the system's own request if it was never asked, else the Settings pane.
    public func grant(_ p: AppPermission) {
        let t = now()
        var step: PermissionFlow.GrantStep = .openSettings
        update(p) { flow in
            if let never = system.neverAsked(p) { flow.noteAsked(!never) }
            step = flow.grant(now: t)
        }
        asked.setAsked(p, true)
        lastProbe[p] = nil
        switch step {
        case .showSystemRequest: system.showSystemRequest(p)
        case .openSettings: system.openSettings(p)
        }
        updatePolling(restart: true)
    }

    public func openSettings(_ p: AppPermission) { system.openSettings(p) }

    /// Clears this app's decision for one permission (`tccutil`), then asks again. An
    /// empty bundle id is refused: `tccutil reset <service>` alone would clear every app's.
    public func reset(_ p: AppPermission, bundleID: String) async {
        guard PermissionReset.isValid(bundleID: bundleID) else { return }
        _ = await system.reset(p, bundleID: bundleID)
        asked.setAsked(p, false)
        lastLive[p] = nil
        update(p) { $0.didReset() }
        grant(p)
    }

    /// A window that shows permission state live opened (`on`) or closed.
    public func setLive(_ on: Bool, for viewer: String) {
        if on { viewers.insert(viewer) } else { viewers.remove(viewer) }
        refresh()
    }

    private func update(_ p: AppPermission, _ change: (inout PermissionFlow) -> Void) {
        guard var flow = flows[p] else { return }
        let before = flow.status
        change(&flow)
        if flow != flows[p] { flows[p] = flow }
        if flow.status != before { onStatusChange?(p, flow.status) }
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

/// The Permissions window's heading, which follows the state: what is still off comes
/// first, then a restart, then done. Only the permissions a run needs count.
public enum PermissionHeading {
    @MainActor
    public static func title(_ center: PermissionCenter) -> String {
        title(off: center.missingForRun.filter { center.status(AppPermission($0)) != .restartNeeded }.count,
              restartNeeded: center.missingForRun.contains { center.status(AppPermission($0)) == .restartNeeded })
    }

    /// `off`: needed permissions not granted; `restartNeeded`: a needed one is granted but
    /// waits for a restart.
    public static func title(off: Int, restartNeeded: Bool) -> String {
        switch off {
        case 0: restartNeeded ? "Restart Second Hand to finish" : "Second Hand has what it needs"
        case 1: "One permission left"
        default: "Second Hand needs a few permissions"
        }
    }
}

/// The line under the rows where there is no heading (onboarding, the Settings tab).
/// A restart is said once, by its row (status and the Restart button), not here.
public enum PermissionSummary {
    @MainActor
    public static func line(_ center: PermissionCenter) -> String? {
        center.allNeededGranted && center.restartNeeded.isEmpty ? "All set. Second Hand has every permission it needs." : nil
    }

    /// The welcome guide's line beside Continue while a needed permission is off: which,
    /// and that they can wait. Nil when all are granted.
    @MainActor
    public static func stillOff(_ center: PermissionCenter) -> String? {
        let off = PermissionGroups.needed.filter { center.status($0) != .granted }
        guard !off.isEmpty else { return nil }
        return "Still off: \(Phrase.list(off.map(\.title))). You can grant \(off.count == 1 ? "it" : "them") later from the menu bar."
    }

    /// The one row that carries the Restart button when several wait for a restart.
    @MainActor
    public static func restartRow(_ center: PermissionCenter) -> AppPermission? { center.restartNeeded.first }
}

// MARK: - Coming back after a restart

/// Where to come back to after a restart (ours, or macOS's "Quit & Reopen"): a window
/// and a step, nothing else.
public struct ResumePoint: Hashable, Sendable {
    public enum Window: String, Sendable { case permissions, onboarding }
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

/// The permissions a run needs, and apart from them, under their own heading, the
/// optional ones: "All set" is said about the needed ones only, so it agrees with an
/// optional row that is not granted.
public enum PermissionGroups {
    public static let needed = AppPermission.allCases.filter(\.neededForRun)
    public static let optional = AppPermission.allCases.filter { !$0.neededForRun }
    public static let optionalHeading = "Optional"
    public static let optionalLine = "Only needed for voice."
}
