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
    /// A setup that cannot run (its address) never reads "Ready".
    public static func statusLine(missing: [RunPermission], restartNeeded: [RunPermission], setupName: String,
                                  cannotRun: Bool = false) -> String {
        if cannotRun { return "Cannot run · \(setupName)" }
        if missing.isEmpty { return "Ready · \(setupName)" }
        let off = missing.filter { !restartNeeded.contains($0) }
        if off.isEmpty { return "Restart to finish: \(Phrase.list(missing.map(\.title)))" }
        return "Needs permission: \(Phrase.list(off.map(\.title)))"
    }

    /// The command bar's notice: what is still off (with "Open Permissions") comes first;
    /// a grant that only needs a restart says so (with "Restart").
    public static func notice(missing: [RunPermission], restartNeeded: [RunPermission]) -> RunNotice? {
        guard !missing.isEmpty else { return nil }
        let off = missing.filter { !restartNeeded.contains($0) }
        if let text = message(off) { return RunNotice(text: text, action: .openPermissions) }
        let verb = missing.count == 1 ? "is" : "are"
        return RunNotice(text: "\(Phrase.list(missing.map(\.title))) \(verb) on. Restart Second Hand to use \(missing.count == 1 ? "it" : "them").",
                         action: .restart)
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
