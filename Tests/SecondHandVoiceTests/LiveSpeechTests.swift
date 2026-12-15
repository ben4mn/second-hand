import AVFAudio
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandVoice

private let liveEnabled = ProcessInfo.processInfo.environment["SH_LIVE_SPEECH"] == "1"

/// The real on-device transcriber on generated speech. Opt-in (macOS 26, and the speech
/// model may download once):
///
///     SH_LIVE_SPEECH=1 swift test --filter LiveSpeechTests
///
/// Makes its audio at test time with `say`; no audio is stored in the repo. Needs no
/// microphone.
@Suite(.serialized, .enabled(if: liveEnabled, "set SH_LIVE_SPEECH=1 to run the on-device transcriber (macOS 26)"))
struct LiveSpeechTests {
    @Test(.timeLimit(.minutes(5)))
    func transcribesGeneratedSpeechOnDevice() async throws {
        guard #available(macOS 26.0, *) else {
            Issue.record("on-device speech needs macOS 26")
            return
        }
        let locale = Locale(identifier: "en-US")
        let availability = try await OnDeviceTranscriber.installAssets(locale: locale)
        try #require(availability == .ready, "speech model: \(availability.summary)")

        let file = try Self.speak("Open TextEdit and type hello.")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        var results: [TranscriptResult] = []
        for try await r in OnDeviceTranscriber.transcribe(file: file, locale: locale) { results.append(r) }
        let finals = results.filter(\.isFinal)
        try #require(!finals.isEmpty, "no final result")
        let text = finals.map(\.text).joined(separator: " ").lowercased()
        for word in ["open", "text", "type", "hello"] {
            #expect(text.contains(word), "missing \"\(word)\"")
        }
        #expect(finals.allSatisfy { $0.end > $0.start }, "results carry audio time ranges")

        // The tracker turns the same results into one utterance.
        var tracker = UtteranceTracker()
        var events: [VoiceEvent] = []
        var t = MonotonicInstant(nanoseconds: 1_000_000_000)
        for r in results {
            events += tracker.receive(r, at: t)
            t = MonotonicInstant(nanoseconds: t.nanoseconds + 50_000_000)
        }
        events += tracker.flush() // the file ended: as when listening stops
        let utterances = events.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }
        #expect(utterances.count == 1)
        #expect(utterances.first?.text.lowercased().contains("hello") == true)
        #expect(events.first == .speechStarted)
    }

    @Test(.timeLimit(.minutes(5)))
    func stopAloneIsAStopCommand() async throws {
        guard #available(macOS 26.0, *) else { return }
        let locale = Locale(identifier: "en-US")
        try #require(try await OnDeviceTranscriber.installAssets(locale: locale) == .ready)
        let file = try Self.speak("Stop.")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var finals: [String] = []
        for try await r in OnDeviceTranscriber.transcribe(file: file, locale: locale) where r.isFinal { finals.append(r.text) }
        #expect(UtteranceTracker.isStopCommand(finals.joined(separator: " ")), "\(finals.count) final results")
    }

    /// The streaming path the microphone uses: buffers converted to the analyzer's
    /// format and fed one by one, volatile results first, then finals.
    @Test(.timeLimit(.minutes(5)))
    func streamsBuffersLikeAMicrophone() async throws {
        guard #available(macOS 26.0, *) else { return }
        let locale = Locale(identifier: "en-US")
        try #require(try await OnDeviceTranscriber.installAssets(locale: locale) == .ready)
        let file = try Self.speak("Open TextEdit and type hello.")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let live = try await OnDeviceTranscriber.startLive(locale: locale)
        let collected = Task {
            var out: [TranscriptResult] = []
            for try await r in live.results { out.append(r) }
            return out
        }
        try Self.feed(file, to: live, realTime: false)
        await live.finish()
        let results = try await collected.value
        #expect(results.contains { !$0.isFinal }, "volatile results while listening")
        let text = results.filter(\.isFinal).map(\.text).joined(separator: " ").lowercased()
        for word in ["open", "text", "type", "hello"] { #expect(text.contains(word), "missing \"\(word)\"") }
    }

    /// The whole voice source on its real timers, with the microphone replaced by a file
    /// played at real speed: speech starts, the draft fills, and the utterance ends on
    /// its own after the pause.
    @Test(.timeLimit(.minutes(5)))
    func voiceSourceEndsTheUtteranceAfterThePause() async throws {
        guard #available(macOS 26.0, *) else { return }
        let locale = Locale(identifier: "en-US")
        try #require(try await OnDeviceTranscriber.installAssets(locale: locale) == .ready)
        let file = try Self.speak("Open TextEdit and type hello.")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let source = LiveVoiceSource(configuration: .init(locale: locale), backend: FileBackend(file: file))
        let events = VoiceEvents(source)
        await source.startListening(rawAudio: false)
        await events.wait { if case .utteranceEnded = $0 { true } else { false } }
        let all = await events.all
        #expect(all.contains(.listening(true)))
        #expect(all.contains(.speechStarted))
        #expect(all.contains { if case .draft = $0 { true } else { false } })
        let u = all.lazy.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }.first
        #expect(u?.text.lowercased().contains("hello") == true)
        #expect(u?.isStopCommand == false)
        await source.close()
    }

    /// Feeds `url` to a live analysis in 1024-frame buffers, optionally at real speed.
    @available(macOS 26.0, *)
    static func feed(_ url: URL, to live: LiveTranscription, realTime: Bool) throws {
        let file = try AVAudioFile(forReading: url)
        let converter = AudioConverter(from: file.processingFormat, to: live.format)
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024) else { break }
            try file.read(into: buffer, frameCount: 1024)
            if buffer.frameLength == 0 { break }
            if let converted = converter.convert(buffer) { live.feed(converted) }
            if realTime { Thread.sleep(forTimeInterval: Double(buffer.frameLength) / file.processingFormat.sampleRate) }
        }
    }

    /// Writes `text` as speech to a new temporary AIFF file with `/usr/bin/say`.
    static func speak(_ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sh-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "speech.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        // The system voice: on this Mac it is transcribed far better than the compact
        // named voices (Samantha gave "open text had an anti-pillow"). It must speak English.
        say.arguments = ["-o", url.path, text]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0, FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }
}

