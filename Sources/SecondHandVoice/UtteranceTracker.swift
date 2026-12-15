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
/// Rules (docs/ears.md):
/// - Speech starts with the first result that has words (letters or digits).
/// - The draft is every final result of the utterance plus the newest volatile one.
/// - A stable draft is sent once per set of words, when the words (case and
///   punctuation ignored) have not changed for `stableMs` and there are at least
///   `minStableWords`.
/// - The utterance ends `endSilenceMs` after the last new speech: a result whose words
///   changed or that covers audio past what was heard before. A final result that only
///   finalizes the same words does not extend it.
/// - Results that start before the end of the last ended utterance are late
///   corrections of it and are ignored.
/// - An utterance of only "stop" or "cancel" (any case, any punctuation) is a stop command.
public struct UtteranceTracker: Sendable {
    public struct Settings: Hashable, Sendable {
        /// How long the words must stay the same before the draft counts as stable.
        public var stableMs: Int
        /// The pause that ends an utterance.
        public var endSilenceMs: Int
        /// Fewer words than this never make a stable draft.
        public var minStableWords: Int

        public init(stableMs: Int = 400, endSilenceMs: Int = 800, minStableWords: Int = 2) {
            self.stableMs = stableMs
            self.endSilenceMs = endSilenceMs
            self.minStableWords = minStableWords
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
    private var audioEnd = 0.0
    private var lastSpeechAt: MonotonicInstant?
    private var lastChangeAt: MonotonicInstant?
    private var stableSent: String?
    /// End of the last ended utterance, in audio seconds.
    private var committedThrough = 0.0

    public init(settings: Settings = Settings()) {
        self.settings = settings
    }

    /// Feeds one result that arrived at `now`. Returns the events it causes.
    public mutating func receive(_ result: TranscriptResult, at now: MonotonicInstant) -> [VoiceEvent] {
        if result.start + 0.001 < committedThrough { return [] } // a late correction of an ended utterance
        var out: [VoiceEvent] = []
        if !isSpeaking {
            guard Self.hasWords(result.text) else { return [] }
            isSpeaking = true
            out.append(.speechStarted)
        }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let newAudio = result.end > audioEnd + 0.001
        audioEnd = max(audioEnd, result.end)
        if key != wordsKey {
            wordsKey = key
            lastChangeAt = now
            lastSpeechAt = now
        } else if newAudio {
            lastSpeechAt = now
        }
        if lastSpeechAt == nil { lastSpeechAt = now }
        if lastChangeAt == nil { lastChangeAt = now }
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

    /// True if `text` is only "stop" or "cancel" (repeated words allowed), in any case and with any punctuation.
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

    private var stableDeadline: MonotonicInstant? {
        guard isSpeaking, let changed = lastChangeAt, stableSent != wordsKey,
              Self.words(draft.text).count >= settings.minStableWords else { return nil }
        return changed.adding(ms: settings.stableMs)
    }

    private var endDeadline: MonotonicInstant? {
        guard isSpeaking, let last = lastSpeechAt else { return nil }
        return last.adding(ms: settings.endSilenceMs)
    }

    private mutating func finish() -> [VoiceEvent] {
        let text = draft.text
        let utterance = Utterance(text: text, isStopCommand: Self.isStopCommand(text))
        let through = max(committedThrough, audioEnd)
        self = UtteranceTracker(settings: settings)
        committedThrough = through
        return [.utteranceEnded(utterance)]
    }
}

extension MonotonicInstant {
    func adding(ms: Int) -> MonotonicInstant {
        MonotonicInstant(nanoseconds: nanoseconds &+ UInt64(max(0, ms)) * 1_000_000)
    }
}
