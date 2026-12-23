import CoreGraphics

// Contracts for Hands (SecondHandInput implements `ActionExecutor`,
// `OverlayRenderer` and `ActionContextProvider`).

/// What happened to one command.
public enum ReceiptOutcome: Hashable, Sendable {
    /// Executed.
    case ok
    /// Not executed: the screen changed near the target since the command's frame.
    case skippedStale
    /// Not executed: the safety policy refused it.
    case blocked(reason: String)
    /// Stopped or not started because the user took over (real input or the kill key).
    case interrupted
    /// Tried and failed (for example, unsupported command or event post failed).
    case failed(reason: String)
    /// Waiting on the user (`ask`, `confirm`, or a policy confirmation).
    case needsUser

    /// Short wire form for receipts sent back to the model, e.g. `blocked: reason`.
    public var summary: String {
        switch self {
        case .ok: "ok"
        case .skippedStale: "stale"
        case .blocked(let r): "blocked: \(r)"
        case .interrupted: "interrupted"
        case .failed(let r): "failed: \(r)"
        case .needsUser: "needs-user"
        }
    }
}

/// The result of running one command. Sent back to the model with the next turn.
public struct Receipt: Hashable, Sendable, CustomStringConvertible {
    /// `ParsedCommand.seq` of the command.
    public let seq: Int
    public let outcome: ReceiptOutcome
    public let startedAt: MonotonicInstant
    public let finishedAt: MonotonicInstant
    /// The newest frame when the command finished, if the executor knows it.
    public let frameAfter: FrameID?
    /// Words for the model after the outcome (`#4 ok: clicked "6" (e13, not e16)`): what the
    /// agent loop did differently from the line as written. Nil: none.
    public let note: String?

    public init(seq: Int, outcome: ReceiptOutcome, startedAt: MonotonicInstant, finishedAt: MonotonicInstant, frameAfter: FrameID? = nil,
                note: String? = nil) {
        self.seq = seq
        self.outcome = outcome
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.frameAfter = frameAfter
        self.note = note
    }

    /// This receipt with `note`.
    public func noting(_ note: String?) -> Receipt {
        Receipt(seq: seq, outcome: outcome, startedAt: startedAt, finishedAt: finishedAt, frameAfter: frameAfter, note: note)
    }

    /// Model-facing one-liner, e.g. `#4 stale`.
    public var description: String { "#\(seq) \(outcome.summary)" }
}

/// Real user input noticed while the agent drives. User input always wins.
public struct UserInterrupt: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        /// The user moved or clicked the real mouse/trackpad.
        case mouse
        /// The user pressed a real key.
        case keyboard
        /// Escape twice quickly: the stop gesture. Aborts everything.
        case doubleEscape
        /// The user started talking (voice on). The agent drops its queued input and
        /// listens; the task continues with what they said. Never sent by Hands.
        case voice
    }

    public let kind: Kind
    public let at: MonotonicInstant

    public init(kind: Kind, at: MonotonicInstant) {
        self.kind = kind
        self.at = at
    }
}

/// Hands: runs pointer and keyboard commands with synthetic input.
///
/// The agent loop calls `execute` one command at a time, in sequence order, and
/// routes only `.pointer` and `.keyboard` commands here (see `Command.category`).
/// Other categories may return `.failed(reason: "unsupported")`.
///
/// Rules for implementations:
/// - `.typeDelta(text)`: type `text` now. `.type` with `textAlreadyStreamed`: type nothing, return `.ok`.
/// - Real user input wins: on any user input, stop the current command, return
///   `.interrupted`, publish a `UserInterrupt`, and keep returning `.interrupted`
///   until the agent loop resumes (by calling `execute` after it has handled the interrupt).
/// - Never post input while the user is holding a key or button.
public protocol ActionExecutor: AnyObject, Sendable {
    /// Runs one command. Coordinates are mapped with `mapper`. Never throws: problems
    /// come back as the receipt's outcome.
    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt

    /// Stops the current command, releases every held key and button, and drops
    /// anything queued. Safe to call at any time, repeatedly.
    func abortAll(reason: String) async

