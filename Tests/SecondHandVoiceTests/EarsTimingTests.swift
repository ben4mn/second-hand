import AVFAudio
import Foundation
import SecondHandCore
import SecondHandProtocol
import Synchronization
import Testing
@testable import SecondHandVoice

private let timingEnabled = ProcessInfo.processInfo.environment["SH_EARS_TIMING"] == "1"

/// How soon the end of an utterance comes after the end of speech, measured without a
/// microphone: speech made with `say` goes through the microphone's path (buffers the
/// size of a microphone tap, converted to the analyzer's format), the on-device
/// transcriber and the utterance tracker on their real timers, at real speed, followed by
/// silence. Opt-in (macOS 26, about two minutes):
///
///     SH_EARS_TIMING=1 swift test --filter EarsTimingTests
///
/// Prints one table per end pause (`SH_EARS_PAUSES`, default `800,500`). Times are ms after
/// the true end of speech, measured from the samples. The audio is made at test time
/// (in `SH_EARS_AUDIO_DIR` if set, else a temporary folder) and never played. Synthetic
/// sentences only: never point it at a recording of a real voice.
@Suite(.serialized, .enabled(if: timingEnabled, "set SH_EARS_TIMING=1 to measure the end of speech (macOS 26)"))
struct EarsTimingTests {
    /// The sentences: commands of every length, a 700 ms pause mid-sentence, a sentence that
    /// stops on "and" for a second, and a long one.
    static let sentences: [(name: String, text: String)] = [
        ("s01", "Open Slack."),
        ("s02", "Open Slack and search for Clay."),
        ("s03", "Scroll down."),
        ("s04", "Press command K."),
        ("s05", "Send Clay a message saying I am running late."),
        ("s06", "Now make it bold."),
        ("s07", "Work out fifty eight times thirty seven."),
        ("s08", "Open the notes app [[slnc 700]] and type hello world."),
        ("s09", "Open Safari and [[slnc 1000]] go to the weather page."),
        ("s10", "Open the calendar, find my meeting with the design team on Friday afternoon, and move it to Monday at ten."),
    ]

    @Test(.timeLimit(.minutes(20)))
    func endOfSpeechTiming() async throws {
        guard #available(macOS 26.0, *) else {
            Issue.record("on-device speech needs macOS 26")
            return
        }
        let locale = Locale(identifier: "en-US")
        try #require(try await OnDeviceTranscriber.installAssets(locale: locale) == .ready)
        let env = ProcessInfo.processInfo.environment
        let dir = env["SH_EARS_AUDIO_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appending(path: "sh-ears-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [(name: String, url: URL, end: Double)] = []
        let only = env["SH_EARS_FILES"].map { Set($0.split(separator: ",").map(String.init)) }
        for s in Self.sentences where only?.contains(s.name) ?? true {
            let url = dir.appending(path: "\(s.name).aiff")
            if !FileManager.default.fileExists(atPath: url.path) { try Self.say(s.text, to: url) }
            files.append((s.name, url, try SpeechEnd.trueEnd(of: url)))
        }
        let pauses = (env["SH_EARS_PAUSES"] ?? "800,500").split(separator: ",").compactMap { Int($0) }
        let variants = (env["SH_EARS_VARIANTS"] ?? "default").split(separator: ",").map(String.init)
        let texts = Dictionary(uniqueKeysWithValues: Self.sentences.map { ($0.name, $0.text) })
        for variant in variants {
            for pause in pauses {
                var rows: [TimingRow] = []
                for f in files {
                    let settings = try Self.settings(variant, pause: pause, sentence: texts[f.name] ?? "")
                    rows.append(try await Self.measure(f.url, name: f.name, trueEnd: f.end, settings: settings, locale: locale))
                }
                print(TimingRow.table(rows, title: "\(variant), end pause \(pause) ms"))
            }
        }
    }

