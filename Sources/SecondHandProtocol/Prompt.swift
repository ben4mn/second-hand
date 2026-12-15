import Foundation
import SecondHandCore

/// Loads the shared, model-facing description of the action language
/// (`Resources/action-language-prompt.md`). Every provider uses the same text so
/// behavior is comparable and the prefix stays cacheable.
public enum ActionLanguagePrompt {
    public enum LoadError: Error, Hashable, Sendable { case missingResource }

    /// The raw template, with its `{{COORDINATES}}` placeholder.
    public static func template() throws -> String {
        guard let url = Bundle.module.url(forResource: "action-language-prompt", withExtension: "md") else {
            throw LoadError.missingResource
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The prompt for a coordinate space. Deterministic, so it is safe for prompt caching.
    public static func render(coordinateSpace: CoordinateSpace) throws -> String {
        try template().replacingOccurrences(of: "{{COORDINATES}}", with: coordinateSentence(coordinateSpace))
    }

    static func coordinateSentence(_ space: CoordinateSpace) -> String {
        switch space {
        case .pixels:
            "Coordinates are whole pixels of that picture, written `x,y`, with 0,0 at the top-left corner."
        case .norm1000:
            "Coordinates are written `x,y` on a 0 to 1000 scale for both axes of that picture, whatever its size: 0,0 is the top-left corner and 1000,1000 the bottom-right."
        }
    }
}
