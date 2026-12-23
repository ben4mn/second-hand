import AVFAudio
import CoreMedia
import Foundation
import SecondHandProtocol
import Speech

/// On-device speech to text with the Speech framework's `SpeechAnalyzer` and
/// `SpeechTranscriber` (macOS 26). Volatile results stream while the user talks; final
/// results replace them. Audio never leaves the Mac, and nothing here logs it or the text.
///
/// The speech model for a language is a system asset: `availability` reports whether it
/// is installed, `installAssets` downloads it (once, shared by every app).
@available(macOS 26.0, *)
public enum OnDeviceTranscriber {
    /// The supported language closest to `locale`, or nil.
    public static func supportedLocale(for locale: Locale) async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: locale)
    }

    /// Whether the speech model for `locale` is ready, without downloading anything.
    public static func availability(locale: Locale) async -> VoiceAvailability {
        guard let supported = await supportedLocale(for: locale) else {
            return .unsupportedLocale(locale.identifier(.bcp47))
        }
        switch await AssetInventory.status(forModules: [makeModule(supported)]) {
        case .installed: return .ready
        case .supported: return .needsDownload
        case .downloading: return .preparing(progress: nil)
        case .unsupported: return .unsupportedLocale(supported.identifier(.bcp47))
        @unknown default: return .unavailable("On-device speech is not available")
        }
    }

    /// Downloads and installs the speech model for `locale` if it is missing.
    /// `progress` gets the fraction done (0...1). Returns the availability afterwards.
    public static func installAssets(locale: Locale, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> VoiceAvailability {
        guard let supported = await supportedLocale(for: locale) else {
            return .unsupportedLocale(locale.identifier(.bcp47))
        }
        let module = makeModule(supported)
        if await AssetInventory.status(forModules: [module]) == .installed { return .ready }
        _ = try? await AssetInventory.reserve(locale: supported)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            let watcher = ProgressWatcher(request.progress, report: progress)
            defer { watcher.stop() }
            try await request.downloadAndInstall()
        }
        return await availability(locale: supported)
    }

    /// Transcribes an audio file (any format Core Audio reads). Results arrive as the
    /// analyzer produces them, volatile ones included; the stream ends after the file.
    /// The speech model must be installed (`installAssets`).
    public static func transcribe(file url: URL, locale: Locale) -> AsyncThrowingStream<TranscriptResult, any Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    guard let supported = await supportedLocale(for: locale) else {
                        throw TranscriptionError.unsupportedLocale(locale.identifier(.bcp47))
                    }
                    let file = try AVAudioFile(forReading: url)
                    let module = makeModule(supported)
                    let analyzer = SpeechAnalyzer(modules: [module])
                    let reader = Task {
                        for try await r in module.results { continuation.yield(TranscriptResult(r)) }
                    }
                    if let last = try await analyzer.analyzeSequence(from: file) {
                        try await analyzer.finalizeAndFinish(through: last)
                    } else {
                        await analyzer.cancelAndFinishNow()
                    }
                    try await reader.value
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    /// Starts a live analysis. Feed microphone buffers converted to `format` with
    /// `feed`; results arrive on `results` until `finish` or `cancel`.
    public static func startLive(locale: Locale) async throws -> LiveTranscription {
        guard let supported = await supportedLocale(for: locale) else {
            throw TranscriptionError.unsupportedLocale(locale.identifier(.bcp47))
        }
        let module = makeModule(supported)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw TranscriptionError.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .lingering))
        try await analyzer.prepareToAnalyze(in: format)
        let (input, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        let (results, resultsContinuation) = AsyncThrowingStream<TranscriptResult, any Error>.makeStream()
        let reader = Task {
            do {
                for try await r in module.results { resultsContinuation.yield(TranscriptResult(r)) }
                resultsContinuation.finish()
            } catch {
                resultsContinuation.finish(throwing: error)
            }
        }
        try await analyzer.start(inputSequence: input)
        return LiveTranscription(format: format, analyzer: analyzer, input: inputContinuation, results: results, reader: reader)
    }

    /// Volatile results for live captions, an audio time range on every result so late
    /// corrections can be told apart from new speech, and fast results.
    static func makeModule(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                          attributeOptions: [.audioTimeRange])
    }
}