    /// The tracker settings of a variant:
    /// - `old`: the rules before the audio pause (recognizer clock only, no shape);
    /// - `audio`: the pause in the raw audio, without asking for the final text;
    /// - `default`: the audio pause, the final text asked for when it is over, the default
    ///   shape (a trailing connective gets a longer pause);
    /// - `grammar`: `default` with a shape that knows each full sentence is complete (the
    ///   best a grammar can do);
    /// - `naive`: `default` with a shape that calls any two words or more complete unless
    ///   they end on a connective (a grammar that accepts the first half of s08);
    /// - `earlyN`: `default`, also finalizing after N ms of silence.
    static func settings(_ variant: String, pause: Int, sentence: String) throws -> UtteranceTracker.Settings {
        var s = UtteranceTracker.Settings(endSilenceMs: pause)
        switch variant {
        case "old":
            s.audioPause = false
            s.shape = { _ in .unknown }
        case "audio":
            s.finalizeLeadMs = nil
        case "default":
            break
        case "grammar":
            let full = UtteranceTracker.words(sentence)
            s.shape = { UtteranceTracker.words($0) == full ? .complete : SpeechShape.trailingConnective($0) }
        case "naive":
            s.shape = { text in
                let shape = SpeechShape.trailingConnective(text)
                return shape == .unknown && UtteranceTracker.words(text).count >= 2 ? .complete : shape
            }
        case let v where v.hasPrefix("early"):
            let ms: Int? = Int(v.dropFirst(5))
            s.finalizeAfterMs = try #require(ms)
        default:
            Issue.record("unknown variant \(variant)")
        }
        return s
    }

    /// Plays `url` through the voice source at real speed and times what happens.
    @available(macOS 26.0, *)
    static func measure(_ url: URL, name: String, trueEnd: Double, settings: UtteranceTracker.Settings, locale: Locale) async throws -> TimingRow {
        let backend = ReplayBackend(file: url, silenceSeconds: 4.5)
        let source = LiveVoiceSource(configuration: .init(locale: locale, tracker: settings), backend: backend)
        let events = TimedEvents(source)
        await source.startListening(rawAudio: false)
        await backend.played.wait()
        try await Task.sleep(nanoseconds: 200_000_000)
        await source.stopListening()
        await events.waitForOff()
        let all = await events.all
        await source.close()
        if ProcessInfo.processInfo.environment["SH_EARS_TRACE"] == "1", let start = backend.marks.start {
            print(Self.trace(name: name, trueEnd: trueEnd, start: start, results: backend.marks.results, events: all,
                             finalizes: backend.marks.finalizes))
        }
        return TimingRow(name: name, trueEnd: trueEnd, start: backend.marks.start, results: backend.marks.results, events: all,
                         finalizes: backend.marks.finalizes)
    }

    /// Every result and event in arrival order, ms after the true end (synthetic speech only).
    static func trace(name: String, trueEnd: Double, start: MonotonicInstant, results: [(at: MonotonicInstant, result: TranscriptResult)],
                      events: [(at: MonotonicInstant, event: VoiceEvent)], finalizes: [MonotonicInstant]) -> String {
        let endNs = start.nanoseconds + UInt64(trueEnd * 1e9)
        func ms(_ t: MonotonicInstant) -> Int { Int((Double(Int64(bitPattern: t.nanoseconds &- endNs)) / 1e6).rounded()) }
        var lines: [(MonotonicInstant, String)] = results.map { r in
            (r.at, String(format: "result %@ [%.2f-%.2f] %@", r.result.isFinal ? "final" : "vol  ", r.result.start, r.result.end, r.result.text))
        }
        for f in finalizes { lines.append((f, "finalize")) }
        for e in events {
            switch e.event {
            case .draft: continue
            case .speechStarted: lines.append((e.at, "event speechStarted"))
            case .stableDraft(let t): lines.append((e.at, "event stableDraft \(t)"))
            case .utteranceEnded(let u):
                lines.append((e.at, "event utteranceEnded \(u.text) (rule \(u.endedBy?.rawValue ?? 0), silence \(u.silenceMs ?? -1), pause \(u.endPauseMs ?? -1))"))
            default: lines.append((e.at, "event \(e.event)"))
            }
        }
        lines.sort { $0.0 < $1.0 }
        return "trace \(name) (true end \(String(format: "%.2f", trueEnd)) s)\n" + lines.map { String(format: "%6d  ", ms($0.0)) + $0.1 }.joined(separator: "\n")
    }

