import SecondHandCore

/// Incremental parser for model output. Feed it text as it streams in; every
/// complete line comes back as a command the moment its newline arrives.
///
/// ```swift
/// var parser = ActionStreamParser()
/// for await event in session.events {
///     if case .actionText(let delta) = event {
///         for cmd in parser.feed(delta) { await run(cmd) }
///     }
/// }
/// for cmd in parser.finish() { await run(cmd) }
/// ```
///
/// Guarantees:
/// - The same text yields the same commands and issues however it is chunked
///   (with instant typing, after dropping `typeDelta` fragments).
/// - Never throws or traps on any input. Bad lines become `ParseIssue`s.
/// - With `instantTyping`, an open `type "…` line emits `.typeDelta` fragments as
///   soon as their characters are fully decoded; the line's final `.type` command
///   then has `textAlreadyStreamed == true`, and the fragments concatenate to its text.
public struct ActionStreamParser: Sendable {
    public struct Options: Hashable, Sendable {
        /// Stream `type` text before its line closes. On by default.
        public var instantTyping: Bool
        /// Frame bound before any `frame` line appears (normally the frame sent with the turn).
        public var initialFrame: FrameID?
        /// Lines longer than this (in UTF-8 bytes) are dropped with a `.lineTooLong` issue.
        /// Open `type` lines being streamed are exempt.
        public var maxLineBytes: Int
        /// Sequence number of the first command.
        public var firstSequenceNumber: Int

        public init(instantTyping: Bool = true, initialFrame: FrameID? = nil, maxLineBytes: Int = 64 * 1024, firstSequenceNumber: Int = 1) {
            self.instantTyping = instantTyping
            self.initialFrame = initialFrame
            self.maxLineBytes = maxLineBytes
            self.firstSequenceNumber = firstSequenceNumber
        }
    }

    fileprivate struct TypeStream: Sendable {
        var seq: Int
        var frame: FrameID?
        var decodePos: Int
        var emitted: String
        var closed: Bool
    }

    fileprivate enum PartialState: Sendable {
        case undetermined
        case notType
        case typeStreaming(TypeStream)
        case overflow
    }

    public let options: Options
    /// The frame commands are currently bound to.
    public private(set) var currentFrame: FrameID?
    /// Number of lines completed so far.
    public private(set) var lineNumber = 0
    private var nextSeq: Int
    private var buffer: [UInt8] = []
    private var state: PartialState = .undetermined
    private var issues: [ParseIssue] = []

    public init(options: Options = Options()) {
        self.options = options
        self.currentFrame = options.initialFrame
        self.nextSeq = options.firstSequenceNumber
    }

    /// Rebinds the current frame without a `frame` line, for example when the agent
    /// sends a new turn with a fresh frame.
    public mutating func bind(frame: FrameID?) { currentFrame = frame }

    /// Feeds a chunk of model output. Returns the commands completed by it, in order.
    public mutating func feed(_ chunk: String) -> [ParsedCommand] { feedItems(chunk).compactMap(\.command) }

