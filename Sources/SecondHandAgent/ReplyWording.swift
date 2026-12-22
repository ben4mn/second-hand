// Replies without a command: what the loop reports and tells the model, in one place.

/// A reply that had no command (`AgentUpdate.noCommand`).
public enum NoCommandReply: Hashable, Sendable {
    /// Nothing in the reply's text (some servers put all of it in a reasoning field, which is
    /// never read for commands). `retry` of `of`: the same turn is sent again; nil: it is not.
    case empty(retry: Int?, of: Int)
    /// Text, but no command line in it.
    case noCommand
}

/// The words for replies without a command.
public enum ReplyWording {
    /// The model's next turn, after a reply without a command (unless a note about lines it
    /// did not understand says it already).
    public static let noCommandNote = "Your last reply had no command, so nothing ran. Start your reply with a command."

    /// Why the run ends after `count` turns in a row without a command. The HUD and the CLI
    /// show it as the run's failure.
    public static func noCommandFailure(_ count: Int) -> String {
        "The model answered \(count) times without a command. Try again, or choose another setup in Settings."
    }

    /// The log line under `turn N` (the CLI).
    public static func line(_ reply: NoCommandReply) -> String {
        switch reply {
        case .empty(let retry?, let of): "The reply was empty; sending the same turn again (\(retry) of \(of))."
        case .empty(nil, _): "The reply was empty, so nothing ran."
        case .noCommand: "The reply had no command, so nothing ran."
        }
    }
}
