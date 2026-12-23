import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandSafety
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

/// Records lifecycle hook calls, in order.
actor CallLog {
    private(set) var calls: [String] = []
    func add(_ s: String) { calls.append(s) }
}

struct Boom: Error, CustomStringConvertible {
    var description: String { "boom" }
}

/// A test catalog: one fast vision actor (grade A) and one blind model (grade F).
enum TestCatalog {
    static let fast = ModelChoice(provider: .anthropic, modelID: "fast-actor")
    static let blind = ModelChoice(provider: .anthropic, modelID: "blind")
    static let slow = ModelChoice(provider: .anthropic, modelID: "slow")

    static let catalog = ModelCatalog(models: [
        CatalogModel(provider: .anthropic, modelID: "fast-actor", displayName: "Fast", vision: true, firstTokenMs: 400,
                     grounding: .A, recommendedRoles: [.actor], verified: true),
        CatalogModel(provider: .anthropic, modelID: "blind", displayName: "Blind", vision: false, firstTokenMs: 400,
                     grounding: .A, recommendedRoles: [.watcher], verified: true),
        CatalogModel(provider: .anthropic, modelID: "slow", displayName: "Slow", vision: true, firstTokenMs: 4000,
                     grounding: .B, verified: true),
        CatalogModel(provider: .gemini, modelID: "live", displayName: "Live", vision: true, liveVideo: true, firstTokenMs: 400,
                     grounding: .A, verified: true, liveOnly: true),
    ], presets: [
        CatalogPreset(id: "fast", name: "Fast One", summary: "fast", setup: ModelSetup(actor: fast),
                      taskResults: TaskResults(suite: "t", passed: 10, total: 10, date: "2026-12-14", firstCommandP50Ms: 700)),
        CatalogPreset(id: "blind", name: "Blind", summary: "cannot see", setup: ModelSetup(actor: blind)),
        CatalogPreset(id: "slow", name: "Slow", summary: "slow", setup: ModelSetup(actor: slow), warning: "slow"),
        CatalogPreset(id: "live", name: "Live", summary: "live only", setup: ModelSetup(actor: ModelChoice(provider: .gemini, modelID: "live"))),
    ])

    static var fastSetup: ModelSetup { ModelSetup(actor: fast) }
    static var blindSetup: ModelSetup { ModelSetup(actor: blind) }
}

/// Fast agent settings for tests: no watcher check of `done`, no planner, and no quick
/// requests (these tests drive the model path; QuickRequestSessionTests turn them on).
func testAgentSettings(maxTurns: Int = 10) -> AgentSettings {
    var s = AgentSettings()
    s.verifyDone = false
    s.quickRequests = false
    s.planning = .never
    s.turnChangeTimeoutMs = 20
    s.turnSettleTimeoutMs = 40
    s.roleTimeoutMs = 2000
    s.maxTurns = maxTurns
    s.interruptEventGraceMs = 60_000 // the fakes always publish; never guess on a slow machine
    s.promptMinVisibleMs = 0 // tests answer prompts at once; the rule has its own tests
    s.sessionID = "test"
    return s
}

/// A policy that asks for confirmation before every click.
struct ConfirmClicksPolicy: SafetyPolicy {
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        if case .click = command.command { return .confirm(reason: "Click Send to email Pat?") }
        return .allow
    }
}

/// An executor that tracks what it holds, like Hands: `hold` presses, `release` and
/// `abortAll` let go. Typing takes a little time so a stop can land mid-type.
actor HoldingHands: ActionExecutor {
    nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private let cont: AsyncStream<UserInterrupt>.Continuation
    private(set) var held: Set<String> = []
    private(set) var typed = ""
    private(set) var executed: [Command] = []
    private(set) var abortReasons: [String] = []
    private(set) var releaseAllCount = 0

    init() { (userInterrupts, cont) = AsyncStream.makeStream() }

    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        let start = MonotonicInstant.now()
        executed.append(command.command)
        switch command.command {
        case .hold(let t): held.insert("\(t)")
        case .release(.all): held.removeAll()
        case .release(let t): held.remove("\(t)")
        case .typeDelta(let s):
            typed += s
            try? await Task.sleep(for: .milliseconds(5))
        default: break
        }
        return Receipt(seq: command.seq, outcome: .ok, startedAt: start, finishedAt: .now())
    }

    func abortAll(reason: String) async {
        abortReasons.append(reason)
        held.removeAll()
    }

    func releaseAll() { releaseAllCount += 1; held.removeAll() }

    func userTakesOver(_ kind: UserInterrupt.Kind) { cont.yield(UserInterrupt(kind: kind, at: .now())) }
}

