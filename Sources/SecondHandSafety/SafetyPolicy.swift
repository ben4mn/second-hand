import SecondHandCore

/// A policy's decision on one command.
public enum SafetyVerdict: Hashable, Sendable {
    /// Run it.
    case allow
    /// Ask the user to approve with a real keypress first (receipt `.needsUser` until then).
    case confirm(reason: String)
    /// Do not run it (receipt `.blocked`).
    case block(reason: String)
}

/// Reviews every command before it runs. The agent loop calls `review` for input
/// commands (pointer and keyboard) and may call it for others.
///
/// Policies must be fast, pure decisions (no I/O): the context has already been
/// looked up by an `ActionContextProvider`. Phase 6 adds the real rule set.
public protocol SafetyPolicy: Sendable {
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict
}
