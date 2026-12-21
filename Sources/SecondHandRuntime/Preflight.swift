import Foundation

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
        missing.isEmpty ? "Ready · \(setupName)" : "Needs permission: \(Phrase.list(missing.map(\.title)))"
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