/// A listening backend whose "microphone" plays a file at real speed, then silence, as
/// a real microphone keeps sending audio.
@available(macOS 26.0, *)
final class FileBackend: ListeningBackend, @unchecked Sendable {
    let file: URL
    private var live: LiveTranscription?
    private let stopped = OnceFlag()
    init(file: URL) { self.file = file }

    func availability(locale: Locale) async -> VoiceAvailability { await OnDeviceTranscriber.availability(locale: locale) }
    func installModel(locale: Locale, progress: @escaping @Sendable (Double) -> Void) async throws -> VoiceAvailability {
        try await OnDeviceTranscriber.installAssets(locale: locale, progress: progress)
    }
    func requestMicrophone() async -> Bool { true }
    func start(locale: Locale, rawAudio: Bool, rawSampleRate: Double, sink: AudioSink) async throws -> AsyncThrowingStream<TranscriptResult, any Error> {
        let live = try await OnDeviceTranscriber.startLive(locale: locale)
        self.live = live
        let url = file
        let stopped = self.stopped
        Thread.detachNewThread {
            try? LiveSpeechTests.feed(url, to: live, realTime: true)
            let frames = AVAudioFrameCount(live.format.sampleRate / 10)
            for _ in 0..<100 where !stopped.isClaimed { // up to 10 s of silence
                guard let silence = AVAudioPCMBuffer(pcmFormat: live.format, frameCapacity: frames) else { break }
                silence.frameLength = frames
                if let p = silence.int16ChannelData { memset(p[0], 0, Int(frames) * 2) }
                if let p = silence.floatChannelData { memset(p[0], 0, Int(frames) * 4) }
                live.feed(silence)
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        return live.results
    }
    func setRawAudio(_ on: Bool) {}
    func stop() async {
        _ = stopped.claim()
        await live?.finish()
    }
}
