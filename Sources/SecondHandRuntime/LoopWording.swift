import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety

/// Every piece of the agent loop's own wording the app reads, in one place.
///
/// The loop reports a retry, a failed role call and a command it dropped as text only
/// (a warning, a receipt reason), not as typed events, so the pill matches these strings
/// to say them in plain words. This coupling is accepted for now; `LoopWordingTests`
/// fails when the loop's wording changes, so it cannot drift unseen.
public enum LoopWording {
    /// `AgentLoop` warns "Model error (<kind>); retrying" when it sends a failed or
    /// silent turn again.
    public static let retryPrefix = "Model error ("
    public static let retrySuffix = "; retrying"

    /// `AgentLoop` warns "<role> check failed: <message>" when a role call fails.
    public static let roleCheckFailed = " check failed: "

    /// The receipt of a command dropped because the user used the Mac while a prompt was
    /// open or after answering (`AgentLoop.usedTheMac`, `InputExecutor.usedTheMacReason`).
    public static let usedTheMacReason = "not run: the user clicked, typed or scrolled while the prompt was open or after answering"

    /// The receipt of an approved command the last-moment check refused
    /// (`AgentLoop.Replan.changed`).
    public static let screenChangedReason = "not run: the screen or focus changed after it was approved"

    /// Every dropped command's reason starts with this.
    public static let notRun = "not run: "
    /// The rest of a turn dropped after one command was refused: "not run: dropped because <why>".
    public static let droppedBecause = "dropped because "
    /// The receipt of a key or typing command that did not run because keyboard focus is
    /// not where the turn's frame or the agent's own click put it (`AgentLoop.focusMoved`).
    public static let focusMovedReason = "Focus moved, so I looked again."
    /// The rest of that turn, dropped: "not run: dropped because <AgentLoop.lookedAgain>".
    public static let focusMovedDropped = "the focus moved, so I looked again"
    /// The earlier wording of the same refusal ("keyboard focus moved to <app, element>,
    /// which you have not seen"), still read if a receipt carries it.
    public static let focusMovedPrefix = "keyboard focus moved to "

    /// `open-app`'s failure, as the pill says it; nil for any other receipt.
    public static func openAppFailure(_ r: Receipt) -> String? {
        switch r.outcome {
        case .failed(let reason), .blocked(let reason): openAppFailure(reason)
        default: nil
        }
    }

    /// `open-app`'s failure reasons (the loop's own: `AgentLoop.noSuchApp`, `refusedApp`,
    /// `couldNotOpen`, `didNotComeToFront`, `protectedApp`), as the pill says them; nil for any
    /// other reason.
    public static func openAppFailure(_ reason: String) -> String? {
        let mark = "\u{1}"
        let templates = [AgentLoop.noSuchApp(mark), AgentLoop.refusedApp(mark, .notInApplicationsFolder), AgentLoop.refusedApp(mark, .quarantined),
                         AgentLoop.couldNotOpen(mark), AgentLoop.didNotComeToFront(mark), AgentLoop.protectedApp(mark)]
        for template in templates {
            let parts = template.components(separatedBy: mark)
            guard parts.count == 2 else { continue }
            if reason.hasPrefix(parts[0]), reason.hasSuffix(parts[1]), reason.count > parts[0].count + parts[1].count {
                return ReadinessBanner.sentence(reason)
            }
        }
        return nil
    }

    /// The words of the pause when another app came to the front (`AgentLoop.targetChangedMessage(.app)`).
    /// They name no app: the session names it when it knows it (`targetChanged(_:app:)`).
    public static var targetAppNotInFront: String { AgentLoop.targetChangedMessage(.app) }

    /// That pause, naming the app the agent was working in: "Finder is not in front. Click
    /// it, then Resume." Without a name, a sentence that still says which app is meant.
    public static func notInFront(app: String?) -> String {
        let name = app?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { return "The app the agent was working in is no longer in front. Click its window, then Resume." }
        return "\(name) is not in front. Click it, then Resume."
    }

    /// A target pause's words with the app named where the loop's words name none
    /// (`notInFront`); any other pause's words as they are.
    public static func targetChanged(_ message: String, app: String?) -> String {
        message == targetAppNotInFront ? notInFront(app: app) : message
    }

    public static func isRetryWarning(_ w: String) -> Bool {
        w.hasPrefix(retryPrefix) && w.hasSuffix(retrySuffix)
    }

    /// The role and the provider's message of a failed role call, nil for any other warning.
    public static func roleCheckFailure(_ w: String) -> (role: ModelRole, message: String)? {
        for role in ModelRole.allCases {
            let prefix = role.rawValue + roleCheckFailed
            if w.hasPrefix(prefix) { return (role, String(w.dropFirst(prefix.count))) }
        }
        return nil
    }

    /// Why a dropped command makes the loop look again, nil for any other receipt.
    public static func lookAgain(_ outcome: ReceiptOutcome) -> LookAgainReason? {
        guard case .failed(let reason) = outcome else { return nil }
        switch reason {
        case usedTheMacReason: return .usedTheMac
        case screenChangedReason: return .screenChanged
        case focusMovedReason, notRun + droppedBecause + focusMovedDropped: return .focusMoved
        default:
            // A key or typing command the focus rules held back, and the rest of its turn
            // ("not run: open-app ended this turn; ...", `AgentLoop.isHeldBackForFocus`).
            if AgentLoop.isHeldBackForFocus(reason) { return .focusMoved }
            // Built with the place it moved to, so matched by its start.
            if reason.hasPrefix(notRun + focusMovedPrefix) || reason.hasPrefix(notRun + droppedBecause + focusMovedPrefix) {
                return .focusMoved
            }
            return nil
        }
    }
}

/// The confirmation a Return asks for in a messaging or mail app (or a browser's message
/// box), in the policy's own words (`DefaultSafetyPolicy`); nil when it asks none. The
/// pill shows the reason as it is.
public enum SendConfirmation {
    public static func reason(bundleID: String, role: String = "AXTextArea", placeholder: String? = nil) -> String? {
        let enter = ParsedCommand(seq: 1, frame: nil, sourceLine: "key return", command: .key([KeyChord([], .named(.return))]))
        let verdict = DefaultSafetyPolicy().review(enter, context: ActionContext(frontmostBundleID: bundleID),
                                                   focus: FocusFacts(bundleID: bundleID, role: role, placeholder: placeholder))
        if case .confirm(let r) = verdict { return r }
        return nil
    }
}
