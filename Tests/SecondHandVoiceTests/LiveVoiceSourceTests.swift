import Foundation
import SecondHandCore
import SecondHandProtocol
import Synchronization
import Testing
@testable import SecondHandVoice

// LiveVoiceSource with a fake backend: no microphone, no speech model, any macOS.
// Tracker timings are short and the tests wait for events, never for wall-clock times.

final class FakeBackend: ListeningBackend, @unchecked Sendable {
    private struct State {
        var availability: VoiceAvailability = .ready
        var microphoneAllowed = true
        var installProgress: [Double] = []
        var installResult: VoiceAvailability = .ready
        var starts: [(rawAudio: Bool, rate: Double)] = []
        var stops = 0
        var rawAudio = false
        var results: AsyncThrowingStream<TranscriptResult, any Error>.Continuation?
        var sink: AudioSink?
        var finalizes = 0
        /// What the recognizer says when it is asked to finalize.
        var finalText: TranscriptResult?
        /// A finalize waits here until `releaseFinalize()` (nil: it answers at once).
        var holdFinalize = false
        var heldFinalize: CheckedContinuation<Void, Never>?
        var finalizeStarted = false
    }
    private let state = Mutex(State())

    init(availability: VoiceAvailability = .ready, microphoneAllowed: Bool = true) {
        state.withLock {
            $0.availability = availability
            $0.microphoneAllowed = microphoneAllowed
        }
    }

    func setInstall(progress: [Double], result: VoiceAvailability) {
        state.withLock {
            $0.installProgress = progress
            $0.installResult = result
        }
    }

    var starts: Int { state.withLock { $0.starts.count } }
    var stops: Int { state.withLock { $0.stops } }
    var rawAudio: Bool { state.withLock { $0.rawAudio } }
    var lastStart: (rawAudio: Bool, rate: Double)? { state.withLock { $0.starts.last } }

    /// The recognizer heard something.
    func hear(_ text: String, final: Bool = false, _ start: Double = 0, _ end: Double = 1) {
        _ = state.withLock { $0.results }?.yield(TranscriptResult(text: text, isFinal: final, start: start, end: end))
    }

    /// The voice-activity detector's view of the audio.
    func audio(_ through: Double, speechEnd: Double?) {
        state.withLock { $0.sink }?.activity(VoiceActivity(through: through, speechEnd: speechEnd))
    }

    /// The recognizer's final result when it is asked to finalize.
    func onFinalize(_ r: TranscriptResult) { state.withLock { $0.finalText = r } }
    var finalizes: Int { state.withLock { $0.finalizes } }

    func level(_ v: Double) { state.withLock { $0.sink }?.level(v) }
    func chunk(_ c: AudioChunk) { state.withLock { $0.sink }?.chunk(c) }

    // ListeningBackend

    func availability(locale: Locale) async -> VoiceAvailability { state.withLock { $0.availability } }

