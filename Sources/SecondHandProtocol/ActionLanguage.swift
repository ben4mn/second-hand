import SecondHandCore

// Placeholder. Phase 1 defines the line-oriented action language and the
// provider protocol here.

/// Version of the action language spec this module implements.
public enum ActionLanguage {
    public static let version = "0.0.0"
}

/// One parsed action line, tied to the frame it was issued against.
/// Phase 1 replaces `raw` with a typed action enum.
public struct ActionLine: Hashable, Sendable {
    public let frame: FrameID
    public let raw: String

    public init(frame: FrameID, raw: String) {
        self.frame = frame
        self.raw = raw
    }
}
