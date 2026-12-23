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
    /// Where the last word starts, in seconds, when the recognizer says (final results).
    public var lastWordStart: Double?
    /// The text in pieces (a word with its spacing and punctuation) with where each starts,
    /// when the recognizer says (final results). Joined, they are `text`.
    public var words: [TimedWord]?

    public init(text: String, isFinal: Bool, start: Double = 0, end: Double = 0, lastWordStart: Double? = nil,
                words: [TimedWord]? = nil) {
        self.text = text
        self.isFinal = isFinal
        self.start = start
        self.end = end
        self.lastWordStart = lastWordStart
        self.words = words
    }
}

/// A piece of a final result's text (a word with its spacing and punctuation) and where it
/// starts, in seconds from the start of the stream.
public struct TimedWord: Hashable, Sendable {
    public var text: String
    public var start: Double

    public init(text: String, start: Double) {
        self.text = text
        self.start = start
    }
}

/// Whether the words so far look like a finished request (see `UtteranceTracker.Settings.shape`).
public enum SpeechShape: Sendable {
    /// A finished request: a short pause ends it.
    case complete
    /// Clearly not finished (it ends on "and", "the", "um"...): a longer pause ends it.
    case unfinished
    /// Cannot tell: the user's pause ends it.
    case unknown

    /// Words that do not end a request: connectives, articles, prepositions, fillers.
    public static let connectives: Set<String> = [
        "and", "then", "to", "the", "a", "an", "in", "on", "for", "with", "of", "so", "but", "or", "um", "uh", "like", "that",
    ]

    /// The default shape: `.unfinished` when the last word is one of `connectives` (case
    /// and punctuation ignored), otherwise `.unknown`.
    @Sendable public static func trailingConnective(_ text: String) -> SpeechShape {
        guard let last = UtteranceTracker.words(text).last else { return .unknown }
        return connectives.contains(last) ? .unfinished : .unknown
    }
}