    /// `abortAll`, and refuses every later command for good. Once this returns, nothing
    /// but releases can be posted, even by a command that was already on its way.
    func shutOff(reason: String) async

    /// Real user input detected while the agent is in control. Single stream for the
    /// executor's lifetime.
    var userInterrupts: AsyncStream<UserInterrupt> { get }
}

extension ActionExecutor {
    public func shutOff(reason: String) async { await abortAll(reason: reason) }
}

/// Draws teaching and pointing marks on a click-through overlay. Never clicks.
public protocol OverlayRenderer: AnyObject, Sendable {
    /// Draws an `.overlay` command (`point`, `circle`, `arrow`, `box`, `label`, `clear`).
    func draw(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt

    /// Briefly shows where an input command is about to act (for example a ring
    /// at the click point). Must not delay execution by more than a frame.
    func showIntent(_ command: ParsedCommand, mapper: CoordinateMapper) async

    /// Removes every drawing.
    func clear() async
}

extension OverlayRenderer {
    public func showIntent(_ command: ParsedCommand, mapper: CoordinateMapper) async {}
}

/// What is under a command, for safety review. Filled from the Accessibility API.
public struct ActionContext: Hashable, Sendable {
    public var frontmostBundleID: String?
    public var targetAXTitle: String?
    public var targetAXRole: String?
    /// The element's AX description (trimmed). Added in Phase 2 (additive).
    public var targetAXDescription: String?
    /// The element's AX value as text (trimmed). Always nil for secure text fields.
    public var targetAXValue: String?
    /// True if the element is a secure (password) text field.
    public var targetIsSecureTextField: Bool
    /// Who owns what a click, drag, scroll or held button would reach (additive): the bundle
    /// ids of the apps whose on-screen windows hold the point and of the element there; with
    /// no point, of the windows under the pointer now. Second Hand's own windows are left
    /// out. Empty: not known.
    public var pointerOwnerBundleIDs: [String]
    /// Who owns what keys and typing would reach (additive): the bundle id of the app of the
    /// element with keyboard focus; when that cannot be read, of every app with a window on
    /// screen (any of them could have it). Empty: not looked up (a lookup at a point).
    public var keyboardOwnerBundleIDs: [String]
    /// What a click, drag, scroll or held button reaches first (additive): the app of the
    /// element at the point, then the app of the topmost on-screen window holding it, each
    /// once; with no point, of the topmost window under the pointer. Windows further down do
    /// not count (the protected-app rule). Empty: not known.
    public var pointerTargetBundleIDs: [String]
    /// The app of the element with keyboard focus (additive). Nil: not known, or a lookup at
    /// a point.
    public var keyboardTargetBundleID: String?

    public init(
        frontmostBundleID: String? = nil,
        targetAXTitle: String? = nil,
        targetAXRole: String? = nil,
        targetAXDescription: String? = nil,
        targetAXValue: String? = nil,
        targetIsSecureTextField: Bool = false,
        pointerOwnerBundleIDs: [String] = [],
        keyboardOwnerBundleIDs: [String] = [],
        pointerTargetBundleIDs: [String] = [],
        keyboardTargetBundleID: String? = nil
    ) {
        self.frontmostBundleID = frontmostBundleID
        self.targetAXTitle = targetAXTitle
        self.targetAXRole = targetAXRole
        self.targetAXDescription = targetAXDescription
        self.targetAXValue = targetAXValue
        self.targetIsSecureTextField = targetIsSecureTextField
        self.pointerOwnerBundleIDs = pointerOwnerBundleIDs
        self.keyboardOwnerBundleIDs = keyboardOwnerBundleIDs
        self.pointerTargetBundleIDs = pointerTargetBundleIDs
        self.keyboardTargetBundleID = keyboardTargetBundleID
    }
}

/// Looks up the `ActionContext` for a screen point (nil: frontmost app only).
/// Implemented by SecondHandInput with the Accessibility API.
public protocol ActionContextProvider: Sendable {
    func context(at screenPoint: CGPoint?) async -> ActionContext
}
