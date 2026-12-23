import SecondHandCore

/// A policy's decision on one command.
public enum SafetyVerdict: Hashable, Sendable {
    /// Run it.
    case allow
    /// Ask the user to approve with a real keypress first (receipt `.needsUser` until then).
    case confirm(reason: String)
    /// Do not run it (receipt `.blocked`).
    case block(reason: String)
    /// Run it without asking: the policy would have asked for a confirmation, but the user's
    /// own words for the request that runs ask in plain terms for this kind of action
    /// (`RequestWords`, `RequestApprovalMatcher`). No prompt and no safety-model call; the
    /// audit says `allow` with `requestApprovedReason`, never the request's text.
    case allowedByRequest

    /// The audit's reason for `allowedByRequest`. Fixed text: the request itself is never logged.
    public static let requestApprovedReason = "The request asked for this."
}

/// Reviews every command before it runs. The agent loop calls `review` for input
/// commands (pointer and keyboard) and may call it for others.
///
/// Policies must be fast, pure decisions (no I/O): the context has already been
/// looked up by an `ActionContextProvider`. Phase 6 adds the real rule set.
public protocol SafetyPolicy: Sendable {
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict
    /// The same review with what the agent knows about the element with keyboard focus
    /// (for keyboard commands). By default the facts are not used.
    func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?) -> SafetyVerdict
    /// The same review with the user's own words for the request that runs (nil: none may
    /// approve anything, as with `AgentSettings.requestCanApprove` off). A policy may answer
    /// `allowedByRequest` where it would have asked. By default the words are not used.
    func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?, request: RequestWords?) -> SafetyVerdict
}

extension SafetyPolicy {
    public func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?) -> SafetyVerdict {
        review(command, context: context)
    }

    public func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?, request: RequestWords?) -> SafetyVerdict {
        review(command, context: context, focus: focus)
    }
}

/// What the agent read about the element with keyboard focus, beyond `ActionContext`.
public struct FocusFacts: Hashable, Sendable {
    /// The bundle id of the app the element belongs to (a panel may belong to another app
    /// than the one in front).
    public var bundleID: String?
    /// The element's AX role and subrole (`AXTextField` with `AXSearchField`).
    public var role: String?
    public var subrole: String?
    public var title: String?
    public var description: String?
    /// The text shown in an empty field ("Write a message").
    public var placeholder: String?
    public var windowTitle: String?

    public init(bundleID: String? = nil, role: String? = nil, subrole: String? = nil, title: String? = nil, description: String? = nil,
                placeholder: String? = nil, windowTitle: String? = nil) {
        self.bundleID = bundleID
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.placeholder = placeholder
        self.windowTitle = windowTitle
    }
}