/// Turns recognizer results into utterances: speech started, the draft (finalized text
/// plus the volatile tail), a stable draft once the words stop changing, and the end of
/// the utterance after a pause. Pure and clock-driven: the caller passes the time in and
/// calls `advance(to:)` at `nextDeadline`, so tests run on explicit instants.
///
/// The on-device recognizer streams volatile results in bursts about one second of audio
/// apart, each covering the audio it has processed so far, and sends nothing while the
/// words do not change (measured on macOS 26.7). So a pause is measured two ways:
///
/// - In the raw audio (`receive(_: VoiceActivity, at:)`, from `VoiceActivityDetector`), as
///   it arrives: the silence since speech last ended. Once the silence reaches the pause for
///   the words so far (`Settings.endPause(for:)`, less `finalizeLeadMs`), the tracker asks
///   the recognizer for its final text at once (`takeFinalizeRequest()`) instead of waiting
///   for its next burst, and the utterance ends as soon as that text covers the speech. It
///   asks no sooner: a finalize splits the recognizer's segment, and words said after the
///   split are recognized worse (measured: "and type hello world" became "And Taipello
///   World", once "...."). Without the final text after `finalGraceMs` it ends on a
///   volatile result that covers the speech, never on an older one; failing that, the
///   other rules below decide. This rule counts only for speech the detector heard after
///   the last utterance, and it stops counting for an utterance whose final text has a word
///   that starts after the detected end (the detector missed quiet speech).
/// - On the recognizer's audio clock, as audio processed past the last change of words
///   (the rule that also works without the detector, for example on noise it takes for
///   speech). It does not end an utterance while the detector reports a shorter pause.
///
/// The rules:
///
/// - Speech starts with the first result that has words (letters or digits).
/// - The draft is every final result of the utterance plus the newest volatile one.
/// - A stable draft is sent once per set of words, after a pause of `stableMs` with at least
///   `minStableWords`: in the audio, as soon as the final text is in; on the recognizer's
///   clock, confirmed `stableGraceMs` later (a burst can repeat the old words before it adds
///   new ones; new words cancel it).
/// - The pause that ends an utterance depends on its words (`shape`): `shortPauseMs` when
///   they look finished, `endSilenceMs` (the user's setting) when it cannot tell,
///   `endSilenceMs + unfinishedExtraMs` when they clearly go on (capped by the backstop).
/// - After the pause, the tracker waits up to `finalGraceMs` for the final text; new
///   words (on the recognizer's clock) or new speech (in the audio) keep the utterance going.
///   A final result that only corrects words already heard is not new speech.
/// - Backstop: no result at all for `endSilenceMs + resultGapMs` of wall time also ends it.
/// - Results that lie inside the audio of the last ended utterance are late corrections
///   and are ignored; a result that repeats it from its start loses those leading words.
/// - An utterance of only "stop" or "cancel" (any case, any punctuation) is a stop command.
/// - The utterance says when its last new words arrived (`Utterance.lastWordsAt`), the pause
///   in force (`endPauseMs`), the silence measured (`silenceMs`) and which rule ended it
///   (`endedBy`), for the timing log. Never its audio.
public struct UtteranceTracker: Sendable {
    /// Two settings are equal when their numbers and switches are: `shape` is not compared.
    public struct Settings: Hashable, Sendable {
        /// The pause (audio processed with no new words) that makes the draft stable.
        public var stableMs: Int
        /// The pause that ends an utterance (the user's setting), when the words say nothing.
        public var endSilenceMs: Int
        /// Fewer words than this never make a stable draft.
        public var minStableWords: Int
        /// After the pause, how long to wait for the final text of a volatile tail.
        public var finalGraceMs: Int
        /// Extra wall time, past `endSilenceMs`, to wait for a silent recognizer.
        public var resultGapMs: Int
        /// After the stable pause is heard on the recognizer's clock, how long new words may
        /// still arrive in the same burst before the stable draft is sent.
        public var stableGraceMs: Int
        /// Use the pause in the raw audio (`VoiceActivity` updates) when the source sends them.
        public var audioPause: Bool
        /// How long before the end pause is over the recognizer is asked for its final text
        /// (nil: never asked; it finalizes on its own about a second after the speech).
        public var finalizeLeadMs: Int?
        /// Also ask after this much silence, however long the end pause (nil: no). Measured
        /// faster by about 70 ms, but it splits the recognizer's segment at short pauses.
        public var finalizeAfterMs: Int?
        /// The pause for words that look finished (`SpeechShape.complete`), at most `endSilenceMs`.
        public var shortPauseMs: Int
        /// Added to `endSilenceMs` for words that clearly go on (`SpeechShape.unfinished`).
        public var unfinishedExtraMs: Int
        /// Whether the words so far look finished. Called with the draft's text; never logged.
        public var shape: @Sendable (String) -> SpeechShape

        public init(stableMs: Int = 400, endSilenceMs: Int = 800, minStableWords: Int = 3, finalGraceMs: Int = 300,
                    resultGapMs: Int = 1500, stableGraceMs: Int = 100, audioPause: Bool = true, finalizeLeadMs: Int? = 0,
                    finalizeAfterMs: Int? = nil, shortPauseMs: Int = 350, unfinishedExtraMs: Int = 700,
                    shape: @escaping @Sendable (String) -> SpeechShape = SpeechShape.trailingConnective) {
            self.stableMs = stableMs
            self.endSilenceMs = endSilenceMs
            self.minStableWords = minStableWords
            self.finalGraceMs = finalGraceMs
            self.resultGapMs = resultGapMs
            self.stableGraceMs = stableGraceMs
            self.audioPause = audioPause
            self.finalizeLeadMs = finalizeLeadMs
            self.finalizeAfterMs = finalizeAfterMs
            self.shortPauseMs = shortPauseMs
            self.unfinishedExtraMs = unfinishedExtraMs
            self.shape = shape
        }

        /// The pause that ends an utterance with these words, in ms.
        public func endPause(for text: String) -> Int {
            switch shape(text) {
            case .complete: min(shortPauseMs, endSilenceMs)
            case .unknown: endSilenceMs
            case .unfinished: endSilenceMs + min(unfinishedExtraMs, resultGapMs)
            }
        }

