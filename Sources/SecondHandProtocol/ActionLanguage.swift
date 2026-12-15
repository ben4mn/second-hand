import SecondHandCore

/// Version of the action language spec (docs/action-language.md) this module implements.
public enum ActionLanguage {
    public static let version = "1.0"

    /// Parses a whole text at once. Convenience over `ActionStreamParser` with instant
    /// typing off.
    public static func parse(_ text: String, initialFrame: FrameID? = nil) -> (commands: [ParsedCommand], issues: [ParseIssue]) {
        var p = ActionStreamParser(options: .init(instantTyping: false, initialFrame: initialFrame))
        var out = p.feed(text)
        out += p.finish()
        return (out, p.takeIssues())
    }
}

/// A line the parser could not use, or used after repairing it. Never thrown.
public struct ParseIssue: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Hashable, Sendable {
        /// The line does not start with a command keyword (prose, stray text). Usually harmless.
        case notACommand
        /// A known keyword with arguments that do not parse. Nothing was executed.
        case invalidArguments
        /// The command was emitted after a tolerant repair (unterminated string,
        /// rounded decimal, missing comma, trailing text after `type`).
        case repaired
        /// The line exceeded `Options.maxLineBytes` and was dropped.
        case lineTooLong
    }

    /// 1-based line number in the stream.
    public let line: Int
    /// The offending line (truncated to 200 characters).
    public let text: String
    public let kind: Kind
    public let message: String
    /// Sequence number of the emitted command, for `.repaired`.
    public let seq: Int?

    public init(line: Int, text: String, kind: Kind, message: String, seq: Int? = nil) {
        self.line = line
        self.text = text
        self.kind = kind
        self.message = message
        self.seq = seq
    }

    public var description: String { "line \(line) [\(kind.rawValue)] \(message): \(text)" }
}
