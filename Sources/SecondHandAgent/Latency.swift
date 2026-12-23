import Foundation
import SecondHandCore
import Synchronization

/// The latency stages the agent measures: on every turn, and once per task (the
/// `taskStages`). See docs/agent-loop.md.
public enum LatencyStage: String, Hashable, Sendable, CaseIterable, Codable {
    /// `FrameInfo.capturedAt` → `EncodedFrame.encodedAt`.
    case captureToEncoded
    /// `ModelSession.send` called → first `actionText`/`textDelta` event.
    case sendToFirstToken
    /// First token → first `ParsedCommand` from the parser.
    case firstTokenToFirstCommand
    /// Command parsed → its receipt's `finishedAt`.
    case commandToExecuted
    /// Receipt `finishedAt` → `SettleResult` returned for the following `wait-change`
    /// (or the settle after the turn).
    case actionToSettle
    /// Turn start (before encoding) → ready for the next turn (after the settle).
    case turnTotal
    /// The later of the turn's frame `FrameInfo.capturedAt` and the turn start → first
    /// `ParsedCommand` of the turn (the readiness headline, measured directly). A static
    /// screen's newest frame can be old; it is still current when the turn starts.
    case frameToFirstCommand

    // Task stages: what the per-turn stages leave out.

    /// The run was requested → components up and the first frame ready (the runtime).
    case startup
    /// A planner call the loop waited for: the plan before the first turn (`planFirst`) or
    /// a recovery plan.
    case plan
    /// The run was requested → the first input command is handed to Hands, leaving out
    /// time the run spent paused.
    case firstAction
    /// The watcher's check of `done`, encode included.
    case doneCheck
    /// The loop ended → input released, overlay hidden, capture and models closed (the runtime).
    case teardown
    /// The run was requested → teardown finished (the runtime).
    case taskTotal

    /// Measured on every turn.
    public static let turnStages: [LatencyStage] = [.captureToEncoded, .sendToFirstToken, .firstTokenToFirstCommand, .commandToExecuted,
                                                    .actionToSettle, .turnTotal, .frameToFirstCommand]
    /// Measured once per task (`plan` and `doneCheck` once per call).
    public static let taskStages: [LatencyStage] = [.startup, .plan, .firstAction, .doneCheck, .teardown, .taskTotal]
}

/// The task stages of a report, in milliseconds: each the sum of its samples (a task can
/// plan or check `done` more than once), nil when none was recorded.
public struct TaskLatency: Hashable, Sendable, Codable {
    public var startupMs: Double?
    public var planMs: Double?
    public var firstActionMs: Double?
    public var doneCheckMs: Double?
    public var teardownMs: Double?
    public var totalMs: Double?

    public init(startupMs: Double? = nil, planMs: Double? = nil, firstActionMs: Double? = nil, doneCheckMs: Double? = nil,
                teardownMs: Double? = nil, totalMs: Double? = nil) {
        self.startupMs = startupMs
        self.planMs = planMs
        self.firstActionMs = firstActionMs
        self.doneCheckMs = doneCheckMs
        self.teardownMs = teardownMs
        self.totalMs = totalMs
    }

    init?(_ samples: [LatencySample]) {
        func sum(_ stage: LatencyStage) -> Double? {
            let ms = samples.filter { $0.stage == stage }.map(\.milliseconds)
            return ms.isEmpty ? nil : ms.reduce(0, +)
        }
        self.init(startupMs: sum(.startup), planMs: sum(.plan), firstActionMs: sum(.firstAction), doneCheckMs: sum(.doneCheck),
                  teardownMs: sum(.teardown), totalMs: sum(.taskTotal))
        if self == TaskLatency() { return nil }
    }
}