        private var numbers: [Int] {
            [stableMs, endSilenceMs, minStableWords, finalGraceMs, resultGapMs, stableGraceMs, audioPause ? 1 : 0,
             finalizeLeadMs ?? Int.min, finalizeAfterMs ?? Int.min, shortPauseMs, unfinishedExtraMs]
        }

        public static func == (a: Settings, b: Settings) -> Bool { a.numbers == b.numbers }
        public func hash(into hasher: inout Hasher) { hasher.combine(numbers) }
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
    /// When the result that last changed the words arrived (the utterance's `lastWordsAt`).
    private var wordsChangedAt: MonotonicInstant?
    private var utteranceStart = 0.0
    private var lastResultAt: MonotonicInstant?
    /// Set once the stable pause was heard; the stable draft goes out `stableGraceMs` later.
    private var stableSince: MonotonicInstant?
    /// Set once the end pause was heard while a volatile tail still waits for its final text.
    private var endingSince: MonotonicInstant?
    private var stableSent: String?
    /// The audio the utterance's final results cover, up to (seconds), and the newest volatile result's end.
    private var finalThrough = 0.0
    private var volatileThrough = 0.0
    /// The detector missed speech in this utterance: its pause does not count.
    private var audioDistrusted = false
    /// Set once the pause in the audio was heard while the final text is not in yet.
    private var audioEndingSince: MonotonicInstant?
    /// The grace for the final text ran out in this pause without text that covers the speech.
    private var audioGraceOver = false
    /// The last ended utterance: where its audio began and ended (the audio heard when it
    /// ended, by the recognizer or the detector), how many words it had, and whether it ended
    /// on a volatile result (its recognizer segment still open, its final text still to come).
    private var committedStart = 0.0
    private var committedThrough = 0.0
    private var committedWords = 0
    private var committedOnVolatile = false
    /// The detector's newest view (kept across utterances: the audio goes on): the audio
    /// heard, where its speech last ended, and where that speech counts as ended for the
    /// rules (`audioSpeechEnd`: detector speech that brought no words is left out).
    private var audioThrough = 0.0
    private var audioRawEnd: Double?
    private var audioSpeechEnd: Double?
    /// The detector's raw speech end when the words last changed.
    private var audioRawEndAtChange: Double?
    /// The detector's current stretch of speech (after a silence of `Self.stretchGap`)
    /// began later than the last change of words plus the pause: noise.
    private var audioNoiseStretch = false
    /// The recognizer was asked for its final text in this pause; the request not yet taken.
    private var finalizeAsked = false
    private var finalizeWanted = false

    public init(settings: Settings = Settings()) {
        self.settings = settings
    }

