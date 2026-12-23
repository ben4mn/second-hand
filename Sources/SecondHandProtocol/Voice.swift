import Foundation
import SecondHandCore

// Contracts for Ears (SecondHandVoice implements `VoiceSource`). Next to `AudioChunk`,
// because a voice source also delivers raw microphone audio for live sessions.
// See docs/ears.md.

/// Whether voice input can run on this Mac, and if not, why.
public enum VoiceAvailability: Hashable, Sendable {
    /// The on-device speech model is installed: listening can start at once.
    case ready
    /// The speech model for the language is not installed yet; it downloads when listening starts.
    case needsDownload
    /// The speech model is downloading or loading (fraction 0...1 when known).
    case preparing(progress: Double?)
    /// On-device speech needs macOS 26 or later.
    case needsNewerSystem
    /// The on-device speech model does not support this language (a locale identifier).
    case unsupportedLocale(String)
    /// The user has not allowed microphone access.
    case microphoneDenied
    /// Anything else, for example no input device. Safe to show.
    case unavailable(String)

    /// True if `startListening` can work now (a missing model downloads first).
    public var canListen: Bool {
        switch self {
        case .ready, .needsDownload: true
        default: false
        }
    }

    /// One short line for settings and the command bar.
    public var summary: String {
        switch self {
        case .ready: "Ready: speech is turned into text on this Mac"
        case .needsDownload: "The speech model downloads the first time you talk"
        case .preparing(let p?): "Downloading speech model (\(Int((min(max(p, 0), 1) * 100).rounded()))%)"
        case .preparing(nil): "Downloading speech model"
        case .needsNewerSystem: "Needs macOS 26"
        case .unsupportedLocale(let id): "On-device speech does not support \(id)"
        case .microphoneDenied: "Microphone access is off. Allow it in System Settings > Privacy & Security > Microphone."
        case .unavailable(let reason): reason
        }
    }
}

/// What the user has said so far in the current utterance.
public struct VoiceDraft: Hashable, Sendable {
    /// Text the recognizer has finalized; it will not change.
    public var finalized: String
    /// The newest guess for the words after it; it may still change.
    public var volatile: String

    public init(finalized: String = "", volatile: String = "") {
        self.finalized = finalized
        self.volatile = volatile
    }

    /// Finalized text and the volatile tail, joined by one space.
    public var text: String {
        [finalized, volatile].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    public var isEmpty: Bool { text.isEmpty }
}

/// Which rule ended an utterance, for the timing log (a number: `rawValue`).
public enum UtteranceEndRule: Int, Hashable, Sendable, CaseIterable {
    /// Silence in the raw audio, measured as it arrives.
    case audioPause = 1
    /// No new words for the pause on the recognizer's audio clock.
    case recognizerPause = 2
    /// No recognizer result at all for a long time.
    case backstop = 3
    /// Listening stopped.
    case stopped = 4
}

/// A finished utterance: the user spoke, then paused long enough.
///
/// Two utterances are equal when they say the same (`text`, `isStopCommand`): the timing
/// fields are measurements for the timing log, not part of what was said.
public struct Utterance: Hashable, Sendable {
    /// What was said (empty when only noise was heard).
    public var text: String
    /// The whole utterance was "stop" or "cancel".
    public var isStopCommand: Bool
    /// When the utterance's last new words were recognised (the monotonic clock). Nil when the
    /// source does not say.
    public var lastWordsAt: MonotonicInstant?
    /// The pause that ended the utterance, in force when it ended: the user's setting
    /// (`UtteranceTracker.Settings.endSilenceMs`), shorter or longer for words that look
    /// finished or not (`UtteranceTracker.Settings.endPause(for:)`). Nil when the source does not say.
    public var endPauseMs: Int?
    /// The silence measured when it ended, in ms: in the raw audio for `.audioPause`, on the
    /// recognizer's clock otherwise. Nil when the source does not say.
    public var silenceMs: Int?
    /// Which rule ended it. Nil when the source does not say.
    public var endedBy: UtteranceEndRule?

    public init(text: String, isStopCommand: Bool = false, lastWordsAt: MonotonicInstant? = nil, endPauseMs: Int? = nil,
                silenceMs: Int? = nil, endedBy: UtteranceEndRule? = nil) {
        self.text = text
        self.isStopCommand = isStopCommand
        self.lastWordsAt = lastWordsAt
        self.endPauseMs = endPauseMs
        self.silenceMs = silenceMs
        self.endedBy = endedBy
    }

    /// Nothing usable was said.
    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public static func == (a: Utterance, b: Utterance) -> Bool { a.text == b.text && a.isStopCommand == b.isStopCommand }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(text)
        hasher.combine(isStopCommand)
    }
}

/// Everything a voice source reports, in order.
public enum VoiceEvent: Hashable, Sendable {
    /// Availability changed (for example the speech model finished downloading).
    case availability(VoiceAvailability)
    /// The microphone turned on or off.
    case listening(Bool)
    /// Microphone input level, 0 (silence) ... 1 (loud). A few times a second while listening.
    case level(Double)
    /// The user started an utterance (the first words were recognized).
    case speechStarted
    /// The current utterance's text changed.
    case draft(VoiceDraft)
    /// The draft has not changed for a while and has at least two words: a good moment
    /// to start planning before the user finishes.
    case stableDraft(String)
    /// The user paused long enough: the utterance is complete.
    case utteranceEnded(Utterance)
    /// Raw microphone audio, 16-bit mono PCM. Only while listening with `rawAudio` on.
    case audio(AudioChunk)
    /// Something went wrong (safe to show; never contains audio or transcript text).
    case error(String)

    public var isAudio: Bool {
        if case .audio = self { return true }
        return false
    }
}

/// Ears: the microphone, on-device speech recognition and utterance tracking.
/// Implemented by SecondHandVoice (`LiveVoiceSource`), faked by `FakeVoiceSource` in
/// SecondHandTesting.
///
/// Audio and transcripts stay on the Mac: a source never logs or stores them. Raw audio
/// leaves the source only as `.audio` events, which the runtime passes to a live model
/// session that takes audio (`ProviderCapabilities.liveAudioIn`).
public protocol VoiceSource: AnyObject, Sendable {
    /// Every event for the source's lifetime. Single consumer; finishes after `close()`.
    var events: AsyncStream<VoiceEvent> { get }

    /// Whether listening can work, without turning the microphone on or downloading anything.
    func checkAvailability() async -> VoiceAvailability

    /// Turns the microphone on. Downloads the speech model first if needed (reporting
    /// `.availability(.preparing)`). With `rawAudio`, also emits `.audio` chunks.
    /// Problems arrive as `.availability` or `.error` events; it never throws.
    func startListening(rawAudio: Bool) async

    /// Turns `.audio` chunks on or off while listening.
    func setRawAudio(_ on: Bool) async

    /// Turns the microphone off. An utterance in progress ends now.
    func stopListening() async

    /// Stops everything and finishes `events`.
    func close() async
}
