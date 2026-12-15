import Foundation
import SecondHandCore
import SecondHandProtocol

/// One recognizer result: text for a stretch of audio.
public struct TranscriptResult: Hashable, Sendable {
    public var text: String
    /// False while the recognizer may still change it (a volatile result).
    public var isFinal: Bool
    /// The audio it covers, in seconds from the start of the stream.
    public var start: Double
    public var end: Double

    public init(text: String, isFinal: Bool, start: Double = 0, end: Double = 0) {
        self.text = text
        self.isFinal = isFinal
        self.start = start
        self.end = end
    }
}

/// Turns recognizer results into utterances: speech started, the draft (finalized text
/// plus the volatile tail), a stable draft once the words stop changing, and the end of
/// the utterance after a pause. Pure and clock-driven: the caller passes the time in and
/// calls `advance(to:)` at `nextDeadline`, so tests run on explicit instants.
///
/// The on-device recognizer streams volatile results in bursts about one second of audio
/// apart, each covering the audio it has processed so far (measured on macOS 26.7). A
/// wall-clock "no result for 800 ms" rule would end utterances between two bursts, in
/// the middle of a sentence. So the pause is measured on the recognizer's audio clock:
///
/// - Speech starts with the first result that has words (letters or digits).
/// - The draft is every final result of the utterance plus the newest volatile one.
/// - A stable draft is sent once per set of words, when the words (case and
///   punctuation ignored) have not changed for `stableMs` of wall time and there are at
///   least `minStableWords`.
/// - The utterance ends once the recognizer has processed `endSilenceMs` of audio past
///   the last change of words without new ones, and its final text is in. After the
///   pause it waits up to `finalGraceMs` for that final result (it normally follows
///   within 50 ms); new words in that time keep the utterance going. A final result
///   that only corrects words already heard is not new speech.
/// - Backstop: no result at all for `endSilenceMs + resultGapMs` of wall time also ends it.
/// - Results that lie inside the audio of the last ended utterance are late corrections
///   and are ignored; a result that repeats it from its start loses those leading words.
/// - An utterance of only "stop" or "cancel" (any case, any punctuation) is a stop command.
public struct UtteranceTracker: Sendable {
    public struct Settings: Hashable, Sendable {
        /// How long the words must stay the same before the draft counts as stable.
        public var stableMs: Int
        /// The pause that ends an utterance, in audio the recognizer has processed.
        public var endSilenceMs: Int
        /// Fewer words than this never make a stable draft.
        public var minStableWords: Int
        /// After the pause, how long to wait for the final text of a volatile tail.
        public var finalGraceMs: Int
        /// Extra wall time, past `endSilenceMs`, to wait for a silent recognizer.
        public var resultGapMs: Int

        public init(stableMs: Int = 400, endSilenceMs: Int = 800, minStableWords: Int = 2, finalGraceMs: Int = 300, resultGapMs: Int = 1500) {
            self.stableMs = stableMs
            self.endSilenceMs = endSilenceMs
            self.minStableWords = minStableWords
            self.finalGraceMs = finalGraceMs
            self.resultGapMs = resultGapMs
        }
    }

    public var settings: Settings
    /// True between speech start and the end of the utterance.
    public private(set) var isSpeaking = false
    /// The current utterance's text.
    public private(set) var draft = VoiceDraft()

    private var finals: [String] = []
    private var volatile = ""
    private var wordsKey = ""
    /// Audio processed so far (the newest result's end), in seconds.
    private var heardThrough = 0.0
    /// `heardThrough` when the words last changed.
    private var heardAtChange = 0.0
    private var utteranceStart = 0.0
    private var lastResultAt: MonotonicInstant?
    private var lastChangeAt: MonotonicInstant?
    /// Set once the pause was heard while a volatile tail still waits for its final text.
    private var endingSince: MonotonicInstant?
    private var stableSent: String?
    /// The last ended utterance: where its audio began and ended, and how many words it had.
    private var committedStart = 0.0
    private var committedThrough = 0.0
    private var committedWords = 0

    public init(settings: Settings = Settings()) {
        self.settings = settings
    }

