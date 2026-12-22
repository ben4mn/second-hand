// Replies without a command, and the result checks' bounds: what the loop reports and tells
// the model, in one place.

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

/// The words after the watcher's verdicts on `done` and on a stall.
public enum CheckWording {
    /// The model's next turn after the watcher said NO to its `done`. `last`: this was the
    /// last check (the next `done` is taken without one).
    public static func notConfirmed(_ reason: String, last: Bool) -> String {
        "A check of the screen could not confirm that the task is done: \(bare(reason)). Input whose receipt was ok has run: "
            + "do not send it again unless the new frame shows its result is missing. "
            + (last ? "If the task is done, say done: it ends the task without another check." : "If the task is done, say done again.")
    }

    /// A run that ends with `done` after the watcher said NO too often: the actor's summary,
    /// then the watcher's last reason, for the person.
    public static func doneNotConfirmed(summary: String, reason: String) -> String {
        let s = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s.isEmpty ? "" : (s.hasSuffix(".") ? s + " " : s + ". ")) + "The check of the screen did not confirm it: \(bare(reason))."
    }

    /// A reason without its closing full stop (the sentence adds one).
    static func bare(_ reason: String) -> String {
        var r = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while r.hasSuffix(".") { r.removeLast() }
        return r
    }

    /// Why the run ends after the watcher found it stuck too often.
    public static func noProgress(_ reason: String) -> String {
        bare(reason).isEmpty ? "No progress." : "No progress: \(bare(reason))."
    }
}
