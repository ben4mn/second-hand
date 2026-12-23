import Foundation
import Testing
@testable import SecondHandVoice

// The voice-activity detector on synthetic buffers: silence, tone bursts standing in for
// syllables, steady noise under them, clicks, a hum. Deterministic noise (a seeded
// generator), explicit sample counts, no audio files.

private let rate = 16_000.0

/// A seeded generator, so the noise is the same on every run.
private struct Noise {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    /// Uniform in -1...1.
    mutating func next() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let bits = UInt32(truncatingIfNeeded: state >> 33)
        let unit: Float = Float(bits) / Float(UInt32.max >> 1)
        return unit - 1
    }
}

/// Amplitude of a full-scale peak at `db` dBFS.
private func amplitude(_ db: Double) -> Float { Float(pow(10, db / 20)) }

private func silence(_ ms: Int) -> [Float] { Array(repeating: 0, count: Int(rate) * ms / 1000) }

private func tone(_ ms: Int, db: Double, hz: Double = 220) -> [Float] {
    let a = amplitude(db)
    let count = Int(rate) * ms / 1000
    return (0..<count).map { i in
        let phase: Double = 2 * Double.pi * hz * Double(i) / rate
        return a * Float(sin(phase))
    }
}

private func noise(_ ms: Int, db: Double, _ gen: inout Noise) -> [Float] {
    let a = amplitude(db)
    return (0..<(Int(rate) * ms / 1000)).map { _ in a * gen.next() }
}

/// `a` plus `b`, sample by sample (`b` repeats or is cut to the length of `a`).
private func mix(_ a: [Float], _ b: [Float]) -> [Float] {
    a.indices.map { a[$0] + b[$0 % b.count] }
}

/// Three syllables (300 ms tone bursts at -20 dBFS, 150 ms apart): 1.2 s of speech.
private func syllables() -> [Float] {
    tone(300, db: -20) + silence(150) + tone(300, db: -20, hz: 180) + silence(150) + tone(300, db: -20, hz: 260)
}

/// Feeds `samples` in buffers of `chunk` samples; returns every update.
private func run(_ vad: inout VoiceActivityDetector, _ samples: [Float], chunk: Int = 341) -> [VoiceActivity] {
    var out: [VoiceActivity] = []
    var i = 0
    while i < samples.count {
        let n = min(chunk, samples.count - i)
        samples[i..<(i + n)].withUnsafeBufferPointer { out.append(vad.process($0, sampleRate: rate)) }
        i += n
    }
    return out
}

@Test func silenceIsNeverSpeech() {
    var vad = VoiceActivityDetector()
    let updates = run(&vad, silence(2000))
    let heardSpeech: Bool = updates.contains { $0.speechEnd != nil }
    #expect(!heardSpeech)
    let through: Double = updates.last?.through ?? 0
    let clockError: Double = abs(through - 2.0)
    #expect(clockError < 0.0001, "the audio clock counts samples")
}

@Test func speechEndsWhereTheLastSyllableEnds() throws {
    var vad = VoiceActivityDetector()
    let updates = run(&vad, silence(300) + syllables() + silence(1000))
    let last = try #require(updates.last)
    let end = try #require(last.speechEnd)
    let error: Double = abs(end - 1.5)
    #expect(error <= 0.02, "speech ended at \(end) s")
    #expect(!last.speaking)
    let silence = try #require(last.silenceMs)
    let silenceError: Int = abs(silence - 1000)
    #expect(silenceError <= 20)
    // During the 150 ms gaps between syllables the speech goes on.
    let inGap = updates.filter { $0.through > 0.62 && $0.through < 0.74 }
    let longestGap: Int = inGap.compactMap(\.silenceMs).max() ?? 0
    #expect(longestGap < 160)
}

@Test func steadyBackgroundNoiseIsNotSpeech() throws {
    var gen = Noise(seed: 7)
    let speech = silence(300) + syllables() + silence(1000)
    let bed = noise(2500, db: -42, &gen)
    var vad = VoiceActivityDetector()
    let updates = run(&vad, mix(speech, bed))
    let early = updates.filter { $0.through < 0.29 }
    let noiseWasSpeech: Bool = early.contains { $0.speechEnd != nil }
    #expect(!noiseWasSpeech, "noise alone before speech")
    let last = try #require(updates.last)
    let end = try #require(last.speechEnd)
    let error: Double = abs(end - 1.5)
    #expect(error <= 0.03, "speech ended at \(end) s under noise")
    #expect(!last.speaking)
}