/// A running live analysis (see `OnDeviceTranscriber.startLive`).
@available(macOS 26.0, *)
public final class LiveTranscription: Sendable {
    /// The format `feed` expects.
    public let format: AVAudioFormat
    /// Results, volatile and final. Ends after `finish` or `cancel`. Single consumer.
    public let results: AsyncThrowingStream<TranscriptResult, any Error>
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let reader: Task<Void, Never>

    init(format: AVAudioFormat, analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation,
         results: AsyncThrowingStream<TranscriptResult, any Error>, reader: Task<Void, Never>) {
        self.format = format
        self.analyzer = analyzer
        self.input = input
        self.results = results
        self.reader = reader
    }

    /// Adds audio. Safe to call from the audio thread.
    public func feed(_ buffer: AVAudioPCMBuffer) {
        input.yield(AnalyzerInput(buffer: buffer))
    }

    /// Finalizes what was heard so far (its final results follow at once, about 90 ms after
    /// the call on macOS 26.7) and keeps listening.
    public func finalize() async {
        try? await analyzer.finalize(through: nil)
    }

    /// Ends the input, finalizes what was heard and waits for the last results.
    public func finish() async {
        input.finish()
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() } catch { await analyzer.cancelAndFinishNow() }
        await reader.value
    }

    /// Stops at once, dropping what was not finalized.
    public func cancel() async {
        input.finish()
        await analyzer.cancelAndFinishNow()
        reader.cancel()
    }
}

/// Errors from transcription. Never contain audio or recognized text.
public enum TranscriptionError: Error, Hashable, Sendable, CustomStringConvertible {
    case unsupportedLocale(String)
    case noAudioFormat

    public var description: String {
        switch self {
        case .unsupportedLocale(let id): "On-device speech does not support \(id)"
        case .noAudioFormat: "The speech model accepts no audio format"
        }
    }
}

@available(macOS 26.0, *)
extension TranscriptResult {
    init(_ r: SpeechTranscriber.Result) {
        self.init(text: String(r.text.characters), isFinal: r.isFinal,
                  start: Self.seconds(r.range.start), end: Self.seconds(CMTimeRangeGetEnd(r.range)),
                  lastWordStart: r.isFinal ? Self.lastWordStart(r.text) : nil,
                  words: r.isFinal ? Self.timedWords(r.text) : nil)
    }

    /// Each run of a final result with where it starts (a run without a time takes the one
    /// before it); nil when no run has a time.
    private static func timedWords(_ text: AttributedString) -> [TimedWord]? {
        var out: [TimedWord] = []
        var last: Double?
        for run in text.runs {
            if let range = run.audioTimeRange { last = seconds(range.start) }
            out.append(TimedWord(text: String(text[run.range].characters), start: last ?? 0))
        }
        return last == nil ? nil : out
    }

    /// Where the last run with letters or digits starts (final results time each word;
    /// volatile ones give every run the whole range).
    private static func lastWordStart(_ text: AttributedString) -> Double? {
        var start: Double?
        for run in text.runs {
            guard let range = run.audioTimeRange, UtteranceTracker.hasWords(String(text[run.range].characters)) else { continue }
            start = seconds(range.start)
        }
        return start
    }

    private static func seconds(_ t: CMTime) -> Double {
        let s = CMTimeGetSeconds(t)
        return s.isFinite ? s : 0
    }
}

/// Reports a `Progress` fraction while a download runs. The observation is only
/// created and invalidated, never shared (it is not Sendable in the macOS 26 SDK).
private final class ProgressWatcher: @unchecked Sendable {
    private let observation: NSKeyValueObservation

    init(_ progress: Progress, report: @escaping @Sendable (Double) -> Void) {
        observation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { p, _ in
            report(p.fractionCompleted)
        }
    }

    func stop() { observation.invalidate() }
}