/// Builds components from fakes and records what happened to them.
final class FakeEnvironment: SessionEnvironment, @unchecked Sendable {
    let frames: FakeFrameSource
    let executor: any ActionExecutor
    let overlay = RecordingOverlay()
    let actor: ScriptedModelSession
    let roles: [ModelRole: ScriptedModelSession]
    let policy: any SafetyPolicy
    let log = CallLog()
    let audit = MemoryAudit()
    var failing: Set<String> = []
    var makeError: (any Error)?
    /// Replaces the scripted session of a role.
    var overrides: [ModelRole: any ModelSession] = [:]
    var makeDelay: Duration = .zero
    /// Runs at the start of `startCapture`.
    var beforeCaptureStart: (@Sendable () async -> Void)?
    var actorStartError: (any Error)?
    /// The context the components carry (nil: none). One that is also an `AppLauncher` opens
    /// apps, one that is also `TargetIdentifying` names elements.
    var context: (any ActionContextProvider)?
    private let lock = NSLock()
    private var _makeCount = 0
    var makeCount: Int { lock.withLock { _makeCount } }

    init(turns: [[ScriptStep]], executor: any ActionExecutor = RecordingExecutor(), policy: any SafetyPolicy = AllowAllPolicy(),
         roles: [ModelRole: ScriptedModelSession] = [:], frames: [FrameInfo] = [FakeFrameSource.makeFrame(1)],
         actorCapabilities: ProviderCapabilities = ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440)) {
        self.frames = FakeFrameSource(frames: frames)
        self.executor = executor
        self.actor = ScriptedModelSession(turns: turns, capabilities: actorCapabilities)
        self.roles = roles
        self.policy = policy
    }

    /// The watcher when a test gives none: it says YES.
    let defaultWatcher = ScriptedModelSession(turns: Array(repeating: [.action("YES\nthe screen shows it")], count: 40))

    var recording: RecordingExecutor? { executor as? RecordingExecutor }
    var holding: HoldingHands? { executor as? HoldingHands }

    func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        lock.withLock { _makeCount += 1 }
        if makeDelay > .zero { try? await Task.sleep(for: makeDelay) }
        if let makeError { throw makeError }
        let log = self.log
        let failing = self.failing
        func hook(_ name: String) -> @Sendable () async throws -> Void {
            { await log.add(name); if failing.contains(name) { throw Boom() } }
        }
        var sessions: [ModelRole: RoleSession] = [
            .actor: RoleSession(session: actorStartError.map { FailingSession(error: $0) } ?? actor,
                                config: SessionConfig(systemPrompt: "actor", modelID: setup.actor.modelID,
                                                      apiKey: APIKeyReference(keychainAccount: "test"), role: .actor)),
        ]
        for (role, s) in roles {
            sessions[role] = RoleSession(session: s, config: SessionConfig(systemPrompt: role.rawValue, modelID: "m",
                                                                           apiKey: APIKeyReference(keychainAccount: "test"), role: role))
        }
        if sessions[.watcher] == nil, overrides[.watcher] == nil {
            // With `verifyDone`, a `done` after input in the same turn is always checked: by default the watcher agrees.
            sessions[.watcher] = RoleSession(session: defaultWatcher, config: SessionConfig(systemPrompt: "watcher", modelID: "m",
                                                                                           apiKey: APIKeyReference(keychainAccount: "test"), role: .watcher))
        }
        for (role, o) in overrides {
            sessions[role] = RoleSession(session: o, config: SessionConfig(systemPrompt: role.rawValue, modelID: "m",
                                                                           apiKey: APIKeyReference(keychainAccount: "test"), role: role))
        }
        let executor = self.executor
        return SessionComponents(
            frames: frames, executor: executor, overlay: overlay, context: context, safety: policy, audit: audit, sessions: sessions,
            lifecycle: ComponentLifecycle(
                startCapture: { [before = beforeCaptureStart, start = hook("startCapture")] in
                    await before?()
                    try await start()
                },
                releaseInput: {
                    await log.add("releaseInput")
                    if let h = executor as? HoldingHands { await h.releaseAll() }
                    if failing.contains("releaseInput") { throw Boom() }
                },
                hideOverlay: hook("hideOverlay"),
                stopCapture: hook("stopCapture"),
                closeAudit: hook("closeAudit")))
    }
}

