import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol

/// Whether a task may start with the current setup.
public enum StartDecision: Hashable, Sendable {
    /// Grade A or B.
    case go
    /// Grade C (or F overridden with "Run anyway"): start, but show the banner.
    case goWithWarning(String)
    /// Grade F without an override. The UI offers "Run anyway" and the recommended preset.
    case blocked(String)

    public var mayStart: Bool {
        if case .blocked = self { return false }
        return true
    }
}

/// Grades setups and gates task start. Grade F blocks a task unless the user
/// explicitly chooses "Run anyway"; C starts with a warning banner.
public enum AgentReadiness {
    /// Grade from the catalog estimate, or from a readiness check result when given.
    public static func evaluate(_ setup: ModelSetup, catalog: ModelCatalog, measured: ReadinessCheckResult? = nil) -> SetupReadiness {
        SetupGrader.grade(setup, catalog: catalog, measured: measured)
    }

    public static func decide(_ readiness: SetupReadiness?, runAnyway: Bool = false) -> StartDecision {
        guard let r = readiness else { return .go }
        let reason = r.warnings.first?.message ?? "This setup is grade \(r.grade.rawValue)"
        switch r.grade {
        case .A, .B: return .go
        case .C: return .goWithWarning(reason)
        case .F: return runAnyway ? .goWithWarning(reason) : .blocked(reason)
        }
    }
}

/// One proving-ground target: a picture, an instruction, and a hit test.
public struct ReadinessProbe: Sendable {
    public var frame: SentFrame
    /// For example `Click the blue "Save" button.`
    public var instruction: String
    /// True if a click at this raw point (in the session's coordinate space, on this
    /// frame's picture) hits the target.
    public var hitTest: @Sendable (_ point: ActionPoint, _ mapper: CoordinateMapper) -> Bool

    public init(frame: SentFrame, instruction: String, hitTest: @escaping @Sendable (ActionPoint, CoordinateMapper) -> Bool) {
        self.frame = frame
        self.instruction = instruction
        self.hitTest = hitTest
    }

    /// A probe whose target is a rectangle in global screen points.
    public static func rect(_ frame: SentFrame, instruction: String, target: CGRect) -> ReadinessProbe {
        ReadinessProbe(frame: frame, instruction: instruction) { p, m in target.contains(m.screenPoint(p)) }
    }
}

/// Supplies probes. The Proving Ground implements this.
public protocol ReadinessProbeSource: Sendable {
    func probes() async throws -> [ReadinessProbe]
}

/// Runs the readiness check against a started actor session: each probe is one turn,
/// timed from send to first token and first command, and scored on whether the first
/// pointer command hits the target.
public struct ReadinessCheckRunner: Sendable {
    public var clock: any TimeSource
    /// Longest time one probe may take before it counts as failed.
    public var probeTimeoutMs: Int

    public init(clock: any TimeSource = SystemTimeSource(), probeTimeoutMs: Int = 20_000) {
        self.clock = clock
        self.probeTimeoutMs = probeTimeoutMs
    }

    public func run(setup: ModelSetup, actor session: any ModelSession, probes: [ReadinessProbe], date: Date = Date()) async -> ReadinessCheckResult {
        let channel = SessionChannel(session)
        let space = session.capabilities.preferredCoordinates
        var firstTokenMs: [Double] = []
        var frameToCommandMs: [Double] = []
        var hits = 0, tried = 0
        var failures: [String] = []
        var sawOutput = false, sawCommand = false

        for probe in probes {
            let sentAt = clock.now()
            let timeout = Task { [clock, probeTimeoutMs] in
                try? await clock.agentSleep(ms: probeTimeoutMs)
                if !Task.isCancelled { await session.interrupt() }
            }
            await channel.acquire()
            var firstToken: MonotonicInstant?
            var firstCommand: ParsedCommand?
            var firstCommandAt: MonotonicInstant?
            var error: ModelError?
            do {
                try await session.send(TurnInput(userText: probe.instruction, frames: [probe.frame]))
                var parser = ActionStreamParser(options: .init(instantTyping: false, initialFrame: probe.frame.encoded.frameID))
                reading: while let e = await channel.next() {
                    switch e {
                    case .actionText(let t):
                        if firstToken == nil { firstToken = clock.now() }
                        sawOutput = true
                        for c in parser.feed(t) where firstCommand == nil && c.command.isInput {
                            firstCommand = c
                            firstCommandAt = clock.now()
                        }
                    case .textDelta:
                        if firstToken == nil { firstToken = clock.now() }
                    case .error(let m):
                        error = m
                    case .turnFinished:
                        for c in parser.finish() where firstCommand == nil && c.command.isInput {
                            firstCommand = c
                            firstCommandAt = clock.now()
                        }
                        break reading
                    default:
                        break
                    }
                }
            } catch {
                self.record(error as? ModelError ?? ModelError(kind: .provider, message: "\(error)"), into: &failures)
            }
            await channel.release()
            timeout.cancel()
            if let error { record(error, into: &failures) }

            if let ft = firstToken { firstTokenMs.append(ft.seconds(since: sentAt) * 1000) }
            if let c = firstCommand, let at = firstCommandAt {
                sawCommand = true
                let encode = probe.frame.encoded.encodedAt.seconds(since: probe.frame.info.capturedAt) * 1000
                frameToCommandMs.append(max(0, encode) + at.seconds(since: sentAt) * 1000)
                if let anchor = c.command.anchor {
                    tried += 1
                    let mapper = CoordinateMapper(geometry: probe.frame.info.geometry,
                                                  pictureSize: session.capabilities.modelPictureSize(for: probe.frame.encoded.pixelSize), space: space)
                    if probe.hitTest(anchor, mapper) { hits += 1 }
                }
            } else if error == nil {
                tried += 1 // answered without a usable command: a miss
            }
        }
        if !probes.isEmpty {
            if !sawOutput, failures.isEmpty { failures.append("no streamed output") }
            if sawOutput, !sawCommand { failures.append("no parseable command") }
        }
        return ReadinessCheckResult(setup: setup,
                                    actorFirstTokenP50Ms: AgentLatency.percentile(50, firstTokenMs) ?? 0,
                                    frameToFirstCommandP50Ms: AgentLatency.percentile(50, frameToCommandMs) ?? 0,
                                    groundingHits: hits, groundingTargets: tried, basicFailures: Array(Set(failures)).sorted(),
                                    measuredAt: date)
    }

    private func record(_ e: ModelError, into failures: inout [String]) {
        switch e.kind {
        case .auth: failures.append("auth error")
        case .invalidRequest where e.message.localizedCaseInsensitiveContains("image"): failures.append("no image accepted")
        case .cancelled: failures.append("timed out")
        default: break
        }
    }
}
