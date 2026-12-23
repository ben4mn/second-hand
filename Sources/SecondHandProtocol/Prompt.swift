import Foundation
import SecondHandCore

/// Loads the shared, model-facing description of the action language
/// (`Resources/action-language-prompt.md`). Every provider uses the same text so
/// behavior is comparable and the prefix stays cacheable.
public enum ActionLanguagePrompt {
    public enum LoadError: Error, Hashable, Sendable { case missingResource }

    /// The raw template, with its `{{COORDINATES}}`, `{{DONE}}`, `{{ASKED_FOR}}` and `{{AFTER_DONE}}`
    /// placeholders.
    public static func template() throws -> String {
        guard let url = Bundle.module.url(forResource: "action-language-prompt", withExtension: "md") else {
            throw LoadError.missingResource
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The prompt for a coordinate space. Deterministic, so it is safe for prompt caching.
    /// `doneUnseen`: the loop takes `done` in the same reply as keyboard input and clicks on
    /// listed elements (`AgentSettings.doneUnseen`); otherwise only after a new picture.
    /// `staysOpen`: the session stays open after `done` for the user's next request
    /// (`AgentSettings.staysOpenAfterDone`); off, the prompt is the same as without it, byte
    /// for byte, and on, the section about it is added at the end (the prefix stays cacheable).
    /// `requestCanApprove`: the user's request approves what it asks for in plain words
    /// (`AgentSettings.requestCanApprove`), and the `confirm` rule says not to ask about it
    /// (`askedForRule`); off, the prompt is the one before the option existed, byte for byte.
    public static func render(coordinateSpace: CoordinateSpace, doneUnseen: Bool = false, staysOpen: Bool = false,
                              requestCanApprove: Bool = true) throws -> String {
        try template()
            .replacingOccurrences(of: "{{COORDINATES}}", with: coordinateSentence(coordinateSpace))
            .replacingOccurrences(of: "{{DONE}}", with: doneUnseen ? doneAtOnceRule : doneAfterLookingRule)
            .replacingOccurrences(of: "{{ASKED_FOR}}", with: requestCanApprove ? askedForRule : "")
            .replacingOccurrences(of: "{{AFTER_DONE}}", with: staysOpen ? afterDoneSection : "")
    }

    /// With `requestCanApprove`: one sentence after the `confirm` rule. Second Hand itself still
    /// asks before a payment, whatever the request says.
    static let askedForRule = """

          Do not write `confirm` for a step the user's request asked for in plain words,
          such as the send in "send Sam a message", unless it spends or moves money.
        """

    /// With `staysOpen`: what happens after `done`. It follows the template's last line.
    static let afterDoneSection = """


        ## After done

        The session stays open after `done`: the user may give another request. It
        arrives as a new `User:` line with a new picture. Earlier requests are finished
        unless the user says otherwise, and what you learned doing them still holds.
        Requests are often spoken, and the microphone can also hear other people or a
        video: if the newest text asks for nothing that can be done on this Mac, write
        `done "Nothing to do."` and nothing else. Keep the `done` summary to one short
        sentence.
        """

    /// When to write `done`: after a picture that shows the result of the last input.
    static let doneAfterLookingRule = """
        - Write `done` only once a picture shows the task is complete. After any
          command that acts (keys, typing, clicks, scrolls, `open-app`), end your
          reply and look at the new frame: Second Hand does not take a `done` in the
          same reply as such a command. Write `done` in the next reply if the frame
          shows the task is complete, or correct what is wrong.
        """

    /// When to write `done` with `doneUnseen`: at once after keys and clicks on listed elements.
    static let doneAtOnceRule = """
        - After keyboard commands, write `done` in the same reply when the last one
          plainly completes the task, and after clicks on listed elements
          (`click "Save"`) too. After clicks by coordinates, drags or scrolls, look
          at the new frame first: end your reply, and write `done` in the next one if
          the frame shows the task is complete.
        """

    static func coordinateSentence(_ space: CoordinateSpace) -> String {
        switch space {
        case .pixels:
            "Coordinates are whole pixels of that picture, written `x,y`, with 0,0 at the top-left corner."
        case .norm1000:
            "Coordinates are written `x,y` on a 0 to 1000 scale for both axes of that picture, whatever its size: 0,0 is the top-left corner and 1000,1000 the bottom-right."
        }
    }
}