@Test func noiseThatStartsLaterIsLearnedAsTheFloor() throws {
    // A fan turns on after the speech: at most `steadyMs` of it counts as speech.
    var gen = Noise(seed: 11)
    var vad = VoiceActivityDetector()
    let speech = silence(300) + syllables() + silence(500)
    let fan = noise(3000, db: -35, &gen)
    let updates = run(&vad, speech + fan)
    let last = try #require(updates.last)
    #expect(!last.speaking, "steady noise is silence once learned")
    let end = try #require(last.speechEnd)
    let error: Double = abs(end - 1.5)
    #expect(error <= 0.02, "once the fan is learned, the speech end is where the voice stopped (\(end) s)")
    let silence = try #require(last.silenceMs)
    #expect(silence >= 3400)
}

@Test func aSteadyHumIsNotSpeech() throws {
    var vad = VoiceActivityDetector()
    let hum = tone(2500, db: -30, hz: 60)
    let updates = run(&vad, hum)
    let last = try #require(updates.last)
    #expect(!last.speaking)
    #expect(last.speechEnd == nil, "once learned, the hum was never speech")
    let spokeAtFirst: Bool = updates.contains { $0.speaking }
    #expect(spokeAtFirst, "it counts as speech until it proves steady")
}

@Test func aClickDoesNotRestartTheSilence() throws {
    var vad = VoiceActivityDetector()
    let click = tone(5, db: -6, hz: 2000)
    let updates = run(&vad, silence(300) + syllables() + silence(400) + click + silence(600))
    let last = try #require(updates.last)
    let end = try #require(last.speechEnd)
    let error: Double = abs(end - 1.5)
    #expect(error <= 0.02, "a 5 ms click is not speech (end \(end) s)")
}

@Test func newSpeechAfterAPauseRestartsIt() throws {
    var vad = VoiceActivityDetector()
    let updates = run(&vad, silence(300) + syllables() + silence(700) + tone(300, db: -22) + silence(200))
    let last = try #require(updates.last)
    let end = try #require(last.speechEnd)
    let error: Double = abs(end - 2.5)
    #expect(error <= 0.02, "the second phrase ends at 2.5 s (got \(end))")
    let paused = updates.filter { $0.through > 2.1 && $0.through < 2.2 }
    let longestPause: Int = paused.compactMap(\.silenceMs).max() ?? 0
    #expect(longestPause >= 550, "the pause was seen")
}

@Test func quietSpeechAboveTheFloorCounts() throws {
    // A quiet talker: -45 dBFS bursts over a -65 dBFS floor.
    var gen = Noise(seed: 3)
    var vad = VoiceActivityDetector()
    let speech = silence(300) + tone(300, db: -45) + silence(150) + tone(300, db: -45) + silence(800)
    let updates = run(&vad, mix(speech, noise(1850, db: -65, &gen)))
    let end = try #require(updates.last?.speechEnd)
    let error: Double = abs(end - 1.05)
    #expect(error <= 0.03, "end \(end) s")
}

@Test func bufferSizeDoesNotChangeTheResult() throws {
    let samples = silence(300) + syllables() + silence(600)
    var a = VoiceActivityDetector()
    var b = VoiceActivityDetector()
    let small = try #require(run(&a, samples, chunk: 97).last)
    let large = try #require(run(&b, samples, chunk: 4800).last)
    #expect(small.speechEnd == large.speechEnd)
    #expect(small.silenceMs == large.silenceMs)
    #expect(small.through == large.through)
}

@Test func aNewSampleRateStartsAFreshClock() {
    var vad = VoiceActivityDetector()
    _ = run(&vad, syllables())
    let other = tone(100, db: -20)
    let update = other.withUnsafeBufferPointer { vad.process($0, sampleRate: 48_000) }
    let expected: Double = Double(other.count) / 48_000
    let error: Double = abs(update.through - expected)
    #expect(error < 0.0001)
}
