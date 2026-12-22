import Foundation
import SecondHandProtocol

/// A permission a run cannot start without.
public enum RunPermission: String, CaseIterable, Hashable, Sendable {
    /// The agent sees the screen.
    case screenRecording
    /// The agent moves the pointer and types (Accessibility, with posting events).
    case accessibility
    /// The user's own mouse and keyboard interrupt the agent.
    case inputMonitoring

    public var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .inputMonitoring: "Input Monitoring"
        }
    }
}

/// The check the app runs before it starts a task. Without it a missing Screen
/// Recording grant shows up as a five-second wait and then a failure.
public enum RunPreflight {
    /// What a run needs. The microphone is optional: voice is one way to give a task.
    public static let required: [RunPermission] = RunPermission.allCases

    /// The required permissions that `granted` says are missing, in `required` order.
    public static func missing(_ granted: (RunPermission) -> Bool) -> [RunPermission] {
        required.filter { !granted($0) }
    }

    /// A plain sentence naming what is missing, or nil when nothing is.
    public static func message(_ missing: [RunPermission]) -> String? {
        guard !missing.isEmpty else { return nil }
        return "Second Hand needs \(Phrase.list(missing.map(\.title))) before it can run a task."
    }

    /// The menu bar's status line.
    public static func statusLine(missing: [RunPermission], setupName: String) -> String {
        statusLine(missing: missing, restartNeeded: [], setupName: setupName)
    }

    /// The menu bar's status line, telling a grant that needs a restart from one that is off.
    /// A setup that cannot run (its address) never reads "Ready". The permission lines end
    /// in an ellipsis: they open the Permissions window.
    public static func statusLine(missing: [RunPermission], restartNeeded: [RunPermission], setupName: String,
                                  cannotRun: Bool = false) -> String {
        if cannotRun { return "Cannot run · \(setupName)" }
        if missing.isEmpty { return "Ready · \(setupName)" }
        let off = missing.filter { !restartNeeded.contains($0) }
        if off.isEmpty { return "Restart to finish…" }
        return "\(PermissionCopy.count(off.count)) needed…"
    }

    /// The command bar's notice (and the guide's step 4): how many are still off (with
    /// "Open Permissions") comes first; a grant that only needs a restart says so (with "Restart").
    public static func notice(missing: [RunPermission], restartNeeded: [RunPermission]) -> RunNotice? {
        guard !missing.isEmpty else { return nil }
        let off = missing.filter { !restartNeeded.contains($0) }
        if !off.isEmpty { return RunNotice(text: "Turn on \(PermissionCopy.count(off.count)) first.", action: .openPermissions) }
        return RunNotice(text: "Restart Second Hand to finish.", action: .restart)
    }
}

/// A line in the command bar and the button beside it.
public struct RunNotice: Hashable, Sendable {
    public enum Action: Hashable, Sendable { case openPermissions, restart }
    public var text: String
    public var action: Action
}

/// Whether Run starts a task now.
public enum RunStartCheck: Hashable, Sendable {
    case start
    /// The task is empty, a run is active, the setup may not run or a key is missing:
    /// Run is disabled and the hint says why.
    case notReady
    /// A permission is missing (checked just before the start): the bar names it.
    case missingPermissions([RunPermission])

    public static func decide(task: String, isRunning: Bool, banner: ReadinessBanner, runAnyway: Bool,
                              missingKeys: [ProviderKind], missingPermissions: [RunPermission]) -> RunStartCheck {
        guard CommandBarLogic.canRun(task: task, isRunning: isRunning, banner: banner, runAnyway: runAnyway, missingKeys: missingKeys) else {
            return .notReady
        }
        return missingPermissions.isEmpty ? .start : .missingPermissions(missingPermissions)
    }
}

enum Phrase {
    /// "A", "A and B", "A, B and C".
    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        default: items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }
}

/// What the menu bar's first line says about the setup, and where it leads: "Ready" only
/// when the setup can run (its key saved, by the names-only list; its address allowed;
/// the permissions granted). Otherwise a short plain state.
public struct MenuSetupState: Hashable, Sendable {
    public enum Fix: Hashable, Sendable {
        /// The Setup tab (choose a setup, change the address).
        case setup
        /// The API Keys tab.
        case apiKeys
        /// The Permissions window.
        case permissions
    }

    public var missingPermissions: [RunPermission]
    public var restartNeeded: [RunPermission]
    public var missingKeys: [ProviderKind]
    /// Why the setup cannot run (its address), nil when it can.
    public var cannotRun: String?
    /// The saved setup id the catalog does not have.
    public var unknownSetup: String?

    /// The names-only list of saved keys has loaded. Until it has, which keys are missing
    /// is not known, and the line says "Checking…" rather than "Needs a key" or "Ready".
    public var keysKnown: Bool

    public init(missingPermissions: [RunPermission], restartNeeded: [RunPermission], missingKeys: [ProviderKind],
                cannotRun: String?, unknownSetup: String?, keysKnown: Bool = true) {
        self.missingPermissions = missingPermissions
        self.restartNeeded = restartNeeded
        self.missingKeys = missingKeys
        self.cannotRun = cannotRun
        self.unknownSetup = unknownSetup
        self.keysKnown = keysKnown
    }

    public static let checkingLine = "Checking…"

    public func line(setupName: String) -> String {
        if unknownSetup != nil { return "Choose a setup" }
        if cannotRun != nil { return "Cannot run · \(setupName)" }
        if !missingPermissions.isEmpty {
            return RunPreflight.statusLine(missing: missingPermissions, restartNeeded: restartNeeded, setupName: setupName)
        }
        if !keysKnown { return Self.checkingLine }
        if !missingKeys.isEmpty { return "\(ReadinessBanner.needsKeyTitle) · \(setupName)" }
        return "Ready · \(setupName)"
    }

    /// Where the line leads; nil when the setup is ready or the keys are still being read.
    public var fix: Fix? {
        if unknownSetup != nil || cannotRun != nil { return .setup }
        if !missingPermissions.isEmpty { return .permissions }
        if !keysKnown { return nil }
        if !missingKeys.isEmpty { return .apiKeys }
        return nil
    }
}

/// The window the app opens by itself at launch: the one our own restart left; else, when
/// a grant was in progress (macOS may quit the app for one), the permission list (the
/// guide's step 1 while the guide is not done); else the guide while it is not done; else none.
public enum LaunchWindow: Hashable, Sendable {
    case permissions
    case onboarding(step: Int)
    /// Settings, on its Permissions tab.
    case settingsPermissions

    public static func decide(resume: ResumePoint?, grantPending: Bool = false, onboardingDone: Bool) -> LaunchWindow? {
        if let r = resume {
            switch r.window {
            case .permissions: return .permissions
            case .onboarding: return .onboarding(step: r.step)
            case .settings: return .settingsPermissions
            }
        }
        if grantPending { return onboardingDone ? .permissions : .onboarding(step: 0) }
        return onboardingDone ? nil : .onboarding(step: 0)
    }
}

/// The welcome guide's setup step: a click selects, Continue applies. Skip setup and
/// closing the window leave the saved setup as it was.
public struct SetupChoice: Hashable, Sendable {
    public let saved: String
    public private(set) var draft: String?

    public init(saved: String) { self.saved = saved }

    /// The row shown as selected.
    public var selected: String { draft ?? saved }

    public mutating func select(_ id: String) { draft = id }

    /// Continue: the choice becomes the setup.
    public func apply(to settings: inout AppSettings) {
        if let draft { settings.selectPreset(draft) }
    }
}
