import Foundation
import SecondHandCore
import SecondHandProtocol

/// The real `VoiceSource`: the microphone, the on-device transcriber (macOS 26) and an
/// `UtteranceTracker`, which turns recognizer results and the voice-activity detector's
/// updates into utterance events on its own timers, and says when to ask the recognizer
/// for its final text. On macOS 15 it reports `.needsNewerSystem` and never turns the
/// microphone on.
///
/// Audio and transcripts stay on the Mac. Nothing here logs or stores them; raw audio
/// leaves only as `.audio` events while `rawAudio` is on.
public actor LiveVoiceSource: VoiceSource {
    public struct Configuration: Hashable, Sendable {
        /// The language to recognize (the closest supported one is used).
        public var locale: Locale
        public var tracker: UtteranceTracker.Settings
        /// Sample rate of `.audio` chunks.
        public var rawAudioSampleRate: Double

        public init(locale: Locale = .current, tracker: UtteranceTracker.Settings = .init(), rawAudioSampleRate: Double = 16_000) {
            self.locale = locale
            self.tracker = tracker
            self.rawAudioSampleRate = rawAudioSampleRate
        }
    }

    public nonisolated let events: AsyncStream<VoiceEvent>
    private nonisolated let continuation: AsyncStream<VoiceEvent>.Continuation
    private let backend: any ListeningBackend
    public private(set) var configuration: Configuration
    private var tracker: UtteranceTracker
    public private(set) var isListening = false
    private var rawAudio = false
    /// Bumped by every start and stop, so a start still in progress gives up.
    private var generation = 0
    /// The listening session whose results count (until its stop has flushed them).
    private var session: Int?
    private var reader: Task<Void, Never>?
    private var activityReader: Task<Void, Never>?
    private var activityInput: AsyncStream<VoiceActivity>.Continuation?
    private var timer: Task<Void, Never>?
    /// The deadline `timer` waits for.
    private var scheduled: MonotonicInstant?
    private let log = Log.logger("voice")

    public init(configuration: Configuration = Configuration()) {
        self.init(configuration: configuration, backend: SystemListeningBackend())
    }

    init(configuration: Configuration, backend: any ListeningBackend) {
        self.configuration = configuration
        self.backend = backend
        tracker = UtteranceTracker(settings: configuration.tracker)
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1024))
    }

    /// Changes the pauses that make a stable draft and end an utterance.
    public func setTrackerSettings(_ settings: UtteranceTracker.Settings) {
        configuration.tracker = settings
        tracker.settings = settings
        if isListening { trackerChanged() } // the utterance in progress runs on the new timers
    }

    // MARK: - VoiceSource

    public func checkAvailability() async -> VoiceAvailability {
        await backend.availability(locale: configuration.locale)
    }

    public func startListening(rawAudio: Bool) async {
        self.rawAudio = rawAudio
        if isListening {
            backend.setRawAudio(rawAudio)
            return
        }
        generation += 1
        let start = generation
        var availability = await backend.availability(locale: configuration.locale)
        switch availability {
        case .needsNewerSystem, .unsupportedLocale, .unavailable:
            emit(.availability(availability))
            return
        default:
            break
        }
        guard await backend.requestMicrophone() else {
            emit(.availability(.microphoneDenied))
            return
        }
        guard start == generation else { return } // stopped while asking
        if availability != .ready {
            emit(.availability(.preparing(progress: nil)))
            let events = continuation
            do {
                availability = try await backend.installModel(locale: configuration.locale) { p in
                    events.yield(.availability(.preparing(progress: p)))
                }
            } catch {
                availability = .unavailable("The speech model could not be downloaded")
            }
            guard availability == .ready else {
                emit(.availability(availability))
                return
            }
            guard start == generation else { return }
        }
        emit(.availability(.ready))
        tracker = UtteranceTracker(settings: configuration.tracker)
        let events = continuation
        let (activity, activityInput) = AsyncStream<VoiceActivity>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let sink = AudioSink(level: { events.yield(.level($0)) }, chunk: { events.yield(.audio($0)) },
                             activity: { activityInput.yield($0) })
        let results: AsyncThrowingStream<TranscriptResult, any Error>
        do {
            results = try await backend.start(locale: configuration.locale, rawAudio: self.rawAudio,
                                              rawSampleRate: configuration.rawAudioSampleRate, sink: sink)
        } catch {
            activityInput.finish()
            emit(.error((error as? MicrophoneError)?.description ?? "The microphone could not start"))
            return
        }
        guard start == generation else {
            activityInput.finish()
            await backend.stop()
            return
        }
        self.activityInput = activityInput
        activityReader = Task { [weak self] in
            for await a in activity { await self?.heard(a, generation: start) }
        }
        isListening = true
        session = start
        log.info("Listening")
        emit(.listening(true))
        reader = Task { [weak self] in
            do {
                for try await r in results { await self?.received(r, generation: start) }
            } catch {
                await self?.recognitionFailed(generation: start)
            }
        }
    }

    public func setRawAudio(_ on: Bool) async {
        rawAudio = on
        if isListening { backend.setRawAudio(on) }
    }

    public func stopListening() async {
        generation += 1 // a start still in progress gives up
        guard isListening else { return }
        isListening = false
        timer?.cancel()
        timer = nil
        scheduled = nil
        activityInput?.finish()
        activityInput = nil
        activityReader?.cancel()
        activityReader = nil
        await backend.stop() // finalizes: the last results arrive before the stream ends
        if let reader, await !finished(reader, withinMs: 2500) { reader.cancel() }
        reader = nil
        session = nil
        emit(tracker.flush())
        tracker = UtteranceTracker(settings: configuration.tracker)
        log.info("Stopped listening")
        emit(.listening(false))
    }

    public func close() async {
        await stopListening()
        continuation.finish()
    }

    // MARK: - Results and timers

    private func received(_ result: TranscriptResult, generation g: Int) {
        guard g == session else { return }
        emit(tracker.receive(result, at: .now()))
        trackerChanged()
    }

    private func heard(_ activity: VoiceActivity, generation g: Int) {
        guard g == session, isListening else { return }
        emit(tracker.receive(activity, at: .now()))
        trackerChanged()
    }

    private func tick(generation g: Int) {
        guard g == session, isListening else { return }
        timer = nil
        scheduled = nil
        emit(tracker.advance(to: .now()))
        trackerChanged()
    }

    /// After the tracker saw something: ask for the final text if it wants it, and run its timers.
    private func trackerChanged() {
        if tracker.takeFinalizeRequest(), isListening {
            let backend = self.backend
            Task { await backend.finalize() }
        }
        reschedule()
    }

    private func reschedule() {
        let deadline = isListening ? tracker.nextDeadline : nil
        if deadline == scheduled, deadline == nil || timer != nil { return }
        timer?.cancel()
        timer = nil
        scheduled = deadline
        guard let deadline else { return }
        let now = MonotonicInstant.now().nanoseconds
        let wait = deadline.nanoseconds > now ? deadline.nanoseconds - now : 0
        let g = session
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            if Task.isCancelled { return }
            if let g { await self?.tick(generation: g) }
        }
    }

    private func recognitionFailed(generation g: Int) async {
        guard g == session, isListening else { return }
        log.error("Speech recognition stopped with an error")
        emit(.error("Speech recognition stopped"))
        await stopListening()
    }

    private func emit(_ e: VoiceEvent) { continuation.yield(e) }
    private func emit(_ es: [VoiceEvent]) { for e in es { continuation.yield(e) } }
}
