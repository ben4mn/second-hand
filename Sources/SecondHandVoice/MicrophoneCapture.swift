import AVFAudio
import Foundation
import SecondHandProtocol
import Synchronization

/// The microphone through `AVAudioEngine`: an input tap whose buffers go through
/// `AudioInputPath` (the level for the meter, the voice-activity detector, the buffer
/// converted to the transcriber's format and, while `rawAudio` is on, 16-bit mono chunks
/// for live model sessions). Nothing is stored or logged.
final class MicrophoneCapture: Sendable {
    typealias Handlers = AudioInputPath.Handlers

    private let engine = EngineBox()
    private let raw = SharedFlag()
    let rawSampleRate: Double

    init(rawSampleRate: Double) {
        self.rawSampleRate = rawSampleRate
    }

    var rawAudio: Bool {
        get { raw.value }
        set { raw.value = newValue }
    }

    /// Installs the tap and starts the engine. Throws if there is no input device.
    func start(analyzerFormat: AVAudioFormat, handlers: Handlers) throws {
        try engine.withEngine { engine in
            let input = engine.inputNode
            let hardware = input.outputFormat(forBus: 0)
            guard hardware.sampleRate > 0, hardware.channelCount > 0 else { throw MicrophoneError.noInputDevice }
            let raw = self.raw
            let path = try AudioInputPath(input: hardware, analyzer: analyzerFormat, rawSampleRate: rawSampleRate,
                                          rawAudio: { raw.value }, handlers: handlers)
            input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { @Sendable buffer, _ in path.process(buffer) }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                throw MicrophoneError.couldNotStart
            }
        }
    }

    /// Removes the tap and stops the engine. Safe to call more than once.
    func stop() {
        engine.withEngine { engine in
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }
}

enum MicrophoneError: Error, Hashable, Sendable, CustomStringConvertible {
    case noInputDevice
    case couldNotStart

    var description: String {
        switch self {
        case .noInputDevice: "No microphone is connected"
        case .couldNotStart: "The microphone could not start"
        }
    }
}

/// `AVAudioEngine` is not Sendable; every use goes through this lock.
private final class EngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()

    func withEngine<T>(_ body: (AVAudioEngine) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(engine)
    }
}

/// What the microphone tap does with each buffer, in order: the level for the meter (15 a
/// second), the buffer converted to the analyzer's format, the voice-activity detector
/// (`VoiceActivity` updates: the first one of each stretch of speech, one every 200 ms while
/// it goes on, then one per buffer of silence, for up to 10 s), and while raw audio is on a
/// 16-bit mono chunk. Used from
/// one thread at a time (the audio thread); a file replayed in place of the microphone goes
/// through the same path. Nothing is stored.
final class AudioInputPath: @unchecked Sendable {
    struct Handlers: Sendable {
        /// A buffer in the transcriber's format.
        var buffer: @Sendable (AVAudioPCMBuffer) -> Void
        var level: @Sendable (Double) -> Void
        var chunk: @Sendable (AudioChunk) -> Void
        /// Speech or silence in the audio, on the audio clock.
        var activity: @Sendable (VoiceActivity) -> Void = { _ in }
    }

    private let toAnalyzer: AudioConverter
    private let toRaw: AudioConverter
    private let rawAudio: @Sendable () -> Bool
    private let rawSampleRate: Double
    private let handlers: Handlers
    private let meter = Throttle(seconds: 1.0 / 15)
    private var detector = VoiceActivityDetector()
    private var lastSent: VoiceActivity?

    init(input: AVAudioFormat, analyzer: AVAudioFormat, rawSampleRate: Double, rawAudio: @escaping @Sendable () -> Bool,
         handlers: Handlers) throws(MicrophoneError) {
        guard let rawFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rawSampleRate, channels: 1, interleaved: false) else {
            throw MicrophoneError.noInputDevice
        }
        toAnalyzer = AudioConverter(from: input, to: analyzer)
        toRaw = AudioConverter(from: input, to: rawFormat)
        self.rawAudio = rawAudio
        self.rawSampleRate = rawSampleRate
        self.handlers = handlers
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let samples = buffer.floatChannelData.map { UnsafeBufferPointer(start: $0[0], count: Int(buffer.frameLength)) }
        if let samples, meter.due() { handlers.level(AudioLevel.level(rms: AudioLevel.rms(samples))) }
        // Fed before the detector reports, so a finalize it leads to covers this buffer.
        if let converted = toAnalyzer.convert(buffer) { handlers.buffer(converted) }
        if let samples { report(detector.process(samples, sampleRate: buffer.format.sampleRate)) }
        if rawAudio(), let mono = toRaw.convert(buffer), let ch = mono.floatChannelData {
            handlers.chunk(PCM.chunk(UnsafeBufferPointer(start: ch[0], count: Int(mono.frameLength)), sampleRate: rawSampleRate))
        }
    }

    /// Sends the first update of each stretch of speech, one every 200 ms of audio while it
    /// goes on (so the tracker can tell sound that brings no words), and every update of the
    /// silence after it, for up to 10 s.
    private func report(_ a: VoiceActivity) {
        guard let silence = a.silenceMs else { return }
        if a.speaking, let last = lastSent, last.speaking, a.through - last.through < 0.2 { return }
        if !a.speaking, silence > 10_000 { return }
        lastSent = a
        handlers.activity(a)
    }
}

/// Converts a stream of buffers to another format (sample rate, channels, sample type).
/// Used from one thread at a time (the audio thread for the microphone).
final class AudioConverter: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let format: AVAudioFormat

    init(from source: AVAudioFormat, to format: AVAudioFormat) {
        self.format = format
        converter = source == format ? nil : AVAudioConverter(from: source, to: format)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        let feed = OneBuffer(buffer)
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in feed.next(inputStatus) }
        guard status != .error, error == nil, out.frameLength > 0 else { return nil }
        return out
    }
}

/// Hands the converter one buffer, then "no data now" (the stream goes on).
private final class OneBuffer: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let b = buffer else {
            status.pointee = .noDataNow
            return nil
        }
        buffer = nil
        status.pointee = .haveData
        return b
    }
}

/// A Bool shared with the audio thread.
private final class SharedFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// True at most once per interval.
private final class Throttle: Sendable {
    private let last = Mutex<UInt64>(0)
    private let interval: UInt64

    init(seconds: Double) { interval = UInt64(seconds * 1_000_000_000) }

    func due() -> Bool {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return last.withLock { l in
            guard now &- l >= interval else { return false }
            l = now
            return true
        }
    }
}
