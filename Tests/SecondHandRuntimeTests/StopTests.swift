import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// Stopping is a safety promise: it must end the run and release everything quickly even
// if no model ever answers. Found on Proving Ground, where a stop during the check of
// `done` waited for a slow local watcher.

enum StopPhase: String, CaseIterable, Sendable {
    case waitingOnActor, waitingOnWatcher, waitingOnPlanner, waitingOnSafety, midTyping, longWait, waitChange, paused
}

@Test(.timeLimit(.minutes(3)), arguments: StopPhase.allCases)
func stopEndsTheRunWhenNoModelEverReplies(_ phase: StopPhase) async throws {
    let hold = "hold shift\n"
    let long = String(repeating: "abcdefghij", count: 400)
    let opening = switch phase {
    case .waitingOnActor, .paused: hold
    case .waitingOnWatcher, .waitingOnPlanner: ""
    case .waitingOnSafety: hold + "click 3,3\n"
    case .midTyping: hold + "type \"\(long)\"\n"
    case .longWait: hold + "wait 10000\n"
    case .waitChange: hold + "wait-change 10000\n"
    }
    let hands = HoldingHands()
    let env = FakeEnvironment(turns: [[.action(hold + "done \"x\"\n")]], executor: hands,
                              policy: phase == .waitingOnSafety ? ConfirmClicksPolicy() : AllowAllPolicy())
    let silent = SilentSession(), actor = SilentSession(opening: opening)
    for role in [ModelRole.watcher, .planner, .safety] { env.overrides[role] = silent }
    if phase != .waitingOnWatcher { env.overrides[.actor] = actor }
    var settings = testAgentSettings()
    settings.verifyDone = true
    settings.planning = phase == .waitingOnPlanner ? .auto : .never
    settings.planFirst = phase == .waitingOnPlanner
    settings.roleTimeoutMs = 600_000
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: env, options: SessionOptions(agent: settings))
    let rec = EventRecorder(session)
    async let outcome = session.run(task: "x")

    switch phase {
    case .waitingOnWatcher, .waitingOnPlanner, .waitingOnSafety:
        #expect(await eventually { silent.sends == 1 })
    case .midTyping:
        #expect(await eventually { await hands.typed.count >= 8 })
    case .waitingOnActor, .longWait, .waitChange, .paused:
        #expect(await eventually { await !hands.held.isEmpty })
        try await Task.sleep(for: .milliseconds(50))
    }
    if phase == .paused {
        await hands.userTakesOver(.mouse)
        // A silent model cannot end its turn, so the pause may still be pending here.
        _ = await rec.waitFor(ticks: 50) { $0.isPaused }
    }

    let start = ContinuousClock.now
    await session.stop()
    let released = ContinuousClock.now - start
    #expect(await hands.held.isEmpty, "everything is released when stop returns")
    let executed = await hands.executed.count
    #expect(await outcome == .stopped)
    let took = ContinuousClock.now - start
    print("[stop] \(phase.rawValue): released \(released), ended \(took)")
    // Releasing input is the promise, so it is checked strictly everywhere. Ending the run
    // needs free threads: a shared CI runner gets more room, still far below the 600 s role
    // timeout that a stop must not wait for.
    #expect(released < .seconds(1), "\(phase) released after \(released)")
    let limit: Duration = ProcessInfo.processInfo.environment["CI"] == nil ? .seconds(2.5) : .seconds(60)
    #expect(took < limit, "\(phase) took \(took)")
    try await Task.sleep(for: .milliseconds(100))
    #expect(await hands.executed.count == executed, "no command reached the executor after stop returned")
    #expect(await env.log.calls.contains("releaseInput"))
}

/// The same during the check of `done`, from the keyboard.
@Test(.timeLimit(.minutes(3)))
func doubleEscapeDuringTheDoneCheckStops() async {
    let hands = HoldingHands()
    let env = FakeEnvironment(turns: [[.action("done \"x\"\n")]], executor: hands)
    let silent = SilentSession()
    env.overrides[.watcher] = silent
    var settings = testAgentSettings()
    settings.verifyDone = true
    settings.roleTimeoutMs = 600_000
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: env, options: SessionOptions(agent: settings))
    _ = EventRecorder(session)
    async let outcome = session.run(task: "x")
    #expect(await eventually { silent.sends == 1 })
    await hands.userTakesOver(.doubleEscape)
    #expect(await outcome == .stopped)
}

/// A model that hangs and ignores `interrupt` after a `hold`: the stall still ends the
/// turn (after the grace) and nothing stays pressed.
@Test(.timeLimit(.minutes(3)))
func aStallOnAHungModelEndsTheTurnAndReleases() async throws {
    let hands = HoldingHands()
    let env = FakeEnvironment(turns: [], executor: hands)
    env.overrides[.actor] = SilentSession(opening: "hold shift\n")
    var settings = testAgentSettings()
    settings.firstByteTimeoutMs = 300
    settings.streamIdleTimeoutMs = 300
    let session = makeSession(env, policy: .end, agent: settings)
    _ = EventRecorder(session)
    let outcome = await session.run(task: "x")
    #expect(outcome == .failed("The model stopped sending for 0.3 s"))
    #expect(await hands.held.isEmpty)
}