/// One turn's element list and clicks, as numbers and booleans only: on its `turnTotal`
/// sample and its timing-log line (docs/agent-loop.md, "The timing log").
public struct TurnElementNumbers: Hashable, Sendable {
    /// The element list's read, from its start to the list being in (or given up on), in ms.
    /// Nil: the turn asked for no list (`AgentSettings.elementList` off, or no element source).
    public var elementsMs: Double?
    /// Elements in the list sent with the picture. 0: the read gave none, came too late, or
    /// none lay on the picture. Nil: no list was asked for.
    public var elementsCount: Int?
    /// The read stopped at its time budget or element cap. Nil: no snapshot came.
    public var elementsTruncated: Bool?
    /// Elements the read found that the list could show, before the cut, and of them those
    /// the cut left out (`ElementSnapshot.seen`, `.dropped`). Nil: no snapshot came. On the
    /// timing-log line only.
    public var elementsSeen: Int?
    public var elementsDropped: Int?
    /// Clicks on listed elements (`click "Label"`, `click eN`) that found their element and ran.
    public var elementClicks: Int
    /// Of `elementClicks`, those whose element was picked by its label (`click "Label"`, or
    /// `click eN "Label"`).
    public var labelClicks: Int
    /// Clicks by coordinates, or where the pointer is, that ran.
    public var pointClicks: Int

    public init(elementsMs: Double? = nil, elementsCount: Int? = nil, elementsTruncated: Bool? = nil, elementClicks: Int = 0, labelClicks: Int = 0,
                pointClicks: Int = 0, elementsSeen: Int? = nil, elementsDropped: Int? = nil) {
        self.elementsMs = elementsMs
        self.elementsCount = elementsCount
        self.elementsTruncated = elementsTruncated
        self.elementsSeen = elementsSeen
        self.elementsDropped = elementsDropped
        self.elementClicks = elementClicks
        self.labelClicks = labelClicks
        self.pointClicks = pointClicks
    }
}

/// One measurement.
public struct LatencySample: Hashable, Sendable, Codable {
    public let stage: LatencyStage
    public let nanoseconds: UInt64
    /// Command sequence number, when the sample belongs to one command.
    public let seq: Int?
    /// Turn number (1-based), when known.
    public let turn: Int?
    /// On a `turnTotal` sample: copies of the actor request sent for the turn, 1 to 3
    /// (`TokenUsage.requestsSent`). Nil on every other stage, and when the turn's model reply
    /// did not end.
    public let requestsSent: Int?
    /// On a `turnTotal` sample: the turn's element list and clicks (`TurnElementNumbers`).
    /// Nil on every other stage.
    public let elementsMs: Double?
    public let elementsCount: Int?
    public let elementsTruncated: Bool?
    public let elementClicks: Int?
    public let labelClicks: Int?
    public let pointClicks: Int?

    public init(stage: LatencyStage, nanoseconds: UInt64, seq: Int? = nil, turn: Int? = nil, requestsSent: Int? = nil,
                elements: TurnElementNumbers? = nil) {
        self.stage = stage
        self.nanoseconds = nanoseconds
        self.seq = seq
        self.turn = turn
        self.requestsSent = requestsSent
        elementsMs = elements?.elementsMs
        elementsCount = elements?.elementsCount
        elementsTruncated = elements?.elementsTruncated
        elementClicks = elements?.elementClicks
        labelClicks = elements?.labelClicks
        pointClicks = elements?.pointClicks
    }

    /// Sample from two monotonic instants (0 if `end` precedes `start`).
    public init(stage: LatencyStage, from start: MonotonicInstant, to end: MonotonicInstant, seq: Int? = nil, turn: Int? = nil,
                requestsSent: Int? = nil, elements: TurnElementNumbers? = nil) {
        self.init(stage: stage, nanoseconds: end.nanoseconds >= start.nanoseconds ? end.nanoseconds - start.nanoseconds : 0, seq: seq, turn: turn,
                  requestsSent: requestsSent, elements: elements)
    }

    public var milliseconds: Double { Double(nanoseconds) / 1_000_000 }
}

