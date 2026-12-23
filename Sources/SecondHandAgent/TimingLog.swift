import Foundation
import Synchronization

// The app's timing log: one JSON line per turn, so a slow run can be read afterwards
// (docs/agent-loop.md, "The timing log"). Numbers and one word per line: never the task,
// a command, a receipt or anything the model wrote.

/// How a turn ended, in one word.
public enum TurnEnd: String, Hashable, Sendable, Codable, CaseIterable {
    /// The turn ran and the next one follows.
    case continued
    /// `done` was accepted, or went to the watcher.
    case done
    /// An `ask`.
    case question
    /// Keys or typing were held back by the focus rules, a click just missed the working
    /// window, a `done` came before the picture after input, a click on a listed element did
    /// not find it, a line of the reply did not parse, or what the agent held was let go.
    case heldBack
    /// A command was stale, so the rest did not run.
    case stale
    /// A command was blocked (the policy or the safety model).
    case blocked
    /// The user declined a confirmation.
    case declined
    /// The person used the Mac around a prompt, or the target changed after approval.
    case replan
    /// The user took over (mouse, keyboard, voice).
    case interrupted
    /// The run was stopped.
    case stopped
    /// The model's stream went quiet (`firstByteTimeoutMs`, `streamIdleTimeoutMs`).
    case stalled
    /// The model or the loop failed.
    case failed
    /// The input could not go where it was reviewed, twice; or a macOS prompt: the run paused.
    case paused
    /// The reply was empty.
    case empty
    /// The reply had text but no command.
    case noCommand
}

/// One turn's line in the timing log. Times in milliseconds, to 0.1 ms.
public struct TurnTiming: Hashable, Sendable, Codable {
    /// When the run started (Unix time in ms): the lines of one run share it.
    public var run: Double
    /// When the turn ended (Unix time in ms).
    public var at: Double
    /// The turn's number in the run (an empty reply sent again keeps it).
    public var turn: Int
    /// How often this turn was sent before (an empty reply, a retryable error).
    public var retries: Int
    /// The waits for the screen to settle before this request (after the previous turn's
    /// input, an answer or a re-plan). Nil: none.
    public var settleMs: Double?
    /// `send` → the stream's first token. Nil: none came.
    public var sendToFirstTokenMs: Double?
    /// The first token → the first command. Nil: no command.
    public var firstTokenToFirstCommandMs: Double?
    /// The turn's start (before its picture is encoded) → ready for the next one (its settle
    /// included).
    public var turnTotalMs: Double
    /// Commands in the reply (the pieces of a streamed `type` count once; `frame` not at all).
    public var commands: Int
    public var end: TurnEnd
    /// The long side of the picture sent, in pixels.
    public var pictureLongSide: Int?
    /// Copies of the actor request sent for the turn, 1 to 3 (`TokenUsage.requestsSent`; more
    /// than 1 when the first copy was slow to answer). Nil: the model's turn did not end, so
    /// no count came.
    public var requestsSent: Int?
    /// The element list's read, from its start to the list being in (or given up on). Absent
    /// when the turn asked for no list (`AgentSettings.elementList` off, no element source).
    public var elementsMs: Double?
    /// Elements in the list sent with the picture (0: none came in time, or none lay on the
    /// picture). Absent when no list was asked for.
    public var elementsCount: Int?
    /// The read stopped at its budget or its cap. Absent when no snapshot came.
    public var elementsTruncated: Bool?
    /// Elements the read found that the list could show, before the cut, and of them those the
    /// cut left out. Absent when no snapshot came, and in lines written before they existed.
    public var elementsSeen: Int?
    public var elementsDropped: Int?
    /// Clicks on listed elements that found their element and ran, and clicks by coordinates
    /// (or where the pointer is) that ran. Absent in lines written before they existed.
    public var elementClicks: Int?
    public var pointClicks: Int?
    /// Of `elementClicks`, those picked by their label. Absent in lines written before it existed.
    public var labelClicks: Int?
    /// From the previous turn's last input (posted) to the capture of this turn's picture.
    /// Negative when no frame came after that input (nothing new on screen). Absent when no
    /// input ran since the previous picture.
    public var lastInputToFrameMs: Double?
    /// In a session that stays open after `done` (`AgentSettings.staysOpenAfterDone`): the
    /// number of the request the turn belongs to, from 1 (`turn` counts from 1 in each).
    /// Absent without that option, and in lines written before it existed.
    public var request: Int?
    /// 1 on the line of a quick request's local step (`AgentSettings.quickRequests`): the loop
    /// ran the request itself and sent nothing to a model (`requestsSent` 0). Absent on a model's
    /// turn.
    public var local: Int?
    /// On the first line of a spoken request: from its last recognised words
    /// (`Utterance.lastWordsAt`) to the start of the request. Absent for a typed request, and
    /// when the speech source does not say when the words came.
    public var lastSpeechToRequestMs: Double?
    /// With `lastSpeechToRequestMs`: the pause that ended the utterance, as the speech source
    /// had it then (`Utterance.endPauseMs`: the user's setting, shorter or longer for words that
    /// look finished or not).
    public var speechEndPauseMs: Int?
    /// With it: the silence measured when the utterance ended (`Utterance.silenceMs`), and which
    /// rule ended it (`Utterance.endedBy`, `UtteranceEndRule.rawValue`: 1 the pause in the audio,
    /// 2 the recognizer's pause, 3 the backstop, 4 listening stopped). Absent when the source does
    /// not say.
    public var speechSilenceMs: Int?
    public var speechEndedBy: Int?
    /// 1 on the first line of a request whose first model turn went out before the user had
    /// finished speaking it (`AgentLoop.hearDraft`), and was used. Absent otherwise.
    public var earlyRequest: Int?
    /// With `earlyRequest`: how long before the request started (the end of the utterance) that
    /// model call went out.
    public var earlyRequestMs: Double?
    /// On the first line of a request: the model calls started early for it and taken back
    /// (newer words came, or the request said something else). Absent when none was.
    public var earlyCallsCancelled: Int?
    /// 1 on the first line of a request whose first app was opened while the user was still
    /// speaking. Absent otherwise.
    public var appOpenedEarly: Int?