/// An audit sink in memory.
actor MemoryAudit: AuditSink {
    private(set) var records: [AuditRecord] = []
    func record(_ record: AuditRecord) { records.append(record) }
}

/// A session whose `start` fails (bad key, unreachable server).
final class FailingSession: ModelSession, @unchecked Sendable {
    let error: any Error
    let capabilities = ProviderCapabilities()
    let events: AsyncStream<ModelEvent>
    private let cont: AsyncStream<ModelEvent>.Continuation
    private(set) var closed = false
    init(error: any Error) {
        self.error = error
        (events, cont) = AsyncStream.makeStream()
    }
    func start(_ config: SessionConfig) async throws { throw error }
    func send(_ input: TurnInput) async throws { throw error }
    func interrupt() async {}
    func close() async { closed = true; cont.finish() }
}

/// Lets `expected` callers through only once all of them have arrived (or after a long
/// backstop, for a test that is going to fail). `together` says whether they did.
actor StartBarrier {
    let expected: Int
    private var arrived = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var gaveUp = false
    private(set) var together = false

    init(expected: Int) { self.expected = expected }

    func arrive() async {
        arrived += 1
        if arrived == expected {
            together = !gaveUp // one after another, the earlier ones gave up waiting
            for w in waiters { w.resume() }
            waiters = []
            return
        }
        let backstop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            await self?.giveUp()
        }
        await withCheckedContinuation { waiters.append($0) }
        backstop.cancel()
    }

    private func giveUp() {
        gaveUp = true
        for w in waiters { w.resume() }
        waiters = []
    }
}

/// A session whose `start` first waits at `gate` (to prove starts run together).
final class GatedStartSession: ModelSession, @unchecked Sendable {
    let inner: any ModelSession
    let gate: @Sendable () async -> Void
    init(_ inner: any ModelSession, gate: @escaping @Sendable () async -> Void) {
        self.inner = inner
        self.gate = gate
    }
    var capabilities: ProviderCapabilities { inner.capabilities }
    var events: AsyncStream<ModelEvent> { inner.events }
    func start(_ config: SessionConfig) async throws {
        await gate()
        try await inner.start(config)
    }
    func send(_ input: TurnInput) async throws { try await inner.send(input) }
    func interrupt() async { await inner.interrupt() }
    func close() async { await inner.close() }
}

/// A model that says `opening` once, then never replies, never ends a turn and ignores
/// `interrupt`: a hung server.
final class SilentSession: ModelSession, @unchecked Sendable {
    let capabilities = ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1440)
    let events: AsyncStream<ModelEvent>
    private let cont: AsyncStream<ModelEvent>.Continuation
    private let opening: String
    private let lock = NSLock()
    private var _sends = 0
    var sends: Int { lock.withLock { _sends } }
    init(opening: String = "") {
        self.opening = opening
        (events, cont) = AsyncStream.makeStream()
    }
    func start(_ config: SessionConfig) async throws {}
    func send(_ input: TurnInput) async throws {
        lock.withLock { _sends += 1 }
        // In small pieces, as a server streams them, so `type` runs fragment by fragment.
        var rest = Substring(opening)
        while !rest.isEmpty { cont.yield(.actionText(String(rest.prefix(4)))); rest = rest.dropFirst(4) }
    }
    func interrupt() async {}
    func close() async { cont.finish() }
}

