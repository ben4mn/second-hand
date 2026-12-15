import SecondHandCore
import SecondHandProtocol

/// A `VoiceSource` for tests: no microphone, no speech model. Tests emit the events a
/// real source would (`emit`, `say`) and read back what was asked of it.
public actor FakeVoiceSource: VoiceSource {
    public nonisolated let events: AsyncStream<VoiceEvent>
    private let continuation: AsyncStream<VoiceEvent>.Continuation
    public var availability: VoiceAvailability
    public private(set) var isListening = false
    public private(set) var rawAudio = false
    public private(set) var startCount = 0
    public private(set) var stopCount = 0
    /// Events delivered so far, all kinds.
    public private(set) var emittedCount = 0

    public init(availability: VoiceAvailability = .ready) {
        self.availability = availability
        (events, continuation) = AsyncStream.makeStream()
    }

    public func setAvailability(_ a: VoiceAvailability) { availability = a }

    /// Delivers one event as a real source would.
    public func emit(_ event: VoiceEvent) {
        emittedCount += 1
        continuation.yield(event)
    }

    /// The user says `text`: speech starts, the draft, then the end of the utterance.
    public func say(_ text: String, isStopCommand: Bool = false) {
        emit(.speechStarted)
        emit(.draft(VoiceDraft(finalized: text)))
        emit(.utteranceEnded(Utterance(text: text, isStopCommand: isStopCommand)))
    }

    // MARK: VoiceSource

    public func checkAvailability() -> VoiceAvailability { availability }

    public func startListening(rawAudio: Bool) {
        self.rawAudio = rawAudio
        guard availability.canListen else {
            emit(.availability(availability))
            return
        }
        guard !isListening else { return }
        isListening = true
        startCount += 1
        emit(.listening(true))
    }

    public func setRawAudio(_ on: Bool) { rawAudio = on }

    public func stopListening() {
        guard isListening else { return }
        isListening = false
        stopCount += 1
        emit(.listening(false))
    }

    public func close() {
        stopListening()
        continuation.finish()
    }
}