    /// Writes `text` as speech to `url` with `/usr/bin/say` (the system voice; never played).
    static func say(_ text: String, to url: URL) throws {
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, text]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0, FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// The true end of speech in a file, from its samples.
enum SpeechEnd {
    /// End of the last 10 ms frame louder than -50 dBFS, in seconds.
    static func trueEnd(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else { return 0 }
        try file.read(into: buffer)
        guard let ch = buffer.floatChannelData else { return 0 }
        let window = Int(format.sampleRate / 100)
        let count = Int(buffer.frameLength)
        var last = 0.0
        var i = 0
        while i + window <= count {
            let rms = AudioLevel.rms(UnsafeBufferPointer(start: ch[0] + i, count: window))
            let db: Double = 20 * log10(Double(max(rms, 1e-9)))
            if db > -50 { last = Double(i + window) / format.sampleRate }
            i += window
        }
        return last
    }
}

/// When things happened, as wall-clock instants.
final class ReplayMarks: Sendable {
    private struct State {
        var start: MonotonicInstant?
        var results: [(at: MonotonicInstant, result: TranscriptResult)] = []
        var finalizes: [MonotonicInstant] = []
    }
    private let state = Mutex(State())
    var start: MonotonicInstant? { state.withLock { $0.start } }
    var results: [(at: MonotonicInstant, result: TranscriptResult)] { state.withLock { $0.results } }
    var finalizes: [MonotonicInstant] { state.withLock { $0.finalizes } }
    func started(_ at: MonotonicInstant) { state.withLock { $0.start = at } }
    func finalized() {
        let now = MonotonicInstant.now()
        state.withLock { $0.finalizes.append(now) }
    }
    func result(_ r: TranscriptResult) {
        let now = MonotonicInstant.now()
        state.withLock { $0.results.append((now, r)) }
    }
}

/// A one-shot signal.
final class Signal: Sendable {
    private let state = Mutex<(done: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))
    func fire() {
        let ws = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.done = true
            defer { s.waiters = [] }
            return s.waiters
        }
        for w in ws { w.resume() }
    }
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now = state.withLock { s -> Bool in
                if s.done { return true }
                s.waiters.append(c)
                return false
            }
            if now { c.resume() }
        }
    }
}

/// A listening backend whose microphone plays a file at real speed in buffers the size of a
/// microphone tap (1024 frames at 48 kHz, about 21 ms), then silence, through the
/// microphone's own `AudioInputPath`. Records when each recognizer result arrived and when
/// the source asked for the final text.
@available(macOS 26.0, *)
final class ReplayBackend: ListeningBackend, @unchecked Sendable {
    let file: URL
    let silenceSeconds: Double
    let marks = ReplayMarks()
    let played = Signal()
    private var live: LiveTranscription?
    private let stopped = OnceFlag()

    init(file: URL, silenceSeconds: Double) {
        self.file = file
        self.silenceSeconds = silenceSeconds
    }

