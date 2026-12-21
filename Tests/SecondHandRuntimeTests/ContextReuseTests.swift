import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Synchronization
import Testing

// The agent loop and the real executor wired as LiveEnvironment wires them: the loop's
// Accessibility lookup for a command is handed to Hands' last check.

private final class CountingLookups: ActionContextProvider {
    private let points = Mutex<[CGPoint?]>([])
    var all: [CGPoint?] { points.withLock { $0 } }
    func context(at screenPoint: CGPoint?) async -> ActionContext {
        points.withLock { $0.append(screenPoint) }
        return ActionContext(frontmostBundleID: "com.apple.TextEdit")
    }
}

private func run(_ turn: [ScriptStep], policy: any SafetyPolicy, answer: Bool? = nil) async -> (RunOutcome, CountingLookups, RecordingEventSink) {
    let lookups = CountingLookups()
    let handoff = ContextHandoff(provider: lookups)
    let sink = RecordingEventSink()
    var c = InputExecutor.Configuration()
    c.defaultSpeed = .instant
    let gate = ExecutionGate(policy: DefaultSafetyPolicy())
    let executor = InputExecutor(sink: sink, pointer: FixedPointerLocator(.zero), gate: { command, ctx in
        if case .block(let reason) = gate.check(command, context: ctx) { return .block(reason: reason) }
        return .allow
    }, contextProvider: lookups, contextHandoff: handoff, configuration: c)
    let actor = ScriptedModelSession(turns: [turn], capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends it")]])
    try? await actor.start(SessionConfig(systemPrompt: "a", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .actor))
    try? await safety.start(SessionConfig(systemPrompt: "s", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .safety))
    let loop = AgentLoop(dependencies: AgentDependencies(frames: FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)]), executor: executor,
                                                         overlay: RecordingOverlay(), model: actor, safety: policy, context: handoff.agentProvider,
                                                         clock: SystemTimeSource(), roles: [.safety: safety]),
                         settings: testAgentSettings())
    if let answer {
        Task {
            for await s in loop.stateChanges { if case .waitingForUser(.confirmation) = s { await loop.confirmPending(answer); return } }
        }
    }
    let outcome = await loop.run(task: "x")
    return (outcome, lookups, sink)
}

@Test(.timeLimit(.minutes(1)))
func eachAnchoredCommandIsLookedUpOnce() async {
    let (outcome, lookups, sink) = await run([.action("click 100,100\n"), .action("click 200,200\n"), .action("done\n")], policy: AllowAllPolicy())
    #expect(outcome == .done(summary: "", verified: nil))
    #expect(lookups.all == [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200)], "the executor's gate reused the loop's lookups")
    #expect(sink.events.filter { $0.type == .leftMouseDown }.count == 2)
}

@Test(.timeLimit(.minutes(1)))
func aConfirmedCommandIsLookedUpAgainAfterTheWait() async {
    let (outcome, lookups, sink) = await run([.action("click 100,100\n"), .action("done\n")], policy: ConfirmClicksPolicy(), answer: true)
    #expect(outcome == .done(summary: "", verified: nil))
    #expect(lookups.all.count == 2, "one before the wait for the review, one after it for Hands' last check")
    #expect(sink.events.filter { $0.type == .leftMouseDown }.count == 1)
}
