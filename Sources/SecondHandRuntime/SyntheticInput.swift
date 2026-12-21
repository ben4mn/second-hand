import CoreGraphics
import SecondHandInput

/// Tells Second Hand's own synthetic events from the user's, for the app's panels.
public enum SyntheticInput {
    /// True if Second Hand posted `event` (it carries `EventTag`).
    public static func isOurs(_ event: CGEvent) -> Bool { EventTag.isTagged(event) }

    /// Whether the event behind a HUD button press may answer a prompt. Never one of
    /// ours: the agent loop posts nothing while it waits for an answer, but a key or a
    /// click it posted just before the prompt appeared could still be on its way, and it
    /// must never approve the agent's own action. No event (an accessibility action) is
    /// the user.
    public static func mayAnswerPrompt(triggeredBy event: CGEvent?) -> Bool {
        guard let event else { return true }
        return !isOurs(event)
    }
}
