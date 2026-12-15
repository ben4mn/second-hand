import SecondHandCore

/// A last-moment check for the input executor, built from a `SafetyPolicy`.
///
/// The agent loop reviews every command (and asks the user about `confirm`
/// verdicts) before it hands the command to Hands. Hands can also check each command
/// again right before posting events, with a fresh `ActionContext` (the focused
/// field may have changed in between). At that point only hard blocks matter: a
/// confirmation was already answered, so `confirm` passes.
///
/// Wiring (in the app, which sees both modules):
///
/// ```swift
/// let gate = ExecutionGate(policy: DefaultSafetyPolicy())
/// InputExecutor(..., gate: { command, context in
///     switch gate.check(command, context: context) {
///     case .block(let reason): .block(reason: reason)
///     default: .allow
///     }
/// })
/// ```
public struct ExecutionGate: Sendable {
    public let policy: any SafetyPolicy

    public init(policy: any SafetyPolicy) { self.policy = policy }

    /// `.block` when the policy blocks the command, otherwise `.allow`.
    public func check(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        if case .block(let reason) = policy.review(command, context: context) { return .block(reason: reason) }
        return .allow
    }
}
