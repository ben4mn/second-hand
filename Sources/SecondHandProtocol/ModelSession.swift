import Foundation
import SecondHandCore

// Contracts for Brain (SecondHandProviders implements `ModelSession`).

/// What a provider/model combination can do. The agent loop adapts to it.
public struct ProviderCapabilities: Hashable, Sendable {
    /// Continuous video input (`LiveModelSession.pushFrame`), with its max frame rate.
    public struct LiveVideo: Hashable, Sendable {
        public var maxFps: Double
        public init(maxFps: Double) { self.maxFps = maxFps }
    }

    /// nil: frames only travel inside `TurnInput`.
    public var liveVideo: LiveVideo?
    /// Accepts streamed microphone audio (`LiveModelSession.pushAudio`).
    public var liveAudioIn: Bool
    /// Produces speech (`ModelEvent.speech`).
    public var audioOut: Bool
    /// Coordinate space the model is most accurate in. The agent configures the parser
    /// prompt and `CoordinateMapper` to match.
    public var preferredCoordinates: CoordinateSpace
    /// Largest image side worth sending; frames are downscaled to fit.
    public var maxImageLongSide: Int
    /// Most pixels a picture may have; nil: no limit known. A server that shrinks a larger
    /// picture would make the model's coordinates refer to a picture the loop never sent.
    public var maxImagePixels: Int?
    /// Provider supports prompt caching (keep the system prompt byte-stable).
    public var supportsPromptCaching: Bool
    /// Set when the model answers in pixels of a picture its server resized
    /// (`ModelCoordinateSpace.resizedPixels`). The agent maps pointer coordinates
    /// against `modelPictureSize(for:)` instead of the size it sent.
    public var modelImageResize: ImageResizeRule?
    /// The model runs on this machine or the local network (loopback, private and
    /// link-local addresses, `.local` names; e.g. Ollama): a cold model load can take long
    /// before the first byte.
    public var isLocal: Bool

    public init(liveVideo: LiveVideo? = nil, liveAudioIn: Bool = false, audioOut: Bool = false,
                preferredCoordinates: CoordinateSpace = .pixels, maxImageLongSide: Int = 1568,
                supportsPromptCaching: Bool = false, modelImageResize: ImageResizeRule? = nil, isLocal: Bool = false,
                maxImagePixels: Int? = nil) {
        self.maxImagePixels = maxImagePixels
        self.liveVideo = liveVideo
        self.liveAudioIn = liveAudioIn
        self.audioOut = audioOut
        self.preferredCoordinates = preferredCoordinates
        self.maxImageLongSide = maxImageLongSide
        self.supportsPromptCaching = supportsPromptCaching
        self.modelImageResize = modelImageResize
        self.isLocal = isLocal
    }

    /// The long side to send a picture of `aspect` (long side over short side) at:
    /// `maxImageLongSide`, and small enough to stay within `maxImagePixels`.
    public func pictureLongSide(aspect: Double) -> Int {
        guard let px = maxImagePixels, px > 0, aspect >= 1 else { return maxImageLongSide }
        return max(2, min(maxImageLongSide, Int((Double(px) * aspect).squareRoot().rounded(.down))))
    }

    /// The picture size the model's coordinates refer to, for a picture sent at `sent`.
    public func modelPictureSize(for sent: CGSize) -> CGSize {
        modelImageResize?.resized(sent) ?? sent
    }
}

/// Names a Keychain item holding an API key. Holds the account name only, never
/// the key; its description is safe to log.
public struct APIKeyReference: Hashable, Sendable, CustomStringConvertible {
    /// Keychain account, e.g. `ProviderKind.keychainAccount` (`apikey.anthropic`).
    public let keychainAccount: String
    public init(keychainAccount: String) { self.keychainAccount = keychainAccount }
    public var description: String { "keychain:\(keychainAccount)" }
}

/// Everything a session needs to start.
public struct SessionConfig: Hashable, Sendable {
    /// Full system prompt, normally built around `ActionLanguagePrompt.render`.
    public var systemPrompt: String
    /// Provider model id, e.g. a model name string from the provider's docs.
    public var modelID: String
    public var apiKey: APIKeyReference
    /// The job this session does. Actor sessions get frames and write commands;
    /// watcher and safety sessions are short classifier calls.
    public var role: ModelRole
    /// Coordinate space the prompt told the model to use.
    public var coordinateSpace: CoordinateSpace
    /// Optional cap on output tokens per turn.
    public var maxOutputTokens: Int?