    func installModel(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> VoiceAvailability {
        let (steps, result) = state.withLock { ($0.installProgress, $0.installResult) }
        for p in steps { progress(p) }
        state.withLock { $0.availability = result }
        return result
    }

    func requestMicrophone() async -> Bool { state.withLock { $0.microphoneAllowed } }

    func start(locale: Locale, rawAudio: Bool, rawSampleRate: Double, sink: AudioSink) async throws -> AsyncThrowingStream<TranscriptResult, any Error> {
        let (stream, cont) = AsyncThrowingStream<TranscriptResult, any Error>.makeStream()
        state.withLock {
            $0.starts.append((rawAudio, rawSampleRate))
            $0.rawAudio = rawAudio
            $0.results = cont
            $0.sink = sink
        }
        return stream
    }

    func setRawAudio(_ on: Bool) { state.withLock { $0.rawAudio = on } }

    func finalize() async {
        let (cont, final, hold) = state.withLock { s -> (AsyncThrowingStream<TranscriptResult, any Error>.Continuation?, TranscriptResult?, Bool) in
            s.finalizes += 1
            s.finalizeStarted = true
            return (s.results, s.finalText, s.holdFinalize)
        }
        if hold { await withCheckedContinuation { c in state.withLock { $0.heldFinalize = c } } }
        if let final { cont?.yield(final) }
    }

    /// Makes the next finalize wait for `releaseFinalize()`.
    func holdNextFinalize() { state.withLock { $0.holdFinalize = true } }
    var finalizeStarted: Bool { state.withLock { $0.finalizeStarted } }
    var finalizeHeld: Bool { state.withLock { $0.heldFinalize != nil } }
    func releaseFinalize() {
        let c = state.withLock { s -> CheckedContinuation<Void, Never>? in
            defer { s.heldFinalize = nil; s.holdFinalize = false }
            return s.heldFinalize
        }
        c?.resume()
    }

    func stop() async {
        let cont = state.withLock { s -> AsyncThrowingStream<TranscriptResult, any Error>.Continuation? in
            s.stops += 1
            defer { s.results = nil; s.sink = nil }
            return s.results
        }
        cont?.finish()
    }
}

/// Collects a source's events and waits for one, event-driven.
actor VoiceEvents {
    private(set) var all: [VoiceEvent] = []
    private var waiters: [(match: @Sendable (VoiceEvent) -> Bool, cont: CheckedContinuation<Void, Never>)] = []

    init(_ source: LiveVoiceSource) {
        let stream = source.events
        Task { for await e in stream { await self.add(e) } }
    }

    private func add(_ e: VoiceEvent) {
        all.append(e)
        let ready = waiters.filter { $0.match(e) }
        waiters.removeAll { $0.match(e) }
        for w in ready { w.cont.resume() }
    }

    func wait(for match: @escaping @Sendable (VoiceEvent) -> Bool) async {
        if all.contains(where: match) { return }
        await withCheckedContinuation { waiters.append((match, $0)) }
    }
}

private let quick = LiveVoiceSource.Configuration(locale: Locale(identifier: "en-US"),
                                                  tracker: .init(stableMs: 10, endSilenceMs: 40, finalGraceMs: 10, resultGapMs: 20, stableGraceMs: 5),
                                                  rawAudioSampleRate: 16_000)

private func isEnded(_ e: VoiceEvent) -> Bool { if case .utteranceEnded = e { true } else { false } }

@Test(.timeLimit(.minutes(1)))
func heardWordsBecomeAnUtterance() async {
    let backend = FakeBackend()
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .listening(true) }
    backend.hear("open", 0, 0.3)
    backend.hear("open the notes", 0, 0.6)
    backend.hear("open the notes", 0, 0.62) // a 20 ms pause in the audio: stable
    await events.wait(for: isEnded)
    let all = await events.all
    #expect(all.prefix(2) == [.availability(.ready), .listening(true)])
    #expect(all.contains(.speechStarted))
    #expect(all.contains(.draft(VoiceDraft(finalized: "", volatile: "open the notes"))))
    #expect(all.contains(.stableDraft("open the notes")))
    #expect(all.last == .utteranceEnded(Utterance(text: "open the notes")))
    #expect(backend.lastStart?.rawAudio == false)
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func theAudioPauseAsksForTheFinalTextAndEndsTheUtterance() async throws {
    var config = quick
    config.tracker = .init(endSilenceMs: 300, resultGapMs: 60_000) // only the audio pause can end it
    let backend = FakeBackend()
    backend.onFinalize(TranscriptResult(text: "Open the notes.", isFinal: true, start: 0, end: 1.1))
    let source = LiveVoiceSource(configuration: config, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .listening(true) }
    backend.audio(1.0, speechEnd: 1.0)
    backend.hear("open notes", 0, 0.9)
    await events.wait { $0 == .speechStarted }
    backend.audio(1.1, speechEnd: 1.0) // 100 ms of silence
    backend.audio(1.3, speechEnd: 1.0) // 300 ms: the pause is over, the source asks for the final text
    await events.wait(for: isEnded)
    #expect(backend.finalizes == 1)
    let u = await events.all.lazy.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }.first
    #expect(u == Utterance(text: "Open the notes."))
    #expect(u?.endedBy == .audioPause)
    #expect(u?.silenceMs == 300)
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func aMissingSpeechModelDownloadsFirst() async {
    let backend = FakeBackend(availability: .needsDownload)
    backend.setInstall(progress: [0.25, 1], result: .ready)
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .listening(true) }
    let all = await events.all
    #expect(all == [.availability(.preparing(progress: nil)), .availability(.preparing(progress: 0.25)), .availability(.preparing(progress: 1)),
                    .availability(.ready), .listening(true)])
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func aFailedDownloadNeverStartsTheMicrophone() async {
    let backend = FakeBackend(availability: .needsDownload)
    backend.setInstall(progress: [], result: .unavailable("offline"))
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .availability(.unavailable("offline")) }
    #expect(backend.starts == 0)
    await source.close()
}