    /// Feeds one result that arrived at `now`. Returns the events it causes (the end of
    /// the utterance included, when this result shows the pause).
    public mutating func receive(_ result: TranscriptResult, at now: MonotonicInstant) -> [VoiceEvent] {
        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if committedThrough > 0 {
            // Words of audio before the end of the last utterance never start or join a later one.
            if result.end <= committedThrough + 0.001 { return [] } // a late correction of an ended utterance
            if result.start <= committedStart + 0.001 {
                // It transcribes the ended utterance's audio again, from its start.
                if !result.isFinal { return [] } // its new words, if any, come again in the final
                if let words = result.words {
                    text = Self.text(of: words, from: committedThrough)
                } else if committedOnVolatile {
                    return [] // the late final of an utterance that ended on a volatile result
                } else {
                    text = Self.dropLeadingWords(text, committedWords)
                }
            }
        }
        // After a finalize the recognizer sometimes sends a final of punctuation alone ("...")
        // for words its volatile result had (seen four times on the test sentences): keep those words.
        let punctuationOnly = !text.isEmpty && !Self.hasWords(text)
        // A segment after a finalize can start with punctuation for the silence before it ("..", ", ..").
        text = Self.dropLeadingNonWords(text)
        var out: [VoiceEvent] = []
        if !isSpeaking {
            guard Self.hasWords(text) else { return [] }
            isSpeaking = true
            utteranceStart = result.start
            heardAtChange = result.end
            wordsChangedAt = now
            out.append(.speechStarted)
        }
        lastResultAt = now
        if result.isFinal {
            if Self.hasWords(text) {
                finals.append(text)
            } else if punctuationOnly, Self.hasWords(volatile) {
                finals.append(volatile)
            }
            volatile = ""
            finalThrough = max(finalThrough, result.end)
            if let start = result.lastWordStart, let end = audioSpeechSinceCommit, start > end + 0.2 {
                audioDistrusted = true // a word the detector did not hear
                audioEndingSince = nil
            }
        } else {
            volatile = text
            volatileThrough = result.end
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
            // New words while talking. A final result that only corrects words already
            // heard (it covers no new audio) is not new speech.
            if !result.isFinal || newAudio {
                heardAtChange = heardThrough
                wordsChangedAt = now
                stableSince = nil
                endingSince = nil
                wordsArrived()
            }
        }
        let pause = heardThrough - heardAtChange + 0.001
        if stableSince == nil, stableSent != wordsKey, pause >= Double(settings.stableMs) / 1000,
           Self.words(draft.text).count >= settings.minStableWords {
            stableSince = now
        }
        let endPause = settings.endPause(for: draft.text)
        if endingSince == nil, pause >= Double(endPause) / 1000, !audioShowsShorterPause(than: endPause) {
            endingSince = now
        }
        // The pause in the audio first: when it holds, it is the better measure.
        let audio = checkAudioPause(at: now)
        if !isSpeaking { return out + audio }
        // The pause was heard and the final text is in: done. After a volatile result,
        // wait (up to `finalGraceMs`) for the final text or new words.
        if endingSince != nil, result.isFinal, draft.volatile.isEmpty {
            return out + finish(.recognizerPause, silenceMs: Int((heardThrough - heardAtChange) * 1000 + 0.5), pauseMs: endPause)
        }
        return out + audio
    }

    /// Feeds the voice-activity detector's newest view of the audio, arrived at `now`.
    public mutating func receive(_ activity: VoiceActivity, at now: MonotonicInstant) -> [VoiceEvent] {
        guard settings.audioPause else { return [] }
        if let end = activity.speechEnd, end > (audioRawEnd ?? -1) + 0.0005 {
            let silenceBefore = audioRawEnd.map { audioThrough - $0 } ?? .infinity
            audioRawEnd = end
            // Detector speech counts only while it may bring words. A stretch that starts
            // after a silence later than the last change of words plus the pause, or speech
            // that goes on a burst past them with no new words, brought none: noise (music,
            // a voice from a video). It must not hold the end until the backstop.
            let pause = Double(settings.endPause(for: draft.text)) / 1000
            if silenceBefore >= Self.stretchGap {
                audioNoiseStretch = isSpeaking && audioThrough > heardAtChange + pause
            }
            let pastTheWords = isSpeaking && end > heardAtChange + pause + Self.burstGap
            if pastTheWords, let atChange = audioRawEndAtChange, let counted = audioSpeechEnd, counted > atChange {
                audioSpeechEnd = atChange // the speech since the words was noise: the pause counts from them
            }
            if !audioNoiseStretch, !pastTheWords { speechCounts(end) }
        }
        audioThrough = max(audioThrough, activity.through)
        return checkAudioPause(at: now)
    }

    /// The silence after which detector speech is a new stretch (shorter gaps are within speech).
    static let stretchGap = 0.3
    /// Audio past the last change of words, beyond the pause, after which detector speech
    /// with no new words is noise: one burst of the recognizer (bursts came 890 to 1080 ms
    /// apart) with room to spare.
    static let burstGap = 1.2

    /// Detector speech that counts: a new pause starts when it stops.
    private mutating func speechCounts(_ end: Double) {
        guard end > (audioSpeechEnd ?? -1) + 0.0005 else { return }
        audioSpeechEnd = end
        finalizeAsked = false
        audioEndingSince = nil
        audioGraceOver = false
        if audioSpeechSinceCommit != nil { endingSince = nil }
    }

