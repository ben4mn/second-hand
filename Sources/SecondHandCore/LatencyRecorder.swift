import Foundation
import Synchronization

/// Records latencies for named stages and summarizes them over a rolling window.
/// Lives in Core so the agent (per-turn stages) and SecondHandBench share one
/// implementation.
///
/// Stage names are free-form strings ("captureToEncoded", "changeDetect", ...).
/// Each stage keeps its last `window` samples (default 512); percentiles use the
/// nearest-rank method. Thread-safe and synchronous, so it can sit on hot paths
/// (a record is one lock and one array write).
public final class LatencyRecorder: Sendable {
    public static let defaultWindow = 512

    private struct Ring {
        var values: [UInt64] = []
        var next = 0
        var total = 0
    }

    public let window: Int
    private let stages = Mutex<[String: Ring]>([:])

    public init(window: Int = LatencyRecorder.defaultWindow) {
        self.window = max(1, window)
    }

    /// Records one sample in nanoseconds.
    public func record(_ stage: String, nanoseconds: UInt64) {
        let window = self.window
        stages.withLock { all in
            var ring = all[stage] ?? Ring()
            if ring.values.count < window {
                ring.values.append(nanoseconds)
            } else {
                ring.values[ring.next] = nanoseconds
            }
            ring.next = (ring.next + 1) % window
            ring.total += 1
            all[stage] = ring
        }
    }

    /// Records the time from `start` to `end` (0 if `end` precedes `start`).
    public func record(_ stage: String, from start: MonotonicInstant, to end: MonotonicInstant = .now()) {
        record(stage, nanoseconds: end.nanoseconds >= start.nanoseconds ? end.nanoseconds - start.nanoseconds : 0)
    }

    /// Runs `body` and records how long it took.
    @discardableResult
    public func time<T>(_ stage: String, _ body: () throws -> T) rethrows -> T {
        let start = MonotonicInstant.now()
        defer { record(stage, from: start) }
        return try body()
    }

    /// Async variant of `time`.
    @discardableResult
    public func time<T>(_ stage: String, _ body: () async throws -> T) async rethrows -> T {
        let start = MonotonicInstant.now()
        defer { record(stage, from: start) }
        return try await body()
    }

    public var stageNames: [String] { stages.withLock { $0.keys.sorted() } }

    /// Samples currently in the window for `stage`, in nanoseconds (unordered).
    public func samples(_ stage: String) -> [UInt64] { stages.withLock { $0[stage]?.values ?? [] } }

    /// Nearest-rank percentile (0...100) of `stage`'s window, in milliseconds.
    public func percentile(_ p: Double, of stage: String) -> Double? {
        let sorted = samples(stage).sorted()
        return Self.percentile(p, sorted: sorted).map { Double($0) / 1_000_000 }
    }

    public func summary(_ stage: String) -> StageSummary? {
        let (values, total) = stages.withLock { ($0[stage]?.values ?? [], $0[stage]?.total ?? 0) }
        return StageSummary(stage: stage, values: values, total: total)
    }

    public func summaries() -> [StageSummary] { stageNames.compactMap(summary) }

    public func reset() { stages.withLock { $0.removeAll() } }

    /// JSON of every stage's summary, sorted by stage name.
    public func exportJSON(pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(LatencyReport(window: window, stages: summaries()))
    }

    /// Nearest-rank percentile (0...100) of already sorted values.
    public static func percentile(_ p: Double, sorted: [UInt64]) -> UInt64? {
        guard !sorted.isEmpty else { return nil }
        let clamped = min(100, max(0, p))
        let rank = Int((clamped / 100 * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

/// Percentiles of one stage over the current window, in milliseconds.
public struct StageSummary: Hashable, Sendable, Codable {
    public let stage: String
    /// Samples in the window.
    public let count: Int
    /// Samples ever recorded.
    public let total: Int
    public let minMs: Double
    public let meanMs: Double
    public let p50Ms: Double
    public let p90Ms: Double
    public let p99Ms: Double
    public let maxMs: Double

    init?(stage: String, values: [UInt64], total: Int) {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        func ms(_ v: UInt64) -> Double { Double(v) / 1_000_000 }
        self.stage = stage
        count = sorted.count
        self.total = total
        minMs = ms(sorted.first!)
        maxMs = ms(sorted.last!)
        meanMs = sorted.reduce(0.0) { $0 + ms($1) } / Double(sorted.count)
        p50Ms = ms(LatencyRecorder.percentile(50, sorted: sorted)!)
        p90Ms = ms(LatencyRecorder.percentile(90, sorted: sorted)!)
        p99Ms = ms(LatencyRecorder.percentile(99, sorted: sorted)!)
    }
}

/// The JSON export format of `LatencyRecorder`.
public struct LatencyReport: Hashable, Sendable, Codable {
    public let window: Int
    public let stages: [StageSummary]
}