/// Collects a session's events in the background and lets tests wait for one.
///
/// Waits are event-driven: a waiter is resumed by the event that matches it, not by
/// polling. The backstop counts scheduler ticks, not wall time: when the machine is
/// starved (a loaded CI runner where CPU-heavy tests hold every cooperative thread),
/// the session and the backstop stall together, so a slow run is not reported as a
/// missing event. The test's `.timeLimit` stays the hard wall-clock limit.
actor EventRecorder {
    private(set) var events: [SessionEvent] = []
    private var finished = false
    private var waiters: [UInt64: Waiter] = [:]
    private var nextID: UInt64 = 0

    private struct Waiter {
        let match: @Sendable (SessionEvent) -> Bool
        let cont: CheckedContinuation<SessionEvent?, Never>
    }

    init(_ session: Session) {
        let stream = session.events
        Task { await self.consume(stream) }
    }

    private func consume(_ stream: AsyncStream<SessionEvent>) async {
        for await e in stream {
            events.append(e)
            for (id, w) in waiters where w.match(e) {
                waiters[id] = nil
                w.cont.resume(returning: e)
            }
        }
        finished = true
        for (_, w) in waiters { w.cont.resume(returning: nil) }
        waiters = [:]
    }

    var tags: [String] { events.map(\.tag) }

    /// The first event that matches, waiting for it if it has not arrived. Nil if the
    /// stream ends without one, or after `ticks` scheduler ticks of 10 ms.
    func waitFor(ticks: Int = 3000, _ match: @escaping @Sendable (SessionEvent) -> Bool) async -> SessionEvent? {
        if let e = events.first(where: match) { return e }
        if finished { return nil }
        nextID += 1
        let id = nextID
        let backstop = Task { [weak self] in
            for _ in 0..<ticks {
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { return }
            }
            await self?.expire(id)
        }
        defer { backstop.cancel() }
        return await withCheckedContinuation { waiters[id] = Waiter(match: match, cont: $0) }
    }

    private func expire(_ id: UInt64) {
        guard let w = waiters.removeValue(forKey: id) else { return }
        w.cont.resume(returning: events.first(where: w.match))
    }

    func waitUntilFinished(ticks: Int = 3000) async -> Bool {
        if finished { return true }
        return await waitFor(ticks: ticks) { $0.isFinished } != nil
    }
}

/// Polls `condition` for up to `ticks` scheduler ticks of 5 ms (not wall time; see `EventRecorder`).
func eventually(ticks: Int = 6000, _ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<ticks {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

func makeSession(_ env: FakeEnvironment, setup: ModelSetup = TestCatalog.fastSetup, policy: PausePolicy = .waitForUser,
                 agent: AgentSettings = testAgentSettings(), firstFrameTimeoutMs: Int = 20000) -> Session {
    Session(setup: setup, catalog: TestCatalog.catalog, environment: env,
            options: SessionOptions(agent: agent, pausePolicy: policy, firstFrameTimeoutMs: firstFrameTimeoutMs))
}

extension SessionEvent {
    var isFinished: Bool { if case .finished = self { true } else { false } }
    var isPaused: Bool { if case .paused = self { true } else { false } }
    var isPrompt: Bool { if case .prompt = self { true } else { false } }
}

extension AgentLoop {
    /// Approves or declines the confirmation pending now, by its id.
    @discardableResult
    func confirmPending(_ approved: Bool, source: AnswerSource = .programmatic) async -> AnswerResult {
        guard let id = pendingPromptID else { Issue.record("no prompt is pending"); return .notPending }
        return await confirm(id: id, approved: approved, source: source)
    }

    /// Answers the question pending now, by its id.
    @discardableResult
    func answerPending(_ text: String, source: AnswerSource = .programmatic) async -> AnswerResult {
        guard let id = pendingPromptID else { Issue.record("no prompt is pending"); return .notPending }
        return await answer(id: id, text: text, source: source)
    }
}

extension SessionEvent {
    /// The prompt request (prompt and id) of this event, if it is one.
    var promptRequest: PromptRequest? { if case .promptRequest(let r) = self { r } else { nil } }
}
