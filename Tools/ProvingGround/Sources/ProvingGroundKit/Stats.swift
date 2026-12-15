import Foundation

public struct Summary: Codable, Hashable, Sendable {
    public var count: Int
    public var min: Double
    public var max: Double
    public var mean: Double
    public var p50: Double
    public var p90: Double
}

public enum Stats {
    /// Percentile with linear interpolation between closest ranks (rank = p * (n - 1)),
    /// the same as numpy's default. `p` is in 0...1. Returns nil for an empty input.
    public static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        let q = Swift.min(1, Swift.max(0, p))
        let rank = q * Double(s.count - 1)
        let lo = Int(rank.rounded(.down))
        let hi = Int(rank.rounded(.up))
        if lo == hi { return s[lo] }
        return s[lo] + (s[hi] - s[lo]) * (rank - Double(lo))
    }

    public static func summary(_ values: [Double]) -> Summary? {
        guard !values.isEmpty, let p50 = percentile(values, 0.5), let p90 = percentile(values, 0.9) else { return nil }
        return Summary(count: values.count, min: values.min()!, max: values.max()!,
                       mean: values.reduce(0, +) / Double(values.count), p50: p50, p90: p90)
    }

    /// Signed difference b - a in milliseconds.
    public static func ms(from a: UInt64, to b: UInt64) -> Double {
        Double(Int64(bitPattern: b &- a)) / 1_000_000
    }

    /// Levenshtein distance over extended grapheme clusters.
    public static func editDistance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = Swift.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }

    /// 1 for equal strings, down to 0.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let n = Swift.max(a.count, b.count)
        guard n > 0 else { return 1 }
        return 1 - Double(editDistance(a, b)) / Double(n)
    }
}
