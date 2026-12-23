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
// Accessibility lookup for a command is handed to Hands' last check. Hands and the handoff
// share a clock that moves only when Hands sleeps, so the 50 ms reuse window never
// depends on how fast the machine is.

/// Time for Hands and the handoff: advances only by Hands' own sleeps.
private final class StepClock: InputClock, TimeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var ns: UInt64 = 1_000_000_000_000
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(nanoseconds: ns) } }
    func sleep(seconds: Double) async {
        lock.withLock { ns &+= UInt64(max(0, seconds) * 1_000_000_000) }
        await Task.yield()
    }
}

/// Answers lookups with `before` until the app has moved focus, then with `after`.
private final class Lookups: ActionContextProvider {
    private let state = Mutex<(points: [CGPoint?], focusMoved: Bool, pending: Bool)>(([], false, false))
    let before: ActionContext
    let after: ActionContext
    init(before: ActionContext = ActionContext(frontmostBundleID: "com.apple.TextEdit"), after: ActionContext? = nil) {
        self.before = before
        self.after = after ?? before
    }
    var all: [CGPoint?] { state.withLock { $0.points } }
    /// The agent pressed Tab: the app moves focus right after the next lookup.
    func tabPosted() { state.withLock { $0.pending = true } }
    func context(at screenPoint: CGPoint?) async -> ActionContext {
        state.withLock { s in
            s.points.append(screenPoint)
            let answer = s.focusMoved ? after : before
            if s.pending { s.pending = false; s.focusMoved = true }
            return answer
        }
    }
}

/// `then`: the turns after the first (a `done` after a click waits for the next turn).
private func run(_ turn: [ScriptStep], then later: [[ScriptStep]] = [], policy: any SafetyPolicy, lookups: Lookups = Lookups(), answer: Bool? = nil)
    async -> (RunOutcome, Lookups, RecordingEventSink) {
    let clock = StepClock()
    let handoff = ContextHandoff(provider: lookups, clock: clock)
    let sink = RecordingEventSink()
    var c = InputExecutor.Configuration()
    c.defaultSpeed = .instant
    let gate = ExecutionGate(policy: DefaultSafetyPolicy())
    let executor = InputExecutor(sink: sink, clock: clock, pointer: FixedPointerLocator(.zero), gate: { command, ctx in
        if case .block(let reason) = gate.check(command, context: ctx) { return .block(reason: reason) }
        return .allow
    }, contextProvider: lookups, contextHandoff: handoff, configuration: c)
    sink.onPost { e in if e.type == .keyUp, e.keyCode == 48 { lookups.tabPosted() } } // 48: Tab
    let actor = ScriptedModelSession(turns: [turn] + later, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440))
    let safety = ScriptedModelSession(turns: [[.action("CONFIRM\nsends it")]])
    let watcher = ScriptedModelSession(turns: Array(repeating: [.action("YES\nthe screen shows it")], count: 4))
    try? await watcher.start(SessionConfig(systemPrompt: "w", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .watcher))
    try? await actor.start(SessionConfig(systemPrompt: "a", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .actor))
    try? await safety.start(SessionConfig(systemPrompt: "s", modelID: "m", apiKey: APIKeyReference(keychainAccount: "t"), role: .safety))
    let loop = AgentLoop(dependencies: AgentDependencies(frames: FakeFrameSource(frames: [FakeFrameSource.makeFrame(1)]), executor: executor,
                                                         overlay: RecordingOverlay(), model: actor, safety: policy, context: handoff.agentProvider,
                                                         clock: SystemTimeSource(), roles: [.safety: safety, .watcher: watcher]),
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
func anAnchoredCommandIsLookedUpOnce() async {
    let (outcome, lookups, sink) = await run([.action("click 100,100\n"), .action("done\n")], then: [[.action("done\n")]], policy: AllowAllPolicy())
    #expect(outcome == .done(summary: "", verified: nil))
    #expect(lookups.all == [CGPoint(x: 100, y: 100)], "the executor's gate reused the loop's lookup")
    #expect(sink.events.filter { $0.type == .leftMouseDown }.count == 1)
}

@Test(.timeLimit(.minutes(1)))
func aConfirmedCommandIsLookedUpAgainAfterTheWait() async {
    let (outcome, lookups, sink) = await run([.action("click 100,100\n"), .action("done\n")], then: [[.action("done\n")]], policy: ConfirmClicksPolicy(), answer: true)
    #expect(outcome == .done(summary: "", verified: nil))
    #expect(lookups.all == [CGPoint(x: 100, y: 100), nil, CGPoint(x: 100, y: 100)],
            "the review, the focus when the prompt was raised, and one at the last moment (which Hands' gate reuses)")
    #expect(sink.events.filter { $0.type == .leftMouseDown }.count == 1)
}

/// Review finding: `key tab` then `type`. The loop's lookup for the typing comes right
/// after the Tab, before the app has moved focus to a password field. The gate looks for
/// itself, sees the password field and refuses to type.
@Test(.timeLimit(.minutes(1)))
func typingRightAfterTabIsCheckedAgainstTheFieldThatHasFocusNow() async {
    let password = ActionContext(frontmostBundleID: "com.apple.TextEdit", targetAXRole: "AXSecureTextField", targetIsSecureTextField: true)
    let lookups = Lookups(after: password)
    let (_, _, sink) = await run([.action("key tab\n"), .action("type \"hunter2\"\n"), .action("done\n")], policy: AllowAllPolicy(), lookups: lookups)
    #expect(!sink.events.contains { !$0.unicode.isEmpty }, "nothing was typed into the password field")
}
