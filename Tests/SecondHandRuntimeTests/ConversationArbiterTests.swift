import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// User input wins, with the real arbiter and executor, in a session that stays open after
// `done`: off while the session waits for the next request, on again from the next request's
// first command.

/// Hands as the loop sees it, with a hook at the start of every `abortAll`.
private actor HookedHands: ActionExecutor {
    nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    let inner: InputExecutor
    private let onAbort: @Sendable (String) -> Void

    init(_ inner: InputExecutor, onAbort: @escaping @Sendable (String) -> Void) {
        self.inner = inner
        self.onAbort = onAbort
        userInterrupts = inner.userInterrupts
    }

    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt { await inner.execute(command, mapper: mapper) }

    func abortAll(reason: String) async {
        onAbort(reason)
        await inner.abortAll(reason: reason)
    }
}

@Test(.timeLimit(.minutes(1)))
func theRealArbiterIsDisarmedWhileWaitingAndArmedByTheNextRequestsFirstCommand() async throws {
    let clock = VirtualClock()
    let arbiter = InputArbiter()
    let sink = RecordingEventSink(clock: clock)
    let tap = VirtualTap(arbiter: arbiter, clock: clock)
    tap.watch(sink)
    var c = InputExecutor.Configuration()
    c.defaultSpeed = .instant
    let executor = InputExecutor(sink: sink, arbiter: arbiter, clock: clock, pointer: FixedPointerLocator(CGPoint(x: 10, y: 10)), configuration: c)
    let hands = HookedHands(executor) { reason in if reason == AgentLoop.requestDoneReason { clock.freeze() } }
    let actor = VirtualModel(clock: clock, turns: [VirtualModel.turn(["done \"opened\""]),
                                                   VirtualModel.turn(ttftMs: 300, msPerLine: 5000, ["click 10,10", "done \"clicked\""])],
                             capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
    var settings = testAgentSettings()
    settings.staysOpenAfterDone = true
    let frames = FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)])
    let loop = AgentLoop(dependencies: AgentDependencies(frames: frames, executor: hands, overlay: RecordingOverlay(), model: actor,
                                                         safety: AllowAllPolicy(), clock: clock, latch: InputExecutorLatch(executor)),
                         settings: settings)
    clock.startAutoAdvance()
    defer { clock.stopAutoAdvance() }
    let run = Task { await loop.run(task: "open notes") }
    #expect(await eventually { await loop.state == .waitingForUser(.nextRequest) })
    #expect(!arbiter.isEngaged, "user input wins is off while the session waits")
    // The person uses the Mac: nothing happens to the session.
    tap.send(TapEvent(kind: .mouseDown, location: CGPoint(x: 400, y: 300), at: clock.now()))
    tap.send(TapEvent(kind: .mouseUp, location: CGPoint(x: 400, y: 300), at: clock.now()))
    tap.send(TapEvent(kind: .keyDown, keyCode: 0, at: clock.now()))
    tap.send(TapEvent(kind: .keyUp, keyCode: 0, at: clock.now()))
    try await Task.sleep(for: .milliseconds(50))
    #expect(await loop.state == .waitingForUser(.nextRequest), "no takeover, no pause, no end")
    #expect(!arbiter.isLatched)
    #expect(await loop.submitRequest("click it"))
    clock.thaw()
    // The click runs, and the model is still writing its turn (the next line is 5 s away).
    #expect(await eventually { sink.events.contains { $0.type == .leftMouseDown } })
    #expect(arbiter.isEngaged, "armed again by the first command of the next request")
    tap.send(TapEvent(kind: .mouseMoved, location: CGPoint(x: 700, y: 40), at: clock.now()))
    #expect(await run.value == .paused(.userInterrupt(.mouse)), "the user's input wins again")
}
