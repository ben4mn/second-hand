import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandInput

/// Tells Second Hand's own synthetic events from the user's, for the app's windows.
/// The agent must never operate, focus or type into the app's own UI: capture leaves
/// the app's windows out, so the model cannot see them, but its clicks and keys would
/// still land on them.
public enum SyntheticInput {
    /// True if Second Hand posted `event` (it carries `EventTag`).
    public static func isOurs(_ event: CGEvent) -> Bool { EventTag.isTagged(event) }

    /// Whether the app drops an event before any window sees it: every keyboard, mouse
    /// and scroll event the agent posted. Events with no CGEvent (app-defined ones) are
    /// not input.
    public static func refuses(_ event: CGEvent?) -> Bool {
        guard let event else { return false }
        return isOurs(event)
    }

    /// Whether the event behind a HUD button press may answer a prompt. Never one of
    /// ours: the agent loop posts nothing while it waits for an answer, but a key or a
    /// click it posted just before the prompt appeared could still be on its way, and it
    /// must never approve the agent's own action. No event (an accessibility action) is
    /// the user.
    public static func mayAnswerPrompt(triggeredBy event: CGEvent?) -> Bool {
        !refuses(event)
    }

    /// Stamps `event` the way Hands do (tests).
    static func stamp(_ event: CGEvent) { EventTag.stamp(event) }
}

/// Whether the HUD pill takes mouse events or lets clicks through to what is under it.
///
/// The pill sits over the captured screen, where the model cannot see it. While the
/// agent may post input (preparing or running) the pill ignores the mouse, so a click
/// aimed at the content under it reaches that content. It becomes a control only
/// while the user's own pointer is over it: an untagged move inside turns it on; the
/// pointer leaving, or any move by the agent (its pointer is the same system cursor,
/// so position alone cannot tell them apart), turns it off. While a prompt, a pause or
/// a result shows, the agent posts nothing and the pill always takes the mouse.
///
/// After any answer the pill keeps taking the mouse for `answerHold`, so the second
/// click of a double-click on Allow lands on the pill (and does nothing) instead of on
/// the app under it.
public struct PillMouseGate: Hashable, Sendable {
    public static let answerHold: TimeInterval = 0.5

    public private(set) var userPointerInside = false
    public private(set) var agentMayAct = false
    /// The pill takes the mouse until then, whatever else holds.
    public private(set) var holdUntil: Date?

    public init() {}

    /// A prompt was answered in the pill at `now`.
    public mutating func answered(at now: Date) { holdUntil = now.addingTimeInterval(Self.answerHold) }

    public mutating func modeChanged(_ mode: HUDState.Mode) {
        let acting: Bool
        switch mode {
        case .preparing, .running: acting = true
        case .hidden, .waiting, .paused, .finished: acting = false
        }
        // The agent acts again (say, after Allow): it takes a fresh move by the user.
        if acting, !agentMayAct { userPointerInside = false }
        agentMayAct = acting
    }

    /// A mouse move, drag or press seen anywhere. `inside`: the pointer is over the pill.
    public mutating func pointerMoved(inside: Bool, isOurs: Bool) {
        userPointerInside = inside && !isOurs
    }

    /// Without the hold after an answer.
    public var acceptsMouse: Bool { !agentMayAct || userPointerInside }

    /// Whether the pill takes the mouse at `now`, the hold after an answer included.
    public func acceptsMouse(now: Date) -> Bool {
        if let holdUntil, now < holdUntil { return true }
        return acceptsMouse
    }
}

/// What a press of a prompt button in the pill does, in this order. Nothing (an empty
/// list) unless the id is the one of the prompt on screen, and Allow only once the
/// `ConfirmationGate` arms it.
public enum PromptAnswerStep: Hashable, Sendable {
    /// Keep taking the mouse for `PillMouseGate.answerHold`.
    case holdMouse
    /// Give up key-window status, before the run continues: the agent's next keys must
    /// never be aimed at the pill's own field.
    case relinquishFocus
    case confirm(PromptID, approved: Bool)
    case answer(PromptID, String)
}

public enum PromptAnswering {
    /// Allow or Deny for the confirmation `id` (the id the pill drew it with).
    public static func confirm(_ approved: Bool, id: PromptID?, hud: HUDState, gate: ConfirmationGate, now: Date) -> [PromptAnswerStep] {
        guard let id, id == hud.answerablePromptID, case .waiting(.confirm) = hud.mode else { return [] }
        if approved, !gate.mayAllow(id, now: now) { return [] }
        return [.holdMouse, .relinquishFocus, .confirm(id, approved: approved)]
    }

    /// A typed answer to the question `id`.
    public static func answer(_ text: String, id: PromptID?, hud: HUDState) -> [PromptAnswerStep] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let id, id == hud.answerablePromptID, case .waiting(.question) = hud.mode else { return [] }
        return [.holdMouse, .relinquishFocus, .answer(id, t)]
    }
}

/// Allow (a click or Return) is ignored for half a second after a confirmation
/// appears, and after any answer until the next prompt arrives, so a double-click
/// cannot approve a second prompt that replaced the first under the pointer before the
/// user read it. Deny is never delayed. A prompt is known by its id
/// (`SessionEvent.promptRequest`): the same words asked again are a new prompt, and
/// Allow for an id that is not the one on screen never works.
public struct ConfirmationGate: Hashable, Sendable {
    public static let armDelay: TimeInterval = 0.5

    /// The confirmation on screen.
    public private(set) var promptID: PromptID?
    public private(set) var shownAt: Date?
    public private(set) var answered = false

    public init() {}

    /// Folds a session event: a prompt's request. A question in its place leaves
    /// nothing to allow.
    public mutating func observe(_ event: SessionEvent, now: Date) {
        guard case .promptRequest(let r) = event else { return }
        switch r.prompt {
        case .confirm: promptShown(r.id, at: now)
        case .question:
            promptID = nil
            shownAt = nil
            answered = false
        }
    }

    public mutating func promptShown(_ id: PromptID, at now: Date) {
        if id == promptID, shownAt != nil { return } // the same prompt, seen again
        promptID = id
        shownAt = now
        answered = false
    }

    /// The user answered (either way): Allow waits for the next prompt.
    public mutating func noteAnswered() { answered = true }

    /// The loop refused that answer as too soon: the prompt stays, and Allow works again.
    public mutating func reopen() { answered = false }

    /// When Allow starts to work for the prompt on screen; nil after an answer.
    public var armsAt: Date? {
        guard !answered, let shownAt else { return nil }
        return shownAt.addingTimeInterval(Self.armDelay)
    }

    public func mayAllow(now: Date) -> Bool {
        guard let armsAt else { return false }
        return now >= armsAt
    }

    /// Allow for the confirmation `id` works now: it is the one on screen and the wait is over.
    public func mayAllow(_ id: PromptID, now: Date) -> Bool {
        id == promptID && mayAllow(now: now)
    }
}