    public init(systemPrompt: String, modelID: String, apiKey: APIKeyReference, role: ModelRole = .actor,
                coordinateSpace: CoordinateSpace = .pixels, maxOutputTokens: Int? = nil) {
        self.systemPrompt = systemPrompt
        self.modelID = modelID
        self.apiKey = apiKey
        self.role = role
        self.coordinateSpace = coordinateSpace
        self.maxOutputTokens = maxOutputTokens
    }
}

/// A frame as sent to a model: the image plus its capture metadata.
public struct SentFrame: Hashable, Sendable {
    public let encoded: EncodedFrame
    public let info: FrameInfo
    public init(encoded: EncodedFrame, info: FrameInfo) {
        self.encoded = encoded
        self.info = info
    }
}

extension Receipt {
    /// The reason of a command that was held back starts with this (`isHeldBack`).
    public static let notRunPrefix = "not run: "

    /// A command that was held back (a `failed` reason that starts with "not run"): it did
    /// not run, or not in full, because of where the turn was, not because it failed.
    public var isHeldBack: Bool {
        if case .failed(let r) = outcome { r.hasPrefix("not run") } else { false }
    }

    /// The outcome in words: `ok`, `stale`, `failed: reason`, and for a held-back command
    /// `not run: ...` (no "failed"). The model's receipt and the audit log both use it.
    public var outcomeText: String {
        if isHeldBack, case .failed(let r) = outcome { return r }
        return outcome.summary
    }

    /// The model-facing one-liner: `#4 ok`, `#5 stale`, `#6 failed: reason`, and for a
    /// held-back command `#7 not run: ...` (no "failed"). A `note` follows the outcome:
    /// `#4 ok: clicked "6" (e13, not e16)`.
    public var modelText: String { "#\(seq) \(outcomeText)" + (note.map { ": \($0)" } ?? "") }
}

/// Out-of-band facts the agent tells the model at the start of a turn.
public enum TurnNote: Hashable, Sendable {
    /// The user took over the mouse or keyboard; remaining commands were dropped.
    case userInterrupted(UserInterrupt.Kind)
    /// The user answered an `ask`.
    case userAnswered(String)
    /// The user approved or declined a `confirm`.
    case confirmation(approved: Bool)
    /// Lines the parser could not use (so the model can correct itself).
    case parseIssues([ParseIssue])
    /// In a session that stays open after `done`: the earlier request is finished and the
    /// turn's user text is the user's next request.
    case nextRequest
    /// Anything else, as plain text.
    case text(String)
}

/// One turn's input. Providers render it into their own message format.
public struct TurnInput: Hashable, Sendable {
    /// New text from the user (typed or transcribed), if any.
    public var userText: String?
    /// Frames for this turn, oldest first. Commands should bind to the last one.
    public var frames: [SentFrame]
    /// Receipts for commands executed since the previous turn.
    public var receipts: [Receipt]
    public var notes: [TurnNote]
    /// Where typing and key presses go now, as one plain phrase read at the turn's frame,
    /// for example `Claude, text area "Prompt"`. Nil: not known.
    public var focus: String?
    /// The element list for the current (last) picture, as `ElementListText` renders it.
    /// Sent right after that picture; an earlier turn shows `(Elements list no longer
    /// shown.)` in its place, because its ids no longer apply. Nil or empty: none.
    public var elements: String?

    public init(userText: String? = nil, frames: [SentFrame] = [], receipts: [Receipt] = [], notes: [TurnNote] = [],
                focus: String? = nil, elements: String? = nil) {
        self.userText = userText
        self.frames = frames
        self.receipts = receipts
        self.notes = notes
        self.focus = focus
        self.elements = elements
    }
}

/// Raw PCM audio.
public struct AudioChunk: Hashable, Sendable {
    public enum SampleFormat: String, Hashable, Sendable { case int16, float32 }
    public var pcm: Data
    public var sampleRate: Double
    public var channels: Int
    public var format: SampleFormat

    public init(pcm: Data, sampleRate: Double, channels: Int = 1, format: SampleFormat = .int16) {
        self.pcm = pcm
        self.sampleRate = sampleRate
        self.channels = channels
        self.format = format
    }
}

