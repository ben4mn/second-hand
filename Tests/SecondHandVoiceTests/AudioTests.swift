import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandVoice

@Test func levelMapsLoudnessOntoZeroToOne() {
    #expect(AudioLevel.level(rms: 0) == 0)
    #expect(AudioLevel.level(rms: 0.0001) == 0, "below the floor is silence")
    #expect(AudioLevel.level(rms: 1) == 1)
    #expect(AudioLevel.level(rms: 0.5) == 1, "loud speech pins the meter")
    let mid = AudioLevel.level(rms: Float(pow(10, -32.5 / 20))) // halfway between the floor and the top in dB
    #expect(abs(mid - 0.5) < 0.01, "\(mid)")
    #expect(AudioLevel.level(rms: .nan) == 0)
}

@Test func rmsOfASineIsItsAmplitudeOverRootTwo() {
    let n = 1600
    let samples = (0..<n).map { Float(0.5 * sin(2 * Double.pi * 440 * Double($0) / 16_000)) }
    let r = samples.withUnsafeBufferPointer { AudioLevel.rms($0) }
    #expect(abs(r - Float(0.5 / 2.0.squareRoot())) < 0.01, "\(r)")
    #expect([Float]().withUnsafeBufferPointer { AudioLevel.rms($0) } == 0)
}

@Test func floatSamplesPackIntoLittleEndianInt16() {
    let data = [Float(0), 1, -1, 2, -2, 0.5].withUnsafeBufferPointer { PCM.int16Data($0) }
    #expect(data.count == 12)
    let values = stride(from: 0, to: data.count, by: 2).map { Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8) }
    #expect(values == [0, 32767, -32767, 32767, -32767, 16384])
}

@Test func chunkDescribesItsPCM() {
    let chunk = [Float](repeating: 0.25, count: 320).withUnsafeBufferPointer { PCM.chunk($0, sampleRate: 16_000) }
    #expect(chunk.format == .int16)
    #expect(chunk.channels == 1)
    #expect(chunk.sampleRate == 16_000)
    #expect(chunk.pcm.count == 640)
    #expect(abs(PCM.duration(of: chunk) - 0.02) < 1e-9)
}