    /// Feeds one result that arrived at `now`. Returns the events it causes (the end of
    /// the utterance included, when this result shows the pause).
    public mutating func receive(_ result: TranscriptResult, at now: MonotonicInstant) -> [VoiceEvent] {
        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if committedThrough > 0 {
            if result.end <= committedThrough + 0.001 { return [] } // a late correction of an ended utterance
            if result.start <= committedStart + 0.001 { text = Self.dropLeadingWords(text, committedWords) }
        }
        var out: [VoiceEvent] = []
        if !isSpeaking {
            guard Self.hasWords(text) else { return [] }
            isSpeaking = true
            utteranceStart = result.start
            heardAtChange = result.end
            out.append(.speechStarted)
        }
        lastResultAt = now
        if result.isFinal {
            if Self.hasWords(text) { finals.append(text) }
            volatile = ""
        } else {
            volatile = text
        }
        let next = VoiceDraft(finalized: finals.joined(separator: " "), volatile: volatile)
        if next != draft {
            draft = next
            out.append(.draft(next))
        }
        let key = Self.words(draft.text).joined(separator: " ")
        let newAudio = result.end > heardThrough + 0.001
        heardThrough = max(heardThrough, result.end)
        if key != wordsKey {
            wordsKey = key
            lastChangeAt = now
            // New words while talking. A final result that only corrects words already
            // heard (it covers no new audio) is not new speech.
            if !result.isFinal || newAudio {
                heardAtChange = heardThrough
                endingSince = nil
            }
        }
        if lastChangeAt == nil { lastChangeAt = now }
        if endingSince == nil, heardThrough - heardAtChange >= Double(settings.endSilenceMs) / 1000 - 0.001 {
            endingSince = now
        }
        // The pause was heard and the final text is in: done. After a volatile result,
        // wait (up to `finalGraceMs`) for the final text or new words.
        if endingSince != nil, result.isFinal, draft.volatile.isEmpty { return out + finish() }
        return out
    }

    /// Runs the timers up to `now`. Call it at `nextDeadline` (or later).
    public mutating func advance(to now: MonotonicInstant) -> [VoiceEvent] {
        guard isSpeaking else { return [] }
        if let end = endDeadline, now >= end { return finish() }
        if let s = stableDeadline, now >= s {
            stableSent = wordsKey
            return [.stableDraft(draft.text)]
        }
        return []
    }

    /// When `advance(to:)` next has something to do (nil: nothing pending).
    public var nextDeadline: MonotonicInstant? {
        [stableDeadline, endDeadline].compactMap { $0 }.min()
    }

    /// Ends the utterance in progress now (for example, listening stopped).
    public mutating func flush() -> [VoiceEvent] {
        isSpeaking ? finish() : []
    }

    /// Forgets everything, including the last utterance's audio time (a new stream).
    public mutating func reset() {
        self = UtteranceTracker(settings: settings)
    }

    // MARK: - Rules

    /// True if `text` is only "stop" or "cancel" (up to three times), in any case and with any punctuation.
    public static func isStopCommand(_ text: String) -> Bool {
        let w = words(text)
        return !w.isEmpty && w.count <= 3 && w.allSatisfy { $0 == "stop" || $0 == "cancel" }
    }

    /// Lowercased words: runs of letters, digits and apostrophes.
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}") }
            .map(String.init)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    static func hasWords(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    /// `text` without its first `count` words (whitespace-separated tokens with letters or digits).
    static func dropLeadingWords(_ text: String, _ count: Int) -> String {
        guard count > 0 else { return text }
        var dropped = 0
        var rest: [Substring] = []
        for token in text.split(whereSeparator: \.isWhitespace) {
            if dropped < count {
                if hasWords(String(token)) { dropped += 1 }
                continue
            }
            rest.append(token)
        }
        return rest.joined(separator: " ")
    }

    private var stableDeadline: MonotonicInstant? {
        guard isSpeaking, endingSince == nil, let changed = lastChangeAt, stableSent != wordsKey,
              Self.words(draft.text).count >= settings.minStableWords else { return nil }
        return changed.adding(ms: settings.stableMs)
    }

    private var endDeadline: MonotonicInstant? {
        guard isSpeaking else { return nil }
        if let since = endingSince { return since.adding(ms: settings.finalGraceMs) }
        return lastResultAt?.adding(ms: settings.endSilenceMs + settings.resultGapMs)
    }

    private mutating func finish() -> [VoiceEvent] {
        let text = draft.text
        let utterance = Utterance(text: text, isStopCommand: Self.isStopCommand(text))
        let start = utteranceStart
        let through = max(committedThrough, heardThrough)
        let count = Self.words(text).count
        self = UtteranceTracker(settings: settings)
        committedStart = start
        committedThrough = through
        committedWords = count
        return [.utteranceEnded(utterance)]
    }
}

extension MonotonicInstant {
    func adding(ms: Int) -> MonotonicInstant {
        MonotonicInstant(nanoseconds: nanoseconds &+ UInt64(max(0, ms)) * 1_000_000)
    }
}