/// Token accounting for one turn.
public struct TokenUsage: Hashable, Sendable {
    /// Input tokens as the provider reports them (Anthropic: tokens after the last
    /// cache breakpoint; OpenAI: all input tokens, cached ones included).
    public var inputTokens: Int
    public var outputTokens: Int
    /// Input tokens read from the prompt cache.
    public var cachedInputTokens: Int
    /// Input tokens written to the prompt cache (0 when the provider does not say).
    public var cacheWriteInputTokens: Int
    /// Copies of the request sent for this turn: 1, or 2 to 3 when the first was slow to
    /// answer and identical copies went out (hedged requests; the token counts are the
    /// winner's). A resend after an error answer is not counted.
    public var requestsSent: Int
    public init(inputTokens: Int = 0, outputTokens: Int = 0, cachedInputTokens: Int = 0, cacheWriteInputTokens: Int = 0, requestsSent: Int = 1) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens
        self.requestsSent = requestsSent
    }
}

/// Why a turn ended.
public enum StopReason: String, Hashable, Sendable {
    case completed, interrupted, maxTokens, error
}

/// A provider failure, safe to show the user (never contains the key).
public struct ModelError: Error, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case auth, rateLimited, network, invalidRequest, provider, cancelled
    }
    public var kind: Kind
    public var message: String
    /// True if retrying the same request may succeed.
    public var retryable: Bool
    /// The server's `retry-after`, in seconds, when it gave one.
    public var retryAfter: Double?

    public init(kind: Kind, message: String, retryable: Bool = false, retryAfter: Double? = nil) {
        self.kind = kind
        self.message = message
        self.retryable = retryable
        self.retryAfter = retryAfter
    }
}

/// Events from a model session.
public enum ModelEvent: Hashable, Sendable {
    /// Text not meant for the parser (reasoning summary, transcript of speech). Show only.
    case textDelta(String)
    /// Model output for the action channel. Feed it to `ActionStreamParser` unchanged,
    /// prose included: the parser picks out command lines.
    case actionText(String)
    /// Synthesized speech to play.
    case speech(AudioChunk)
    /// The turn ended. Always sent once per `send`, also after `interrupt()` or an error.
    case turnFinished(TokenUsage, StopReason)
    case error(ModelError)
    /// The request failed before its stream opened (`error`, e.g. HTTP 429) and is sent
    /// again after `afterSeconds`. No output; the turn is still open. The agent does not
    /// count the backoff as waiting for a reply.
    case retrying(ModelError, afterSeconds: Double)
}

/// Brain: one conversation with one model, implemented by every provider.
///
/// Lifecycle: `start` once, then any number of `send` calls (one turn at a time:
/// wait for `.turnFinished` before the next `send`), then `close`.
public protocol ModelSession: AnyObject, Sendable {
    var capabilities: ProviderCapabilities { get }

    /// All events for the session's lifetime. Single consumer; finishes after `close()`.
    var events: AsyncStream<ModelEvent> { get }

    /// Opens the session (resolves the key from the Keychain, connects if live).
    func start(_ config: SessionConfig) async throws

    /// Starts a turn. Returns once the request is sent; output arrives on `events`.
    func send(_ input: TurnInput) async throws

    /// Stops the current turn as fast as possible. The provider still emits
    /// `.turnFinished(_, .interrupted)`.
    func interrupt() async

    /// Ends the session and finishes `events`.
    func close() async
}

/// A session that can take back its newest turn, so the agent may send a request before the
/// user has finished speaking and withdraw it when the words change (docs/agent-loop.md,
/// "Starting while the user talks"). Every HTTP session conforms; a session that does not gets
/// no early request.
public protocol TurnRetracting: ModelSession {
    /// Takes back the turn of the newest `send`. If that turn is still open it ends as fast as
    /// possible, as `interrupt()` does (`.turnFinished(_, .interrupted)` still comes once), and
    /// every copy of its request is cancelled, so nothing of it arrives later. Open or finished,
    /// the turn is forgotten: the next request carries the history exactly as it was before that
    /// `send`. Nothing happens when no turn was sent since the last retraction (or ever), so a
    /// second call does nothing. Tokens the provider already reported stay counted.
    func retractTurn() async

    /// False for a wrapper around a session that cannot take a turn back: its `retractTurn`
    /// does nothing, so nothing may be sent early on it. True unless a session says otherwise.
    var canRetract: Bool { get }
}

extension TurnRetracting {
    public var canRetract: Bool { true }
}

/// A session that also takes continuous input (realtime providers, Phase 5).
public protocol LiveModelSession: ModelSession {
    /// Pushes a frame outside a turn, at most `capabilities.liveVideo.maxFps`.
    func pushFrame(_ frame: SentFrame) async
    /// Pushes microphone audio.
    func pushAudio(_ pcm: AudioChunk) async
}