    public init(run: Double, at: Double, turn: Int, retries: Int, settleMs: Double?, sendToFirstTokenMs: Double?,
                firstTokenToFirstCommandMs: Double?, turnTotalMs: Double, commands: Int, end: TurnEnd, pictureLongSide: Int?,
                requestsSent: Int? = nil, elements: TurnElementNumbers? = nil, lastInputToFrameMs: Double? = nil, request: Int? = nil) {
        self.run = run
        self.at = at
        self.turn = turn
        self.retries = retries
        self.settleMs = settleMs
        self.sendToFirstTokenMs = sendToFirstTokenMs
        self.firstTokenToFirstCommandMs = firstTokenToFirstCommandMs
        self.turnTotalMs = turnTotalMs
        self.commands = commands
        self.end = end
        self.pictureLongSide = pictureLongSide
        self.requestsSent = requestsSent
        elementsMs = elements?.elementsMs
        elementsCount = elements?.elementsCount
        elementsTruncated = elements?.elementsTruncated
        elementsSeen = elements?.elementsSeen
        elementsDropped = elements?.elementsDropped
        elementClicks = elements?.elementClicks
        pointClicks = elements?.pointClicks
        labelClicks = elements?.labelClicks
        self.lastInputToFrameMs = lastInputToFrameMs
        self.request = request
    }

    /// Nanoseconds as milliseconds, to 0.1 ms.
    static func milliseconds(_ nanoseconds: UInt64) -> Double { (Double(nanoseconds) / 100_000).rounded() / 10 }
}

/// Writes `TurnTiming` lines to `latency-YYYY-MM-DD.jsonl` (the local day) in `directory`, off
/// the caller's path and in order. The first line written deletes the log's files that are
/// more than `keepDays` days old. Failures are ignored: the log never stops a run.
public final class TimingLog: Sendable {
    public let directory: URL
    public let keepDays: Int
    private let queue = DispatchQueue(label: "secondhand.timing-log")
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone
    private let pruned = Mutex(false)

    public init(directory: URL, keepDays: Int = 7, timeZone: TimeZone = .current, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.keepDays = keepDays
        self.timeZone = timeZone
        self.now = now
    }

    /// The file for `date`'s day: `latency-2026-12-22.jsonl`.
    public func fileName(for date: Date) -> String { "latency-\(Self.day(date, timeZone))" + ".jsonl" }

    /// Adds one line (on the log's own queue).
    public func append(_ timing: TurnTiming) {
        queue.async { [self] in
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let today = now()
            if pruned.withLock({ let first = !$0; $0 = true; return first }) { prune(today: today) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard var line = try? encoder.encode(timing) else { return }
            line.append(0x0A)
            let url = directory.appending(path: fileName(for: today))
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url, options: .atomic)
            }
        }
    }

    /// Waits until every line handed to `append` so far is written.
    public func flush() { queue.sync {} }

    /// Deletes `latency-YYYY-MM-DD.jsonl` files whose day is more than `keepDays` days before
    /// `today`'s. Other files are left alone.
    private func prune(today: Date) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) else { return }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: today)
        guard let oldest = calendar.date(byAdding: .day, value: -keepDays, to: start) else { return }
        for name in names where name.hasPrefix("latency-") && name.hasSuffix(".jsonl") {
            let day = name.dropFirst("latency-".count).dropLast(".jsonl".count)
            guard let date = Self.parseDay(String(day), timeZone), date < oldest else { continue }
            try? fm.removeItem(at: directory.appending(path: name))
        }
    }

    private static func formatter(_ timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    static func day(_ date: Date, _ timeZone: TimeZone) -> String { formatter(timeZone).string(from: date) }
    static func parseDay(_ s: String, _ timeZone: TimeZone) -> Date? { formatter(timeZone).date(from: s) }
}
