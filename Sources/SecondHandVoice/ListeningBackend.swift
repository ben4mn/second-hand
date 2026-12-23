import AVFAudio
import AVFoundation
import Foundation
import SecondHandProtocol
import Synchronization

/// Where microphone side products go: the meter level, raw PCM chunks and the
/// voice-activity detector's updates.
struct AudioSink: Sendable {
    var level: @Sendable (Double) -> Void
    var chunk: @Sendable (AudioChunk) -> Void
    var activity: @Sendable (VoiceActivity) -> Void = { _ in }
}

/// What `LiveVoiceSource` listens through: the microphone plus the on-device
/// transcriber on the real system, a fake in tests.
protocol ListeningBackend: Sendable {
    /// Speech availability for `locale`, without downloading or turning anything on.
    func availability(locale: Locale) async -> VoiceAvailability
    /// Downloads the speech model; `progress` gets 0...1.
    func installModel(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> VoiceAvailability
    /// Asks for microphone access if it was never asked. False if denied.
    func requestMicrophone() async -> Bool
    /// Turns the microphone on and starts recognizing. Results end after `stop`.
    func start(locale: Locale, rawAudio: Bool, rawSampleRate: Double, sink: AudioSink) async throws -> AsyncThrowingStream<TranscriptResult, any Error>
    func setRawAudio(_ on: Bool)
    /// Asks the recognizer for the final text of what it has heard so far, at once, and
    /// keeps listening.
    func finalize() async
    /// Turns the microphone off and finalizes what was heard; the results stream ends.
    func stop() async
}

extension ListeningBackend {
    func finalize() async {}
}

/// The real backend. On macOS 15 it reports `.needsNewerSystem` and never starts.
final class SystemListeningBackend: ListeningBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var microphone: MicrophoneCapture?
    /// A `LiveTranscription` (typed loosely so this class needs no availability annotation).
    private var transcription: AnyObject?

    init() {}

    func availability(locale: Locale) async -> VoiceAvailability {
        guard #available(macOS 26.0, *) else { return .needsNewerSystem }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted: return .microphoneDenied
        default: break
        }
        return await OnDeviceTranscriber.availability(locale: locale)
    }

    func installModel(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> VoiceAvailability {
        guard #available(macOS 26.0, *) else { return .needsNewerSystem }
        return try await OnDeviceTranscriber.installAssets(locale: locale, progress: progress)
    }

    func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start(locale: Locale, rawAudio: Bool, rawSampleRate: Double, sink: AudioSink) async throws -> AsyncThrowingStream<TranscriptResult, any Error> {
        guard #available(macOS 26.0, *) else { throw MicrophoneError.couldNotStart }
        await stop()
        let live = try await OnDeviceTranscriber.startLive(locale: locale)
        let mic = MicrophoneCapture(rawSampleRate: rawSampleRate)
        mic.rawAudio = rawAudio
        do {
            try mic.start(analyzerFormat: live.format,
                          handlers: .init(buffer: { live.feed($0) }, level: sink.level, chunk: sink.chunk, activity: sink.activity))
        } catch {
            await live.cancel()
            throw error
        }
        lock.withLock {
            microphone = mic
            transcription = live
        }
        return live.results
    }

    func setRawAudio(_ on: Bool) {
        lock.withLock { microphone }?.rawAudio = on
    }

    func finalize() async {
        if #available(macOS 26.0, *), let live = lock.withLock({ transcription }) as? LiveTranscription {
            await live.finalize()
        }
    }

    func stop() async {
        let (mic, live) = lock.withLock { () -> (MicrophoneCapture?, AnyObject?) in
            defer { microphone = nil; transcription = nil }
            return (microphone, transcription)
        }
        mic?.stop()
        if #available(macOS 26.0, *), let live = live as? LiveTranscription {
            // Finalizing normally takes a fraction of a second; never wait for more than 2 s.
            let finishing = Task { await live.finish() }
            if await !finished(finishing, withinMs: 2000) { await live.cancel() }
        }
    }
}

/// True if `task` finished within `ms`.
func finished(_ task: Task<Void, Never>, withinMs ms: Int) async -> Bool {
    let race = OnceFlag()
    return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        Task {
            await task.value
            if race.claim() { c.resume(returning: true) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            if race.claim() { c.resume(returning: false) }
        }
    }
}

/// Claimed once.
final class OnceFlag: Sendable {
    private let claimed = Mutex(false)
    var isClaimed: Bool { claimed.withLock { $0 } }
    func claim() -> Bool {
        claimed.withLock { c in
            defer { c = true }
            return !c
        }
    }
}