/// The agent's latency export: Core's per-stage summaries plus every sample with
/// its command and turn, and free-form labels.
public struct AgentLatencyReport: Hashable, Sendable, Codable {
    public var version: Int
    /// Free-form labels, e.g. `mode: streaming`, `model: ...`.
    public var metadata: [String: String]
    /// Rolling window of the underlying `LatencyRecorder`.
    public var window: Int
    /// Summary per stage, keyed by `LatencyStage.rawValue`.
    public var summary: [String: StageSummary]
    public var samples: [Sample]
    /// The task stages summed up (nil in reports written before they existed, or when no
    /// task stage was recorded).
    public var task: TaskLatency?

    public struct Sample: Hashable, Sendable, Codable {
        public var stage: LatencyStage
        public var ms: Double
        public var seq: Int?
        public var turn: Int?
        /// `LatencySample.requestsSent`: on `turnTotal` only; absent otherwise and in older reports.
        public var requestsSent: Int?
        /// `LatencySample`'s element numbers: on `turnTotal` only; absent otherwise and in older
        /// reports (`elementsMs`, `elementsCount` and `elementsTruncated` also when not known).
        public var elementsMs: Double?
        public var elementsCount: Int?
        public var elementsTruncated: Bool?
        public var elementClicks: Int?
        public var labelClicks: Int?
        public var pointClicks: Int?
    }
}

/// Per-turn latency for the agent. Statistics come from Core's `LatencyRecorder`
/// (shared with SecondHandBench); this adds which command and turn each sample
/// belongs to, for the JSON export.
public final class AgentLatency: Sendable {
    /// The shared recorder, keyed by `LatencyStage.rawValue`.
    public let recorder: LatencyRecorder
    private let trail = Mutex<[LatencySample]>([])

    public init(window: Int = LatencyRecorder.defaultWindow) {
        recorder = LatencyRecorder(window: window)
    }

    public func record(_ sample: LatencySample) {
        recorder.record(sample.stage.rawValue, nanoseconds: sample.nanoseconds)
        let window = recorder.window * LatencyStage.allCases.count
        trail.withLock {
            $0.append(sample)
            if $0.count > window { $0.removeFirst($0.count - window) }
        }
    }

    /// Samples in recording order (bounded by the recorder's window per stage).
    public func all() -> [LatencySample] { trail.withLock { $0 } }

    /// Nearest-rank percentile (0...100) for a stage, in milliseconds.
    public func percentile(_ p: Double, of stage: LatencyStage) -> Double? { recorder.percentile(p, of: stage.rawValue) }

    public func reset() {
        recorder.reset()
        trail.withLock { $0.removeAll() }
    }

    /// 2: task stages (`LatencyStage.taskStages`) and `task`. Version 1 reports still decode.
    public static let reportVersion = 2

    public func report(metadata: [String: String] = [:]) -> AgentLatencyReport {
        var summary: [String: StageSummary] = [:]
        for s in recorder.summaries() { summary[s.stage] = s }
        let samples = all()
        return AgentLatencyReport(version: Self.reportVersion, metadata: metadata, window: recorder.window, summary: summary,
                                  samples: samples.map { .init(stage: $0.stage, ms: $0.milliseconds, seq: $0.seq, turn: $0.turn,
                                                               requestsSent: $0.requestsSent, elementsMs: $0.elementsMs,
                                                               elementsCount: $0.elementsCount, elementsTruncated: $0.elementsTruncated,
                                                               elementClicks: $0.elementClicks, labelClicks: $0.labelClicks,
                                                               pointClicks: $0.pointClicks) },
                                  task: TaskLatency(samples))
    }

    /// The report as pretty, key-sorted JSON.
    public func exportJSON(metadata: [String: String] = [:]) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(report(metadata: metadata))
    }

    /// Nearest-rank percentile of millisecond values (helper for one-off lists).
    static func percentile(_ p: Double, _ ms: [Double]) -> Double? {
        LatencyRecorder.percentile(p, sorted: ms.map { UInt64(max(0, $0) * 1_000_000) }.sorted()).map { Double($0) / 1_000_000 }
    }
}
