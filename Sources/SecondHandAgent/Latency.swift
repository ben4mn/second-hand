import SecondHandCore

/// The latency stages the agent measures on every turn. See docs/agent-loop.md.
public enum LatencyStage: String, Hashable, Sendable, CaseIterable {
    /// `FrameInfo.capturedAt` → `EncodedFrame.encodedAt`.
    case captureToEncoded
    /// `ModelSession.send` called → first `actionText`/`textDelta` event.
    case sendToFirstToken
    /// First token → first `ParsedCommand` from the parser.
    case firstTokenToFirstCommand
    /// Command parsed → its receipt's `finishedAt`.
    case commandToExecuted
    /// Receipt `finishedAt` → `SettleResult` returned for the following `wait-change`.
    case actionToSettle
}

/// One measurement.
public struct LatencySample: Hashable, Sendable {
    public let stage: LatencyStage
    public let nanoseconds: UInt64
    /// Command sequence number, when the sample belongs to one command.
    public let seq: Int?

    public init(stage: LatencyStage, nanoseconds: UInt64, seq: Int? = nil) {
        self.stage = stage
        self.nanoseconds = nanoseconds
        self.seq = seq
    }

    /// Sample from two monotonic instants (0 if `end` precedes `start`).
    public init(stage: LatencyStage, from start: MonotonicInstant, to end: MonotonicInstant, seq: Int? = nil) {
        self.init(stage: stage, nanoseconds: end.nanoseconds >= start.nanoseconds ? end.nanoseconds - start.nanoseconds : 0, seq: seq)
    }

    public var milliseconds: Double { Double(nanoseconds) / 1_000_000 }
}

/// Collects samples and summarizes them. Shared by the agent and SecondHandBench.
public actor LatencyRecorder {
    private var samples: [LatencySample] = []

    public init() {}

    public func record(_ sample: LatencySample) { samples.append(sample) }

    public func all() -> [LatencySample] { samples }

    /// Nearest-rank percentile (0...100) for a stage, in milliseconds.
    public func percentile(_ p: Double, of stage: LatencyStage) -> Double? {
        let values = samples.filter { $0.stage == stage }.map(\.milliseconds).sorted()
        guard !values.isEmpty else { return nil }
        let rank = Int((p / 100 * Double(values.count)).rounded(.up))
        return values[min(max(rank, 1), values.count) - 1]
    }

    public func reset() { samples.removeAll() }
}
