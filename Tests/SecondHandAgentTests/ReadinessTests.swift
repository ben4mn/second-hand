import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandAgent

private func probeFrame(_ id: UInt64, clock: VirtualClock) -> SentFrame {
    let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
    let now = clock.now()
    let info = FrameInfo(id: FrameID(id), capturedAt: now, geometry: geometry, pictureSize: CGSize(width: 2880, height: 1800), changeScore: 0)
    let encoded = EncodedFrame(frameID: FrameID(id), encoding: .jpeg(quality: 0.8), pixelSize: CGSize(width: 1440, height: 900), data: Data([1]),
                               encodedAt: MonotonicInstant(nanoseconds: now.nanoseconds + 15_000_000))
    return SentFrame(encoded: encoded, info: info)
}

private let setup = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5"))

extension AgentLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func readinessCheckMeasuresTimingAndGrounding() async {
        let clock = VirtualClock()
        clock.startAutoAdvance()
        defer { clock.stopAutoAdvance() }
        let model = VirtualModel(clock: clock, turns: [
            VirtualModel.turn(ttftMs: 400, ["click 100,100"]),
            VirtualModel.turn(ttftMs: 600, ["Looking.", "click 900,700"]),
            VirtualModel.turn(ttftMs: 800, ["say \"I cannot find it\""]),
        ])
        let target = CGRect(x: 90, y: 90, width: 20, height: 20)
        let probes = (1...3).map { ReadinessProbe.rect(probeFrame(UInt64($0), clock: clock), instruction: "Click the target.", target: target) }
        let date = Date(timeIntervalSince1970: 1_000)
        let result = await ReadinessCheckRunner(clock: clock).run(setup: setup, actor: model, probes: probes, date: date)
        #expect(result.groundingHits == 1)
        #expect(result.groundingTargets == 3, "a miss, and an answer without a command, both count")
        #expect(result.actorFirstTokenP50Ms == 600)
        #expect(result.frameToFirstCommandP50Ms >= 415 && result.frameToFirstCommandP50Ms <= 800, "\(result.frameToFirstCommandP50Ms)")
        #expect(result.basicFailures.isEmpty)
        #expect(result.measuredAt == date && result.setup == setup)
        #expect(await model.sent.map { $0.frames.count } == [1, 1, 1])
    }

    @Test(.timeLimit(.minutes(1)))
    func readinessCheckReportsBasicFailures() async {
        let clock = VirtualClock()
        clock.startAutoAdvance()
        defer { clock.stopAutoAdvance() }
        let auth = ModelError(kind: .auth, message: "bad key")
        let image = ModelError(kind: .invalidRequest, message: "this model does not accept image input")
        let model = VirtualModel(clock: clock, turns: [
            [.init(event: .error(auth), afterMs: 50), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)],
            [.init(event: .error(image), afterMs: 50), .init(event: .turnFinished(TokenUsage(), .error), afterMs: 0)],
        ])
        let probes = (1...2).map { ReadinessProbe.rect(probeFrame(UInt64($0), clock: clock), instruction: "x", target: .zero) }
        let result = await ReadinessCheckRunner(clock: clock).run(setup: setup, actor: model, probes: probes)
        #expect(result.basicFailures == ["auth error", "no image accepted"])
        #expect(result.groundingTargets == 0 && result.actorFirstTokenP50Ms == 0)

        let silent = VirtualModel(clock: clock, turns: [[]])
        let r2 = await ReadinessCheckRunner(clock: clock).run(setup: setup, actor: silent, probes: [probes[0]])
        #expect(r2.basicFailures == ["no streamed output"])

        let chatty = VirtualModel(clock: clock, turns: [VirtualModel.reply("I would click it.")])
        let r3 = await ReadinessCheckRunner(clock: clock).run(setup: setup, actor: chatty, probes: [probes[0]])
        #expect(r3.basicFailures == ["no parseable command"])
    }

    @Test(.timeLimit(.minutes(1)))
    func readinessProbeTimesOut() async {
        let clock = VirtualClock()
        clock.startAutoAdvance()
        defer { clock.stopAutoAdvance() }
        let slow = VirtualModel(clock: clock, turns: [VirtualModel.turn(ttftMs: 60_000, ["click 1,1"])])
        let p = ReadinessProbe.rect(probeFrame(1, clock: clock), instruction: "x", target: .zero)
        let start = clock.now()
        let r = await ReadinessCheckRunner(clock: clock, probeTimeoutMs: 500).run(setup: setup, actor: slow, probes: [p])
        #expect(clock.ms(since: start) < 1000)
        #expect(await slow.interrupts == 1)
        #expect(r.basicFailures == ["no streamed output"])
    }

    @Test(.timeLimit(.minutes(1))) func emptyProbeListMeansNoFailures() async {
        let r = await ReadinessCheckRunner().run(setup: setup, actor: VirtualModel(clock: VirtualClock(), turns: []), probes: [])
        #expect(r.basicFailures.isEmpty && r.groundingTargets == 0)
        #expect(StartDecision.go.mayStart && !StartDecision.blocked("x").mayStart)
    }
}
