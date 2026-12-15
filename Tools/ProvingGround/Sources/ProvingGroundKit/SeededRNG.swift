import Foundation

/// SplitMix64. Tiny, fast and fully specified, so a seed gives the same layout on every
/// machine and every Swift version. Never use the standard library's random APIs for layout:
/// their algorithms are not guaranteed stable across releases.
public struct SeededRNG: Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform integer in a closed range, without modulo bias.
    public mutating func int(_ range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) &+ 1
        precondition(span > 0, "range too large")
        let limit = UInt64.max - (UInt64.max % span)
        var r = next()
        while r >= limit { r = next() }
        return range.lowerBound + Int(r % span)
    }

    /// Uniform integer in 0...max(0, upper). Handy for jitter where the slack may be zero.
    public mutating func slack(_ upper: Double) -> Double {
        Double(int(0...max(0, Int(upper.rounded(.down)))))
    }

    public mutating func unit() -> Double { Double(next() >> 11) * 0x1.0p-53 }

    public mutating func bool() -> Bool { next() & 1 == 1 }

    public mutating func pick<T>(_ items: [T]) -> T {
        precondition(!items.isEmpty)
        return items[int(0...(items.count - 1))]
    }

    public mutating func shuffled<T>(_ items: [T]) -> [T] {
        var a = items
        guard a.count > 1 else { return a }
        for i in stride(from: a.count - 1, to: 0, by: -1) {
            let j = int(0...i)
            a.swapAt(i, j)
        }
        return a
    }
}
