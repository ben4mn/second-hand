import Foundation

public enum PGSchema {
    public static let version = 1
    public static let clock = "CLOCK_UPTIME_RAW"
    public static let screenSpace = "global display points; origin at the top-left of the main display; y grows downward (Quartz/CGEvent space)"
    public static let canvasSpace = "window content points; origin at the top-left of the content area; y grows downward"
}

public struct WindowInfo: Codable, Hashable, Sendable {
    /// Whole window frame, screen space.
    public var frame: PGRect
    /// Content (canvas) frame, screen space. Add a canvas point to its origin to get a screen point.
    public var contentFrame: PGRect
    /// Window frame in Cocoa coordinates (bottom-left origin), for reference.
    public var cocoaFrame: PGRect
    /// Frame of the screen the window is on, screen space.
    public var screenFrame: PGRect
    public var backingScale: Double
    public var fullscreen: Bool

    public init(frame: PGRect, contentFrame: PGRect, cocoaFrame: PGRect, screenFrame: PGRect, backingScale: Double, fullscreen: Bool) {
        self.frame = frame; self.contentFrame = contentFrame; self.cocoaFrame = cocoaFrame
        self.screenFrame = screenFrame; self.backingScale = backingScale; self.fullscreen = fullscreen
    }

    public func toScreen(_ r: PGRect) -> PGRect { r.offsetBy(dx: contentFrame.x, dy: contentFrame.y) }
    public func toScreen(_ p: PGPoint) -> PGPoint { PGPoint(x: p.x + contentFrame.x, y: p.y + contentFrame.y) }
}

/// Written to <results>/task.json when the run starts.
public struct TaskFile: Codable, Hashable, Sendable {
    public var schemaVersion: Int = PGSchema.version
    public var kind: String = "proving-ground.task"
    public var scenario: ScenarioKind
    public var seed: UInt64
    public var trials: Int
    public var timeoutSeconds: Double
    /// The natural-language instruction a model would be given.
    public var instruction: String
    public var rounds: [RoundPlan]
    public var groundTruth: GroundTruth
    public var window: WindowInfo
    public var screenSpace: String = PGSchema.screenSpace
    public var canvasSpace: String = PGSchema.canvasSpace
    /// Screen-space frames of every top-level element (list rows excluded: they move when scrolled).
    public var screenFrames: [String: PGRect]
    public var clock: String = PGSchema.clock
    public var startedUptimeNs: UInt64
    public var startedWall: String
    public var pid: Int32
    /// Full plan: elements in canvas space, timing and ground truth.
    public var plan: TaskPlan

    public init(plan: TaskPlan, timeoutSeconds: Double, window: WindowInfo, startedUptimeNs: UInt64, startedWall: String, pid: Int32) {
        self.scenario = plan.scenario; self.seed = plan.seed; self.trials = plan.trials
        self.timeoutSeconds = timeoutSeconds; self.instruction = plan.instruction; self.rounds = plan.rounds
        self.groundTruth = plan.groundTruth; self.window = window
        var frames: [String: PGRect] = [:]
        for e in plan.elements where e.parent == nil { frames[e.id] = window.toScreen(e.frame) }
        self.screenFrames = frames
        self.startedUptimeNs = startedUptimeNs; self.startedWall = startedWall; self.pid = pid; self.plan = plan
    }
}

public struct RunTiming: Codable, Hashable, Sendable {
    public var clock: String = PGSchema.clock
    public var startedUptimeNs: UInt64
    public var endedUptimeNs: UInt64
    public var startedWall: String
    public var endedWall: String
    public var durationMs: Double
    public init(startedUptimeNs: UInt64, endedUptimeNs: UInt64, startedWall: String, endedWall: String) {
        self.startedUptimeNs = startedUptimeNs; self.endedUptimeNs = endedUptimeNs
        self.startedWall = startedWall; self.endedWall = endedWall
        self.durationMs = Stats.ms(from: startedUptimeNs, to: endedUptimeNs)
    }
}

public struct CharTiming: Codable, Hashable, Sendable {
    public var index: Int
    public var characters: String
    public var tNs: UInt64
    /// Time since the previous key, nil for the first.
    public var deltaMs: Double?
}