@Test(arguments: [VoiceAvailability.needsNewerSystem, .unsupportedLocale("xx-XX"), .unavailable("no input device")])
func unavailableVoiceSaysWhyAndNeverListens(availability: VoiceAvailability) async {
    let backend = FakeBackend(availability: availability)
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    let events = VoiceEvents(source)
    #expect(await source.checkAvailability() == availability)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .availability(availability) }
    #expect(backend.starts == 0)
    #expect(await !events.all.contains(.listening(true)))
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func aDeniedMicrophoneNeverListens() async {
    let backend = FakeBackend(microphoneAllowed: false)
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .availability(.microphoneDenied) }
    #expect(backend.starts == 0)
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func stoppingEndsTheUtteranceInProgress() async {
    var config = quick
    config.tracker = .init(stableMs: 60_000, endSilenceMs: 60_000, resultGapMs: 60_000) // only the stop can end it
    let backend = FakeBackend()
    let source = LiveVoiceSource(configuration: config, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .listening(true) }
    backend.hear("open mail", 0, 0.5)
    await events.wait { $0 == .speechStarted }
    await source.stopListening()
    await events.wait { $0 == .listening(false) }
    let all = await events.all
    let end = all.firstIndex(of: .utteranceEnded(Utterance(text: "open mail")))
    let off = all.firstIndex(of: .listening(false))
    #expect(end != nil && off != nil && end! < off!, "the utterance ends before the microphone reports off")
    #expect(backend.stops == 1)
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func rawAudioFlowsOnlyWhenAsked() async {
    let backend = FakeBackend()
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: true)
    await events.wait { $0 == .listening(true) }
    #expect(backend.lastStart?.rawAudio == true)
    #expect(backend.lastStart?.rate == 16_000)
    let chunk = AudioChunk(pcm: Data([0, 1, 2, 3]), sampleRate: 16_000)
    backend.chunk(chunk)
    backend.level(0.5)
    await events.wait { $0 == .audio(chunk) }
    await events.wait { $0 == .level(0.5) }
    await source.setRawAudio(false)
    #expect(!backend.rawAudio)
    await source.startListening(rawAudio: true) // already listening: only turns raw audio back on
    #expect(backend.rawAudio)
    #expect(backend.starts == 1)
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func trackerSettingsApplyToTheNextUtterance() async {
    let backend = FakeBackend()
    let source = LiveVoiceSource(configuration: quick, backend: backend)
    await source.setTrackerSettings(.init(stableMs: 5, endSilenceMs: 1234, resultGapMs: 7))
    #expect(await source.configuration.tracker.endSilenceMs == 1234)
    await source.close()
}

@Test func systemBackendNeedsMacOS26() async {
    if #unavailable(macOS 26.0) {
        #expect(await SystemListeningBackend().availability(locale: Locale(identifier: "en-US")) == .needsNewerSystem)
    }
}

@Test(.timeLimit(.minutes(1)))
func aFinalizeThatRacesStopListeningEndsTheUtteranceOnce() async throws {
    var config = quick
    config.tracker = .init(endSilenceMs: 300, resultGapMs: 60_000)
    let backend = FakeBackend()
    backend.onFinalize(TranscriptResult(text: "Open the notes.", isFinal: true, start: 0, end: 1.3))
    backend.holdNextFinalize()
    let source = LiveVoiceSource(configuration: config, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .listening(true) }
    backend.audio(1.0, speechEnd: 1.0)
    backend.hear("open notes", 0, 0.9)
    await events.wait { $0 == .speechStarted }
    backend.audio(1.3, speechEnd: 1.0) // the pause: the source asks for the final text, which hangs
    while !backend.finalizeHeld { await Task.yield() }
    await source.stopListening()
    backend.releaseFinalize() // its final comes after the stream ended
    await events.wait { $0 == .listening(false) }
    for _ in 0..<20 { await Task.yield() } // a late event would arrive now
    let all = await events.all
    let ends = all.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }
    #expect(ends.count == 1)
    #expect(ends.first?.text == "open notes")
    #expect(ends.first?.endedBy == .stopped)
    #expect(all.last == .listening(false), "nothing after the microphone is off")
    #expect(backend.finalizes == 1)
    await source.close()
}

@Test(.timeLimit(.minutes(1)))
func newTrackerSettingsMidUtteranceApplyToItsTimers() async throws {
    var config = quick
    config.tracker = .init(endSilenceMs: 60_000, resultGapMs: 60_000) // nothing would end it
    let backend = FakeBackend()
    let source = LiveVoiceSource(configuration: config, backend: backend)
    let events = VoiceEvents(source)
    await source.startListening(rawAudio: false)
    await events.wait { $0 == .listening(true) }
    backend.hear("open notes", 0, 0.5)
    await events.wait { $0 == .speechStarted }
    // A shorter backstop now: the utterance in progress ends on it, with no new result.
    await source.setTrackerSettings(.init(endSilenceMs: 20, resultGapMs: 20))
    await events.wait(for: isEnded)
    let u = await events.all.lazy.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }.first
    #expect(u?.text == "open notes")
    #expect(u?.endedBy == .backstop)
    await source.close()
}
