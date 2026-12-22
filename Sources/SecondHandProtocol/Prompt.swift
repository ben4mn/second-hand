import Foundation
import SecondHandCore

/// Loads the shared, model-facing description of the action language
/// (`Resources/action-language-prompt.md`). Every provider uses the same text so
/// behavior is comparable and the prefix stays cacheable.
public enum ActionLanguagePrompt {
    public enum LoadError: Error, Hashable, Sendable { case missingResource }

    /// The raw template, with its `{{COORDINATES}}` and `{{DONE}}` placeholders.
    public static func template() throws -> String {
        guard let url = Bundle.module.url(forResource: "action-language-prompt", withExtension: "md") else {
            throw LoadError.missingResource
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The prompt for a coordinate space. Deterministic, so it is safe for prompt caching.
    /// `doneUnseen`: the loop takes `done` in the same reply as keyboard input and clicks on
    /// listed elements (`AgentSettings.doneUnseen`); otherwise only after a new picture.
    public static func render(coordinateSpace: CoordinateSpace, doneUnseen: Bool = false) throws -> String {
        try template()
            .replacingOccurrences(of: "{{COORDINATES}}", with: coordinateSentence(coordinateSpace))
            .replacingOccurrences(of: "{{DONE}}", with: doneUnseen ? doneAtOnceRule : doneAfterLookingRule)
    }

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
