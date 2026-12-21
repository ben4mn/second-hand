import CoreGraphics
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