    func availability(locale: Locale) async -> VoiceAvailability { await OnDeviceTranscriber.availability(locale: locale) }
    func installModel(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> VoiceAvailability {
        try await OnDeviceTranscriber.installAssets(locale: locale, progress: progress)
    }
    func requestMicrophone() async -> Bool { true }

    func start(locale: Locale, rawAudio: Bool, rawSampleRate: Double, sink: AudioSink) async throws -> AsyncThrowingStream<TranscriptResult, any Error> {
        let live = try await OnDeviceTranscriber.startLive(locale: locale)
        self.live = live
        let (out, cont) = AsyncThrowingStream<TranscriptResult, any Error>.makeStream()
        let marks = self.marks
        Task {
            do {
                for try await r in live.results {
                    marks.result(r)
                    cont.yield(r)
                }
                cont.finish()
            } catch {
                cont.finish(throwing: error)
            }
        }
        let url = file
        let silence = silenceSeconds
        let stopped = self.stopped
        let played = self.played
        let input = try AVAudioFile(forReading: url).processingFormat
        let path = try AudioInputPath(input: input, analyzer: live.format, rawSampleRate: rawSampleRate, rawAudio: { false },
                                      handlers: .init(buffer: { live.feed($0) }, level: sink.level, chunk: sink.chunk, activity: sink.activity))
        Thread.detachNewThread {
            Self.play(url, silenceSeconds: silence, marks: marks, stopped: stopped) { path.process($0) }
            played.fire()
        }
        return out
    }

    func setRawAudio(_ on: Bool) {}

    func finalize() async {
        marks.finalized()
        await live?.finalize()
    }

    func stop() async {
        _ = stopped.claim()
        await live?.finish()
    }

    /// Plays the file, then `silenceSeconds` of silence, at real speed (each buffer is due at
    /// the start plus the audio before it, so the pace never drifts).
    static func play(_ url: URL, silenceSeconds: Double, marks: ReplayMarks, stopped: OnceFlag, feed: (AVAudioPCMBuffer) -> Void) {
        guard let file = try? AVAudioFile(forReading: url) else { return }
        let format = file.processingFormat
        let frames = AVAudioFrameCount((format.sampleRate * 1024 / 48_000).rounded())
        let total = Double(file.length) / format.sampleRate + silenceSeconds
        let start = MonotonicInstant.now()
        marks.started(start)
        var fed = 0.0
        while fed < total, !stopped.isClaimed {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { break }
            if file.framePosition < file.length {
                try? file.read(into: buffer, frameCount: frames)
            }
            if buffer.frameLength == 0 {
                buffer.frameLength = frames
                if let p = buffer.floatChannelData { memset(p[0], 0, Int(frames) * MemoryLayout<Float>.size) }
            }
            feed(buffer)
            fed += Double(buffer.frameLength) / format.sampleRate
            let due = start.nanoseconds + UInt64(fed * 1e9)
            let now = MonotonicInstant.now().nanoseconds
            if due > now { Thread.sleep(forTimeInterval: Double(due - now) / 1e9) }
        }
    }
}

/// A source's events with the instant each arrived.
actor TimedEvents {
    private(set) var all: [(at: MonotonicInstant, event: VoiceEvent)] = []

    init(_ source: LiveVoiceSource) {
        let stream = source.events
        Task { for await e in stream { await self.add(e) } }
    }

    private var off: [CheckedContinuation<Void, Never>] = []

    private func add(_ e: VoiceEvent) {
        if case .level = e { return }
        all.append((MonotonicInstant.now(), e))
        if e == .listening(false) {
            for c in off { c.resume() }
            off = []
        }
    }

    /// Waits for the source to report the microphone off.
    func waitForOff() async {
        if all.contains(where: { $0.event == .listening(false) }) { return }
        await withCheckedContinuation { off.append($0) }
    }
}

/// One sentence's timings, in ms after the true end of speech.
struct TimingRow {
    var name: String
    var trueEnd: Double
    /// The first result whose words are the final words.
    var fullTextMs: Int?
    /// The last stable draft before the first end (negative: during speech), and how many.
    var stableMs: Int?
    var stableCount = 0
    /// The first utterance's end, and every utterance's text.
    var endMs: Int?
    var utterances: [String] = []
    /// Gaps between bursts of results while speech went on (results within 30 ms are one burst).
    var gapMedianMs: Int?
    var gapMaxMs: Int?
    /// From each finalize call to the next final result (the first one after the true end).
    var finalizeToFinalMs: Int?
    /// The rule that ended the first utterance and the silence it measured.
    var rule: UtteranceEndRule?
    var silenceMs: Int?