    /// New words: the detector's speech so far may be them, so it all counts again.
    private mutating func wordsArrived() {
        audioNoiseStretch = false
        audioRawEndAtChange = audioRawEnd
        if let raw = audioRawEnd { speechCounts(raw) }
    }

    /// True once (per pause in the audio) when the recognizer should finalize what it has heard now.
    public mutating func takeFinalizeRequest() -> Bool {
        defer { finalizeWanted = false }
        return finalizeWanted
    }

    /// Runs the timers up to `now`. Call it at `nextDeadline` (or later).
    public mutating func advance(to now: MonotonicInstant) -> [VoiceEvent] {
        guard isSpeaking else { return [] }
        let pauseMs = settings.endPause(for: draft.text)
        if let end = audioDeadline, now >= end, endingDeadline.map({ end <= $0 }) ?? true {
            if volatileCovers { return finish(.audioPause, silenceMs: audioSilenceMs, pauseMs: pauseMs) }
            // No text that covers the speech: never end on an older guess. Ask again and
            // let the final text (whenever it comes) or the other rules end it.
            audioGraceOver = true
            audioEndingSince = nil
            finalizeWanted = settings.finalizeLeadMs != nil || settings.finalizeAfterMs != nil
            return []
        }
        if let end = endingDeadline, now >= end {
            return finish(.recognizerPause, silenceMs: Int((heardThrough - heardAtChange) * 1000 + 0.5), pauseMs: pauseMs)
        }
        if let end = backstopDeadline, now >= end {
            return finish(.backstop, silenceMs: audioSilenceMs ?? Int((heardThrough - heardAtChange) * 1000 + 0.5), pauseMs: pauseMs)
        }
        if let s = stableDeadline, now >= s {
            stableSent = wordsKey
            stableSince = nil
            return [.stableDraft(draft.text)]
        }
        return []
    }

    /// When `advance(to:)` next has something to do (nil: nothing pending).
    public var nextDeadline: MonotonicInstant? {
        guard isSpeaking else { return nil }
        return [stableDeadline, endingDeadline, backstopDeadline, audioDeadline].compactMap { $0 }.min()
    }