    /// Feeds a chunk of model output. Returns the commands completed by it and the issues
    /// found in it, in stream order: an issue comes after the commands of the lines before
    /// its line and before those after it. The issues are also kept for `takeIssues`.
    public mutating func feedItems(_ chunk: String) -> [ParserItem] {
        var out: [ParserItem] = []
        buffer.append(contentsOf: chunk.utf8)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = Array(buffer[..<nl])
            buffer.removeSubrange(...nl)
            completeLine(line, into: &out)
        }
        progressPartial(into: &out)
        return out
    }

    /// Ends the stream: the last line counts even without a newline. The parser can
    /// be reused afterwards; sequence numbers keep counting.
    public mutating func finish() -> [ParsedCommand] { finishItems().compactMap(\.command) }

    /// `finish`, with the issues of the last line in stream order (as `feedItems`).
    public mutating func finishItems() -> [ParserItem] {
        var out: [ParserItem] = []
        let pending: Bool = switch state {
        case .typeStreaming: true
        default: !buffer.isEmpty
        }
        if pending || state.isOverflow {
            let line = buffer
            buffer.removeAll()
            completeLine(line, into: &out)
        }
        state = .undetermined
        return out
    }

    /// Returns and clears the issues collected so far.
    public mutating func takeIssues() -> [ParseIssue] {
        defer { issues.removeAll() }
        return issues
    }

    // MARK: - Internals

    private mutating func addIssue(_ kind: ParseIssue.Kind, _ message: String, line: [UInt8], seq: Int? = nil, into out: inout [ParserItem]) {
        let text = String(decoding: line.prefix(800), as: UTF8.self)
        let issue = ParseIssue(line: lineNumber, text: String(text.prefix(200)), kind: kind, message: message, seq: seq)
        issues.append(issue)
        out.append(.issue(issue))
    }

    private mutating func completeLine(_ rawLine: [UInt8], into out: inout [ParserItem]) {
        var line = rawLine
        if line.last == 0x0D { line.removeLast() }
        lineNumber += 1
        let previous = state
        state = .undetermined
        if case .overflow = previous { return }
        if line.count > options.maxLineBytes, !previous.isStreaming, !Self.isTypeLine(line) {
            addIssue(.lineTooLong, "line longer than \(options.maxLineBytes) bytes", line: line, into: &out)
            return
        }
        let text = String(decoding: line, as: UTF8.self)
        let outcome = LineParser.parse(line)

        if case .typeStreaming(let ts) = previous {
            // The line opened with `type "` (after a `frame <id>` prefix, whose `.frame` went
            // out when streaming began), so the parser always yields `.type`.
            var typed = outcome
            if case .framed(_, _, let rest) = outcome { typed = rest }
            guard case .command(.type(let full), let notes) = typed else {
                addIssue(.invalidArguments, "streamed type line did not parse", line: line, seq: ts.seq, into: &out)
                return
            }
            var source = text
            if case .framed(_, let split, _) = outcome { source = String(decoding: line[split.restStart...], as: UTF8.self) }
            let fullScalars = Array(full.unicodeScalars)
            let emittedScalars = Array(ts.emitted.unicodeScalars)
            if fullScalars.count >= emittedScalars.count, fullScalars[..<emittedScalars.count].elementsEqual(emittedScalars) {
                var rest = ""
                rest.unicodeScalars.append(contentsOf: fullScalars[emittedScalars.count...])
                if !rest.isEmpty {
                    out.append(.command(ParsedCommand(seq: ts.seq, frame: ts.frame, sourceLine: "", command: .typeDelta(rest))))
                }
            } else {
                addIssue(.repaired, "streamed text diverged from final text", line: line, seq: ts.seq, into: &out)
            }
            for n in notes { addIssue(.repaired, n, line: line, seq: ts.seq, into: &out) }
            out.append(.command(ParsedCommand(seq: ts.seq, frame: ts.frame, sourceLine: source, command: .type(full), textAlreadyStreamed: true)))
            return
        }

        if case .framed(let id, let split, let rest) = outcome {
            // `frame 3 click 5,5`: the same commands as the lines `frame 3` and `click 5,5`.
            emit(.command(.frame(id), notes: []), sourceLine: String(decoding: line[..<split.prefixEnd], as: UTF8.self), line: line, into: &out)
            emit(rest, sourceLine: String(decoding: line[split.restStart...], as: UTF8.self), line: line, into: &out)
            return
        }
        emit(outcome, sourceLine: text, line: line, into: &out)
    }

    private mutating func emit(_ outcome: LineOutcome, sourceLine: String, line: [UInt8], into out: inout [ParserItem]) {
        switch outcome {
        case .ignorable, .framed:
            return
        case .issue(let kind, let message):
            addIssue(kind, message, line: line, into: &out)
        case .command(let cmd, let notes):
            let seq = nextSeq
            nextSeq += 1
            if case .frame(let id) = cmd { currentFrame = id }
            for n in notes { addIssue(.repaired, n, line: line, seq: seq, into: &out) }
            out.append(.command(ParsedCommand(seq: seq, frame: currentFrame, sourceLine: sourceLine, command: cmd)))
        }
    }

    /// `type` lines are exempt from the length limit, so long text is never dropped.
    private static func isTypeLine(_ b: [UInt8]) -> Bool {
        if case .body = LinePrefix.typeOpen(b, end: b.count) { return true }
        return false
    }

    private mutating func progressPartial(into out: inout [ParserItem]) {
        if case .overflow = state {
            buffer.removeAll()
            return
        }
        if !state.isStreaming, buffer.count > options.maxLineBytes, !Self.isTypeLine(buffer) {
            lineNumber += 1
            addIssue(.lineTooLong, "line longer than \(options.maxLineBytes) bytes", line: buffer, into: &out)
            lineNumber -= 1 // the line number is consumed when its newline arrives
            buffer.removeAll()
            state = .overflow
            return
        }
        guard options.instantTyping, !buffer.isEmpty else { return }
        if case .undetermined = state {
            switch LinePrefix.typeOpen(buffer, end: buffer.count) {
            case .maybe: return
            case .no: state = .notType; return
            case .body(let start, let prefix):
                if let prefix {
                    // `frame 3 type "...`: the binding goes out first, as its own line would.
                    let seq = nextSeq
                    nextSeq += 1
                    currentFrame = prefix.id
                    out.append(.command(ParsedCommand(seq: seq, frame: prefix.id, sourceLine: String(decoding: buffer[..<prefix.end], as: UTF8.self),
                                                      command: .frame(prefix.id))))
                }
                state = .typeStreaming(TypeStream(seq: nextSeq, frame: currentFrame, decodePos: start, emitted: "", closed: false))
                nextSeq += 1
            }
        }
        guard case .typeStreaming(var ts) = state, !ts.closed else { return }
        // Hold back a trailing CR: it may be half of a CRLF line ending.
        let end = buffer.last == 0x0D ? buffer.count - 1 : buffer.count
        let d = JSONString.decode(buffer, from: ts.decodePos, end: max(end, ts.decodePos), final: false)
        ts.decodePos = d.next
        ts.closed = d.closed
        if !d.bytes.isEmpty {
            let s = String(decoding: d.bytes, as: UTF8.self)
            ts.emitted += s
            out.append(.command(ParsedCommand(seq: ts.seq, frame: ts.frame, sourceLine: "", command: .typeDelta(s))))
        }
        state = .typeStreaming(ts)
    }
}

/// What `ActionStreamParser.feedItems` finds, in stream order.
public enum ParserItem: Hashable, Sendable {
    case command(ParsedCommand)
    case issue(ParseIssue)

    public var command: ParsedCommand? { if case .command(let c) = self { c } else { nil } }
    public var issue: ParseIssue? { if case .issue(let i) = self { i } else { nil } }
}

extension ParseIssue.Kind {
    /// A line that would have been a command but did not run (`invalidArguments`,
    /// `lineTooLong`). Prose (`notACommand`) and repaired lines do not count.
    public var dropsALine: Bool { self == .invalidArguments || self == .lineTooLong }
}

extension ActionStreamParser.PartialState {
    fileprivate var isStreaming: Bool {
        if case .typeStreaming = self { return true }
        return false
    }

    fileprivate var isOverflow: Bool {
        if case .overflow = self { return true }
        return false
    }
}