    init(name: String, trueEnd: Double, start: MonotonicInstant?, results: [(at: MonotonicInstant, result: TranscriptResult)],
         events: [(at: MonotonicInstant, event: VoiceEvent)], finalizes: [MonotonicInstant] = []) {
        self.name = name
        self.trueEnd = trueEnd
        guard let start else { return }
        let endNs = start.nanoseconds + UInt64(trueEnd * 1e9)
        func ms(_ t: MonotonicInstant) -> Int { Int((Double(Int64(bitPattern: t.nanoseconds &- endNs)) / 1e6).rounded()) }
        let ended = events.compactMap { e -> (MonotonicInstant, Utterance)? in
            if case .utteranceEnded(let u) = e.event { (e.at, u) } else { nil }
        }
        utterances = ended.map(\.1.text)
        endMs = ended.first.map { ms($0.0) }
        rule = ended.first?.1.endedBy
        silenceMs = ended.first?.1.silenceMs
        if let f = finalizes.first(where: { ms($0) >= -100 }), let r = results.first(where: { $0.at >= f && $0.result.isFinal }) {
            finalizeToFinalMs = Int((Double(r.at.nanoseconds &- f.nanoseconds) / 1e6).rounded())
        }
        let stables = events.filter { if case .stableDraft = $0.event { true } else { false } }
        let firstEnd = ended.first?.0 ?? MonotonicInstant(nanoseconds: .max)
        let before = stables.filter { $0.at <= firstEnd }
        stableCount = stables.count
        stableMs = before.last.map { ms($0.at) }
        let finalWords = UtteranceTracker.words(ended.map(\.1.text).joined(separator: " "))
        var heard: [String] = []
        var finals: [String] = []
        for (at, r) in results {
            let w = UtteranceTracker.words(r.text)
            if r.isFinal { finals += w; heard = finals } else { heard = finals + w }
            if fullTextMs == nil, !finalWords.isEmpty, heard == finalWords { fullTextMs = ms(at) }
        }
        var bursts: [MonotonicInstant] = []
        for (at, _) in results where at.nanoseconds <= endNs {
            if let last = bursts.last, at.nanoseconds &- last.nanoseconds < 30_000_000 { continue }
            bursts.append(at)
        }
        let gaps: [Int] = zip(bursts.dropFirst(), bursts).map { Int((Double($0.nanoseconds &- $1.nanoseconds) / 1e6).rounded()) }.sorted()
        if !gaps.isEmpty {
            gapMedianMs = gaps[gaps.count / 2]
            gapMaxMs = gaps.last
        }
    }

    static func table(_ rows: [TimingRow], title: String) -> String {
        func f(_ v: Int?) -> String { v.map { $0 >= 0 ? "+\($0)" : "\($0)" } ?? "-" }
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
        var out = "\n\(title)\n"
        out += "file  end s  full text  stable (n)    end     utt  rule/silence  fin->final  gaps med/max  utterances\n"
        for r in rows {
            let stable = r.stableMs.map { "\(f($0)) (\(r.stableCount))" } ?? (r.stableCount > 0 ? "after (\(r.stableCount))" : "-")
            let rule = r.rule.map { "\($0.rawValue)/\(r.silenceMs.map(String.init) ?? "-")" } ?? "-"
            out += pad(r.name, 6) + pad(String(format: "%.2f", r.trueEnd), 7) + pad(f(r.fullTextMs), 11) + pad(stable, 14)
                + pad(f(r.endMs), 8) + pad("\(r.utterances.count)", 5) + pad(rule, 14) + pad(r.finalizeToFinalMs.map(String.init) ?? "-", 12)
                + pad("\(r.gapMedianMs.map(String.init) ?? "-")/\(r.gapMaxMs.map(String.init) ?? "-")", 14)
                + r.utterances.map { "\"\($0)\"" }.joined(separator: " | ") + "\n"
        }
        let ends = rows.compactMap(\.endMs).sorted()
        let fulls = rows.compactMap(\.fullTextMs).sorted()
        if !ends.isEmpty {
            out += "median end \(f(ends[ends.count / 2])) ms, worst \(f(ends.last)) ms; median full text \(f(fulls.isEmpty ? nil : fulls[fulls.count / 2])) ms\n"
        }
        return out
    }
}
