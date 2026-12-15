import Foundation
import SecondHandProtocol

/// Microphone loudness for the level meter.
public enum AudioLevel {
    /// Quieter than this (dBFS) shows as silence.
    public static let floorDB: Double = -55
    /// Louder than this shows as full.
    public static let topDB: Double = -10

    /// Root mean square of the samples (0 for none).
    public static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// 0 (silence) ... 1 (loud), linear in decibels between `floorDB` and `topDB`.
    public static func level(rms: Float) -> Double {
        guard rms.isFinite, rms > 0 else { return 0 }
        let db = 20 * log10(Double(rms))
        return min(1, max(0, (db - floorDB) / (topDB - floorDB)))
    }
}

/// Packing of float samples into the 16-bit PCM live sessions take.
public enum PCM {
    /// Little-endian Int16, clamped to -32767...32767.
    public static func int16Data(_ samples: UnsafeBufferPointer<Float>) -> Data {
        var out = Data(count: samples.count * 2)
        out.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for (i, s) in samples.enumerated() {
                let v = s.isFinite ? max(-1, min(1, s)) : 0
                p[i] = Int16((v * 32767).rounded()).littleEndian
            }
        }
        return out
    }

    /// Mono 16-bit chunk of `samples` at `sampleRate`.
    public static func chunk(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double) -> AudioChunk {
        AudioChunk(pcm: int16Data(samples), sampleRate: sampleRate, channels: 1, format: .int16)
    }

    /// Seconds of audio in a 16-bit chunk.
    public static func duration(of chunk: AudioChunk) -> Double {
        let bytesPerFrame = Double(chunk.channels) * (chunk.format == .int16 ? 2 : 4)
        guard chunk.sampleRate > 0, bytesPerFrame > 0 else { return 0 }
        return Double(chunk.pcm.count) / bytesPerFrame / chunk.sampleRate
    }
}