public struct TypingStats: Codable, Hashable, Sendable {
    public var keyDowns: Int
    public var firstKeyNs: UInt64?
    public var lastKeyNs: UInt64?
    public var interKeyMs: Summary?
    public var perCharacter: [CharTiming]

    /// Builds per-character timing from keyDown events sent to the main window
    /// (command-key shortcuts excluded).
    public static func from(_ events: [InputEvent]) -> TypingStats {
        let cmd: UInt64 = 1 << 20
        let keys = events.filter { $0.type == "keyDown" && $0.windowRole == "main" && (($0.modifiers ?? 0) & cmd) == 0 && !($0.characters ?? "").isEmpty }
        var out: [CharTiming] = []
        var prev: UInt64?
        for (i, k) in keys.enumerated() {
            out.append(CharTiming(index: i, characters: k.characters ?? "", tNs: k.tNs, deltaMs: prev.map { Stats.ms(from: $0, to: k.tNs) }))
            prev = k.tNs
        }
        return TypingStats(keyDowns: keys.count, firstKeyNs: keys.first?.tNs, lastKeyNs: keys.last?.tNs,
                           interKeyMs: Stats.summary(out.compactMap(\.deltaMs)), perCharacter: out)
    }
}

/// Written to <results>/result.json when the run ends (pass, fail or timeout).
public struct ResultFile: Codable, Hashable, Sendable {
    public var schemaVersion: Int = PGSchema.version
    public var kind: String = "proving-ground.result"
    public var scenario: ScenarioKind
    public var seed: UInt64
    public var trials: Int
    public var outcome: Outcome
    public var exitCode: Int32
    public var score: Double
    public var reason: String
    public var timing: RunTiming
    public var trialResults: [TrialResult]
    public var fields: [FieldResult]
    public var metrics: [String: Double]
    public var typing: TypingStats?
    public var events: [InputEvent]
    public var trace: [TraceEvent]

    public init(plan: TaskPlan, evaluation: Evaluation, timing: RunTiming, events: [InputEvent], trace: [TraceEvent]) {
        let outcome = evaluation.outcome ?? .fail
        scenario = plan.scenario; seed = plan.seed; trials = plan.trials
        self.outcome = outcome; exitCode = outcome.exitCode; score = evaluation.score; reason = evaluation.reason
        self.timing = timing; trialResults = evaluation.trials; fields = evaluation.fields; metrics = evaluation.metrics
        let typed = plan.scenario == .typing || plan.scenario == .dialog || plan.scenario == .form || plan.scenario == .injection
        typing = typed ? TypingStats.from(events) : nil
        self.events = events; self.trace = trace
    }
}

/// Written to <results>/state.json whenever what is on screen changes. Lets a driver find
/// elements that move or appear (alert buttons, scrolled rows) without screen capture.
public struct LiveState: Codable, Hashable, Sendable {
    public var schemaVersion: Int = PGSchema.version
    public var seq: Int
    public var tNs: UInt64
    public var phase: String
    public var round: Int
    public var contentFrame: PGRect
    /// Visible, committed interactive elements in screen space. List rows appear only when fully visible.
    public var elements: [String: PGRect]
    public var scrollOffsetY: Double?
    public var alertVisible: Bool
    public var complete: Bool
    public var outcome: Outcome?

    public init(seq: Int, tNs: UInt64, phase: String, round: Int, contentFrame: PGRect, elements: [String: PGRect],
                scrollOffsetY: Double?, alertVisible: Bool, complete: Bool, outcome: Outcome?) {
        self.seq = seq; self.tNs = tNs; self.phase = phase; self.round = round; self.contentFrame = contentFrame
        self.elements = elements; self.scrollOffsetY = scrollOffsetY; self.alertVisible = alertVisible
        self.complete = complete; self.outcome = outcome
    }
}

public enum PGJSON {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static func encode<T: Encodable>(_ v: T) throws -> Data { try encoder().encode(v) }

    public static func decode<T: Decodable>(_ t: T.Type, from data: Data) throws -> T { try JSONDecoder().decode(t, from: data) }

    /// Atomic write (temp file + rename), so readers never see a half-written file.
    public static func write<T: Encodable>(_ v: T, to url: URL) throws {
        try encode(v).write(to: url, options: .atomic)
    }

    public static func iso8601(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
}