    /// Ends the utterance in progress now (for example, listening stopped).
    public mutating func flush() -> [VoiceEvent] {
        isSpeaking ? finish(.stopped, silenceMs: audioSilenceMs, pauseMs: settings.endPause(for: draft.text)) : []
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

    /// The pieces that start at `cut` (seconds) or later, joined, from their first word on.
    static func text(of words: [TimedWord], from cut: Double) -> String {
        let kept = words.filter { $0.start >= cut - 0.001 }.map(\.text).joined()
        return dropLeadingNonWords(kept.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `text` from its first word on.
    static func dropLeadingNonWords(_ text: String) -> String {
        guard let first = text.split(whereSeparator: \.isWhitespace).firstIndex(where: { hasWords(String($0)) }) else { return "" }
        return text.split(whereSeparator: \.isWhitespace)[first...].joined(separator: " ")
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

    /// Where speech in the audio ended, if the detector heard speech after the last utterance.
    private var audioSpeechSinceCommit: Double? {
        guard settings.audioPause, let end = audioSpeechEnd, end > committedThrough + 0.001 else { return nil }
        return end
    }

    /// The silence in the audio since that speech, in ms (nil: the audio pause does not count now).
    private var audioSilenceMs: Int? {
        guard !audioDistrusted, let end = audioSpeechSinceCommit else { return nil }
        return Int(((audioThrough - end) * 1000).rounded())
    }

    /// The detector reports a pause that has not reached `pauseMs` yet.
    private func audioShowsShorterPause(than pauseMs: Int) -> Bool {
        guard let silence = audioSilenceMs else { return false }
        return silence > 0 && silence < pauseMs
    }

    /// The final text covers the speech the detector heard.
    private var finalIn: Bool {
        guard let end = audioSpeechSinceCommit else { return false }
        return draft.volatile.isEmpty && finalThrough + 0.05 >= end
    }

    /// The newest volatile result covers the speech with room to spare (its last words are in).
    private var volatileCovers: Bool {
        guard let end = audioSpeechSinceCommit else { return false }
        return !draft.volatile.isEmpty && volatileThrough >= end + 0.25
    }

    /// The grace for the final text after the pause in the audio.
    private var audioDeadline: MonotonicInstant? {
        guard isSpeaking, !audioGraceOver else { return nil }
        return audioEndingSince?.adding(ms: settings.finalGraceMs)
    }

    /// The rules of the pause in the audio, after any new result or detector update.
    private mutating func checkAudioPause(at now: MonotonicInstant) -> [VoiceEvent] {
        guard let silence = audioSilenceMs else { return [] }
        let pauseMs = settings.endPause(for: draft.text)
        let early = settings.finalizeAfterMs.map { silence >= $0 } ?? false
        let late = settings.finalizeLeadMs.map { silence >= pauseMs - $0 } ?? false
        if !finalizeAsked, early || late {
            finalizeAsked = true
            finalizeWanted = true
        }
        guard isSpeaking else { return [] }
        if silence >= pauseMs {
            if finalIn { return finish(.audioPause, silenceMs: silence, pauseMs: pauseMs) }
            if audioEndingSince == nil, !audioGraceOver { audioEndingSince = now }
            return []
        }
        if finalIn || volatileCovers, silence >= settings.stableMs, stableSent != wordsKey,
           Self.words(draft.text).count >= settings.minStableWords {
            stableSent = wordsKey
            stableSince = nil
            return [.stableDraft(draft.text)]
        }
        return []
    }

    private var stableDeadline: MonotonicInstant? {
        guard isSpeaking, let since = stableSince, stableSent != wordsKey else { return nil }
        return since.adding(ms: settings.stableGraceMs)
    }

    /// The recognizer's pause was heard: the grace for its final text.
    private var endingDeadline: MonotonicInstant? {
        guard isSpeaking, let since = endingSince else { return nil }
        return since.adding(ms: settings.finalGraceMs)
    }

    private var backstopDeadline: MonotonicInstant? {
        guard isSpeaking, endingSince == nil else { return nil }
        return lastResultAt?.adding(ms: settings.endSilenceMs + settings.resultGapMs)
    }

    private mutating func finish(_ rule: UtteranceEndRule, silenceMs: Int?, pauseMs: Int) -> [VoiceEvent] {
        let text = draft.text
        let utterance = Utterance(text: text, isStopCommand: Self.isStopCommand(text), lastWordsAt: wordsChangedAt, endPauseMs: pauseMs,
                                  silenceMs: silenceMs, endedBy: rule)
        let start = utteranceStart
        // All audio heard so far belongs to this utterance: by the recognizer, and by the
        // detector (a late final can reach past the recognizer's newest result).
        let through = max(committedThrough, heardThrough, audioThrough)
        let count = Self.words(text).count
        let onVolatile = !draft.volatile.isEmpty
        // Ending on a volatile result: ask the recognizer to close its segment now, so its
        // final for these words comes at once and not with the next speech.
        let canFinalize = settings.finalizeLeadMs != nil || settings.finalizeAfterMs != nil
        let wanted = onVolatile && canFinalize && (finalizeWanted || !finalizeAsked)
        let (audioThrough, audioRawEnd, audioSpeechEnd) = (self.audioThrough, self.audioRawEnd, self.audioSpeechEnd)
        let finalizeAsked = self.finalizeAsked || wanted
        self = UtteranceTracker(settings: settings)
        committedStart = start
        committedThrough = through
        committedWords = count
        committedOnVolatile = onVolatile
        self.audioThrough = audioThrough
        self.audioRawEnd = audioRawEnd
        self.audioSpeechEnd = audioSpeechEnd
        self.finalizeAsked = finalizeAsked
        finalizeWanted = wanted
        return [.utteranceEnded(utterance)]
    }
}

extension MonotonicInstant {
    func adding(ms: Int) -> MonotonicInstant {
        MonotonicInstant(nanoseconds: nanoseconds &+ UInt64(max(0, ms)) * 1_000_000)
    }
}
