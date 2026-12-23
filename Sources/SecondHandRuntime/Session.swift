import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandSafety
import Synchronization

/// What the session does when the agent loop pauses.
public enum PausePolicy: Hashable, Sendable {
    /// Wait for `resume(note:)` or `stop()` (the app: "Paused, you took over. Resume?").
    case waitForUser
    /// End the run: a user takeover counts as stopped, an error as failed (the CLI).
    case end
}

/// Options for one run.
public struct SessionOptions: Sendable {
    public var agent: AgentSettings
    public var pausePolicy: PausePolicy
    /// A measured readiness check for this setup, if the user ran one.
    public var measured: ReadinessCheckResult?
    /// Longest wait for the first screen frame after capture starts.
    public var firstFrameTimeoutMs: Int

    public init(agent: AgentSettings = AgentSettings(), pausePolicy: PausePolicy = .waitForUser,
                measured: ReadinessCheckResult? = nil, firstFrameTimeoutMs: Int = 5000) {
        self.agent = agent
        self.pausePolicy = pausePolicy
        self.measured = measured
        self.firstFrameTimeoutMs = firstFrameTimeoutMs
    }
}

/// Runs one task end to end: readiness gate, components, model sessions, the agent
/// loop, pause/resume, confirmations, and a teardown that always runs.
///
/// One `Session` per task. Follow it on `events` (single consumer); `.finished` is
/// always last and the stream ends after it.
///
/// With `AgentSettings.staysOpenAfterDone` (in `SessionOptions.agent`) one use is one
/// conversation: after each `done` the session reports the request (`.requestFinished`)
/// and waits for the next one (`.waitingForNextRequest`; give it with `submitRequest`, or by
/// voice), with the same model sessions and capture. `run` returns once, at the end of the
/// conversation (`endConversation`, `stop` while waiting, a double Escape, the end words or
/// the idle limit), as `.done` with the last request's result; teardown runs once, then.
public actor Session {
    public nonisolated let events: AsyncStream<SessionEvent>
    private nonisolated let continuation: AsyncStream<SessionEvent>.Continuation
    public nonisolated let setup: ModelSetup
    private let environment: any SessionEnvironment
    private let catalog: ModelCatalog
    private let options: SessionOptions

    private var used = false
    /// Building the components and the loop, once (`warmUp` or `run`).
    private var warming: Task<WarmResult, Never>?
    private var warmReadiness: SetupReadiness?
    private var warmRunAnyway = false
    private var components: SessionComponents?
    private var hands: ObservingExecutor?
    /// The audit sink the loop writes to, which keeps the app the newest command reached.
    private var auditTrail: ObservingAudit?
    private var loop: AgentLoop?
    private var forwarders: [Task<Void, Never>] = []
    private nonisolated let activity = ActivityCounter()
    private var teardownDone = false
    /// A task was handed to the loop (a discarded warm session has no latency to report).
    private var ranTask = false
    /// The last utterance voice reported, so an answer that repeats it counts as spoken.
    private var lastUtterance: (text: String, at: ContinuousClock.Instant)?
    /// When `run` was called (system clock), for the task stages.
    private var requestedAt: MonotonicInstant?
    /// Run requested → components up and the first frame ready.
    private var startupNanoseconds: UInt64 = 0

    private enum StopCause { case user, timeout }
    private var stopCause: StopCause?
    private var pauseRequested = false
    private var pauseWait: CheckedContinuation<PauseDecision, Never>?
    /// Resume: the note for the model, and the user's own words (spoken) for its next turn.
    private enum PauseDecision { case resume(String?, userText: String?), stop }
    /// The timeout `run` was given, applied to each request in turn, and its timer.
    private var requestTimeout: Duration?
    private var requestTimer: Task<Void, Never>?
    /// Requests and an end of the conversation given before the loop existed: handed to it
    /// when it is built.
    private var earlyRequests: [(text: String, source: AnswerSource)] = []
    private var endRequestedEarly = false

    /// Latency of the run (empty until the loop exists).
    public private(set) var latency: AgentLatency?
    /// Tokens per role for the run.
    public nonisolated let usage = UsageMeter()
    public private(set) var outcome: SessionOutcome?
    /// True while the loop is paused and waiting for `resume` or `stop`.
    public private(set) var isPaused = false

    public init(setup: ModelSetup, catalog: ModelCatalog, environment: any SessionEnvironment, options: SessionOptions = SessionOptions()) {
        self.setup = setup
        self.catalog = catalog
        self.environment = environment
        self.options = options
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    /// The grade this session's setup gets (catalog estimate, or the measured check).
    public nonisolated func readiness() -> SetupReadiness {
        AgentReadiness.evaluate(setup, catalog: catalog, measured: options.measured)
    }

    // MARK: - Running

    /// Runs `task` to the end. `runAnyway` overrides a grade F block. `timeout` stops the
    /// run and reports `.timedOut`. After `warmUp` it uses the components built then. In a
    /// session that stays open after `done`, it runs the whole conversation, and `timeout`
    /// applies to each request: it starts again with each one and does not run while the
    /// session waits for the next. `spoken`: the utterance the task was said in (voice), for
    /// the timing log's speech fields.
    public func run(task: String, runAnyway: Bool = false, timeout: Duration? = nil, spoken: Utterance? = nil) async -> SessionOutcome {
        guard !used else { return .failed("A session runs one task; create a new one") }
        used = true
        let requested = MonotonicInstant.now()
        requestedAt = requested

        requestTimeout = timeout
        startRequestTimer()
        defer { stopRequestTimer() }

        switch await warmTask(runAnyway: runAnyway).value {
        case .blocked(let reason):
            return finish(.blockedByReadiness(reason))
        case .failed(let outcome):
            await teardown()
            return finish(outcome)
        case .ready:
            break
        }
        startupNanoseconds = Self.nanoseconds(from: requested, to: .now())
        let result = await runLoop(task: task, runAnyway: runAnyway, spoken: spoken)
        await teardown()
        return finish(result)
    }

    /// Builds everything a run needs (readiness gate, components, model sessions,
    /// capture, the agent loop) without starting a task, so voice can plan ahead while
    /// the user is still talking. True when ready. A grade F setup (without `runAnyway`)
    /// builds nothing. End an unused warm session with `discard()`.
    public func warmUp(runAnyway: Bool = false) async -> Bool {
        guard !used else { return false }
        return await warmTask(runAnyway: runAnyway).value == .ready
    }

    /// Ends a session that was warmed up but never ran: everything is torn down and the
    /// outcome is `.stopped`.
    public func discard() async {
        guard !used else { return }
        used = true
        if stopCause == nil { stopCause = .user }
        if let w = warming { _ = await w.value }
        await loop?.abandonEarlyStart() // an early `open-app` stops; an early model call is taken back
        if warming != nil { await teardown() }
        _ = finish(.stopped)
    }

    private enum WarmResult: Equatable {
        case ready
        case blocked(String)
        case failed(SessionOutcome)
    }

    private func warmTask(runAnyway: Bool) -> Task<WarmResult, Never> {
        if let w = warming { return w }
        let t = Task { await self.buildComponents(runAnyway: runAnyway) }
        warming = t
        return t
    }

    private func buildComponents(runAnyway: Bool) async -> WarmResult {
        let readiness = readiness()
        let decision = AgentReadiness.decide(readiness, runAnyway: runAnyway)
        emit(.readiness(readiness, decision))
        if case .blocked(let reason) = decision { return .blocked(reason) }
        warmReadiness = readiness
        warmRunAnyway = runAnyway
        emit(.preparing)

        var c: SessionComponents
        do {
            c = try await environment.makeComponents(for: setup)
        } catch {
            return .failed(.failed(Self.message(error)))
        }
        // Count every role's tokens (the loop itself only sees the actor's turns).
        for (role, rs) in c.sessions {
            c.sessions[role] = RoleSession(session: MeteredModelSession(rs.session, role: role, meter: usage), config: rs.config)
        }
        components = c
        if let stopped = stoppedOutcome() { return .failed(stopped) }
        // A live run compares keyboard focus before it types: without a source of element
        // identities it would not know where its typing goes, so it does not start.
        if c.live, !(c.context is any TargetIdentifying) { return .failed(.failed(Self.noFocusSource)) }
        if c.live, !(c.context is any AppLauncher) { return .failed(.failed(Self.noLauncher)) } // `open-app` needs it

        guard let actor = c.sessions[.actor] else { return .failed(.failed("The setup has no actor model")) }

        // The model sessions (key lookup, connection prewarm) start while capture starts and
        // the first frame arrives. Failures are reported in the old order: a model first (in
        // role order), then capture, then a missing first frame.
        let modelsFailed = StartFlag()
        let modelStarts = Task { [sessions = c.sessions] in await Self.start(sessions, failed: modelsFailed) }
        var captureFailure: String?
        var gotFrame = false
        do {
            try await c.lifecycle.startCapture()
            gotFrame = await waitForFirstFrame(c.frames, unless: modelsFailed)
        } catch {
            captureFailure = "Could not start screen capture: \(Self.message(error))"
        }
        if let modelFailure = await modelStarts.value { return .failed(.failed(modelFailure)) }
        if let stopped = stoppedOutcome() { return .failed(stopped) }
        if let captureFailure { return .failed(.failed(captureFailure)) }
        guard gotFrame else { return .failed(.failed("No screen frames arrived. Check the Screen Recording permission.")) }

        let emit = self.emitter
        let hands = ObservingExecutor(inner: c.executor, emit: emit)
        self.hands = hands
        var roles: [ModelRole: any ModelSession] = [:]
        for (role, rs) in c.sessions where role != .actor { roles[role] = rs.session }
        // The real Hands has an interrupt latch: keep it watching while the user answers.
        // The real Hands knows the person's input around a prompt; the loop asks it.
        let latch = (c.executor as? InputExecutor).map(InputExecutorLatch.init)
        // The audit trail keeps the app the newest command reached, so a pause because
        // another app came to the front can name it.
        let trail = ObservingAudit(inner: c.audit)
        auditTrail = trail
        // The live context also names elements by identity, for the last-moment check.
        let deps = AgentDependencies(frames: c.frames, executor: hands, overlay: ObservingOverlay(inner: c.overlay, emit: emit),
                                     model: actor.session, safety: c.safety, context: c.context, clock: c.clock,
                                     roles: roles, audit: trail, latch: latch, targets: c.context as? any TargetIdentifying,
                                     launcher: (c.context as? any AppLauncher).map { ObservingLauncher(inner: $0, emit: emit) },
                                     elements: c.elements)
        let loop = AgentLoop(dependencies: deps, settings: options.agent)
        // Requests and an end given while the session was being built, in order; the loop is
        // published only once none is left, so a later one goes straight to it.
        while !earlyRequests.isEmpty {
            let r = earlyRequests.removeFirst()
            await loop.submitRequest(r.text, source: r.source)
        }
        if endRequestedEarly { await loop.endConversation() }
        self.loop = loop
        latency = loop.latency
        startForwarding(loop)
        return .ready
    }

    /// True when one use of this session is a conversation (`AgentSettings.staysOpenAfterDone`).
    public nonisolated var staysOpen: Bool { options.agent.staysOpenAfterDone }

    private func startRequestTimer() {
        requestTimer?.cancel()
        guard let timeout = requestTimeout else { return }
        requestTimer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { await self?.stop(cause: .timeout) }
        }
    }

    private func stopRequestTimer() {
        requestTimer?.cancel()
        requestTimer = nil
    }

    private func runLoop(task: String, runAnyway: Bool, spoken: Utterance?) async -> SessionOutcome {
        if let stopped = stoppedOutcome() { return stopped }
        guard let loop, let hands else { return .failed("The session is not ready") }
        ranTask = true
        emit(.started(task: task))
        latency?.record(LatencySample(stage: .startup, nanoseconds: startupNanoseconds))
        var result = await loop.run(task: task, readiness: warmReadiness ?? readiness(), runAnyway: runAnyway || warmRunAnyway,
                                    startupNanoseconds: startupNanoseconds, spoken: spoken)
        while true {
            if let stopped = stoppedOutcome() { return stopped }
            switch result {
            case .done(let summary, let verified):
                return .done(summary: summary, verified: verified)
            case .stopped:
                return .stopped
            case .blockedByReadiness(let reason):
                return .blockedByReadiness(reason)
            case .paused(let reason):
                let info: PauseInfo
                switch reason {
                case .userInterrupt(let kind): info = pauseRequested ? .requested : .userTookOver(kind)
                case .error(let m): info = .error(m)
                // Its own pause: the words say what to do, with Resume, not an error look,
                // naming the app the agent was working in when it is known.
                case .targetChanged(let m): info = .targetChanged(LoopWording.targetChanged(m, app: targetAppName()))
                }
                pauseRequested = false
                if options.pausePolicy == .end {
                    switch info {
                    case .error(let m), .targetChanged(let m): return .failed(m) // the CLI says why it ended
                    case .userTookOver, .requested: return .stopped
                    }
                }
                await drain()
                // A stop (or the timeout) during the drain found no pause to end.
                if let stopped = stoppedOutcome() { return stopped }
                emit(.paused(info))
                // A double Escape that landed while the pause was being reported stopped the loop.
                if await loop.state == .idle { return .stopped }
                isPaused = true
                let decision = await withCheckedContinuation { pauseWait = $0 }
                isPaused = false
                switch decision {
                case .stop:
                    return .stopped
                case .resume(let note, let userText):
                    if let stopped = stoppedOutcome() { return stopped }
                    await hands.clearPause()
                    emit(.resumed)
                    result = await loop.resume(note: note ?? Self.resumeNote(info), userText: userText)
                }
            }
        }
    }

    /// The name of the app the newest command reached (`ObservingAudit`), nil when it is
    /// not known or the environment cannot name apps.
    private func targetAppName() -> String? {
        guard let id = auditTrail?.lastBundleID, let name = components?.appName else { return nil }
        return name(id)
    }

    /// What the model is told when the person resumes after `info`.
    static func resumeNote(_ info: PauseInfo) -> String? {
        switch info {
        case .userTookOver: "The user used the mouse or keyboard and has handed control back. Look at the screen again before you continue."
        case .requested: "The user paused the task and has now resumed it. Look at the screen again before you continue."
        case .error: nil
        case .targetChanged(let m) where m == AgentLoop.systemPromptMessage:
            "The user answered the macOS prompt and resumed. Look at the screen again before you continue."
        case .targetChanged: "The user brought the target back and resumed. Look at the screen again before you continue."
        }
    }

    private func stoppedOutcome() -> SessionOutcome? {
        switch stopCause {
        case .timeout: .timedOut
        case .user: .stopped
        case nil: nil
        }
    }

    /// Starts every role's session at once. The first failure in role order, or nil.
    private static func start(_ sessions: [ModelRole: RoleSession], failed: StartFlag) async -> String? {
        let errors = await withTaskGroup(of: (ModelRole, String?).self) { group in
            for (role, rs) in sessions {
                group.addTask {
                    do {
                        try await rs.session.start(rs.config)
                        return (role, nil)
                    } catch {
                        failed.set()
                        return (role, "Could not start the \(role.rawValue) model (\(rs.config.modelID)): \(message(error))")
                    }
                }
            }
            var out: [ModelRole: String] = [:]
            for await (role, e) in group { if let e { out[role] = e } }
            return out
        }
        return ModelRole.allCases.lazy.compactMap { errors[$0] }.first
    }

    /// Waits for the first frame; gives up early on a stop or once a model failed to start.
    private func waitForFirstFrame(_ frames: any FrameSource, unless failed: StartFlag) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(options.firstFrameTimeoutMs)
        while ContinuousClock.now < deadline {
            if frames.latest() != nil { return true }
            if stopCause != nil || failed.value { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return frames.latest() != nil
    }

    // MARK: - Control

    /// Stops the run: aborts input, interrupts the model, ends any wait. Safe to call
    /// at any time and more than once.
    public func stop() async {
        await stop(cause: .user)
    }

    private func stop(cause: StopCause) async {
        if staysOpen, let loop {
            switch cause {
            case .user:
                // Waiting for the next request: the conversation ends, as done.
                if await loop.endIfWaitingForNextRequest() { return }
            case .timeout:
                // The request it timed has ended in `done`; the wait for the next is not timed.
                if await loop.state == .waitingForUser(.nextRequest) { return }
            }
        }
        if stopCause == nil { stopCause = cause }
        if let w = pauseWait {
            pauseWait = nil
            w.resume(returning: .stop)
        }
        guard let loop else { return }
        // First, and for good: nothing can be typed or clicked once this returns.
        await hands?.shutOff(reason: "stopped")
        await loop.stop()
        // `AgentLoop.run` resets its stop flag when it starts. If the stop landed just
        // before that, stop it again once it is running.
        Task { [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, await self.outcome == nil else { return }
                let state = await loop.state
                if state.isActive || { if case .waitingForUser = state { true } else { false } }() {
                    await loop.stop()
                } else if state == .idle {
                    return
                }
            }
        }
    }

    /// Pauses an active run, as if the user took over. Ignored unless the agent is
    /// thinking or acting.
    public func pause() async {
        guard let loop, let hands, await loop.state.isActive else { return }
        pauseRequested = true
        await hands.requestPause()
    }

    /// Continues a paused run with a fresh frame.
    public func resume(note: String? = nil) {
        guard let w = pauseWait else { return }
        pauseWait = nil
        w.resume(returning: .resume(note, userText: nil))
    }

    // MARK: - Conversation

    /// The user's next request in a session that stays open after `done`, typed in the app
    /// (`.userInterface`) or given by code (`.programmatic`). While the session waits for the
    /// next request it starts now; while a request runs (or before `run`) it waits its turn and
    /// starts right after the `done` before it, in order. False, and nothing happens, without
    /// the option, for empty text, and once the conversation is over or ending.
    @discardableResult
    public func submitRequest(_ text: String, source: AnswerSource = .userInterface) async -> Bool {
        guard staysOpen, outcome == nil, !teardownDone else { return false }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        guard let loop else {
            guard !endRequestedEarly else { return false }
            earlyRequests.append((t, source))
            return true
        }
        return await loop.submitRequest(t, source: source)
    }

    /// Ends the conversation: while the session waits for the next request, `run` returns
    /// `.done` with the last request's result now; while a request runs (or before `run`), the
    /// session ends after the requests already given, without waiting for another.
    public func endConversation() async {
        guard staysOpen, outcome == nil else { return }
        guard let loop else {
            endRequestedEarly = true
            return
        }
        await loop.endConversation()
    }

    /// Starts the wait for the next request (`AgentSettings.nextRequestIdleMs`) again from
    /// zero: the app calls it while the pointer rests on the result or its command bar is open.
    public func restartIdleClock() async {
        await loop?.restartIdleClock()
    }

    /// In a session that stays open: resumes a run paused after the user took over, with the
    /// user's spoken words as the next turn's user text. Nothing when not paused that way.
    public func resume(withSpeech text: String) async {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard staysOpen, !words.isEmpty, let loop, case .paused(.userInterrupt(let kind)) = await loop.state,
              kind == .mouse || kind == .keyboard, let w = pauseWait else { return }
        pauseWait = nil
        w.resume(returning: .resume(nil, userText: words))
    }

    /// Approves or declines the confirmation `id` (from `.promptRequest`). Ignored unless
    /// that confirmation is the one pending. `source`: how the user answered. Pass
    /// `.userInterface` from the HUD's buttons; only that kind excuses the mouse and
    /// keyboard input during the wait (the click on Allow). Anything else, including the
    /// default, treats such input as the user taking over.
    ///
    /// Returns what became of it, which the UI may ignore: `.tooSoon` refuses an answer
    /// given in the HUD with a press within 500 ms of the previous answer (the second click
    /// of a double-click; the prompt stays up), on top of the app's own debounce.
    @discardableResult
    public func confirm(id: PromptID, approved: Bool, source: AnswerSource = .programmatic) async -> AnswerResult {
        await loop?.confirm(id: id, approved: approved, source: source) ?? .notPending
    }

    /// Answers the question `id` (from `.promptRequest`). Ignored unless that question is
    /// the one pending. `source` as for `confirm(id:approved:source:)`; a typed HUD answer
    /// is `.userInterface`.
    @discardableResult
    public func answer(id: PromptID, text: String, source: AnswerSource = .programmatic) async -> AnswerResult {
        await loop?.answer(id: id, text: text, source: source) ?? .notPending
    }

    /// Approves or declines whatever confirmation is pending, even one that replaced the
    /// prompt the user saw. Counts as answered in the HUD (`.userInterface`).
    @available(*, deprecated, message: "Pass the id from .promptRequest: confirm(id:approved:source:)")
    public func confirm(_ approved: Bool) async {
        await loop?.confirm(approved)
    }

    /// Answers whatever question is pending. Voice answers questions this way
    /// (`VoiceTarget`) right after the utterance ended (`noteVoice`): an answer that is that
    /// utterance counts as spoken, so mouse or keyboard input during the wait is a
    /// takeover. Any other answer came from the HUD (`.userInterface`).
    @available(*, deprecated, message: "Pass the id from .promptRequest: answer(id:text:source:)")
    public func answer(_ text: String) async {
        guard let loop, let id = await loop.pendingPromptID else { return }
        await loop.answer(id: id, text: text, source: idlessAnswerSource(text))
    }

    /// How an id-less answer was given: spoken if it is the utterance voice just reported,
    /// else typed in the HUD.
    func idlessAnswerSource(_ text: String) -> AnswerSource {
        let said = lastUtterance
        lastUtterance = nil
        let spoken = said.map { $0.text == text.trimmingCharacters(in: .whitespacesAndNewlines) && ContinuousClock.now - $0.at < .seconds(2) } ?? false
        return spoken ? .voice : .userInterface
    }

    /// True once a plan made ahead for a stable voice draft is ready for its run (tests).
    var isPlanReady: Bool {
        get async { await loop?.isPlanReady ?? false }
    }

    /// The agent loop's state (idle before the loop exists).
    public var agentState: AgentState {
        get async { await loop?.state ?? .idle }
    }

    // MARK: - Teardown

    /// Releases input, hides the overlay, stops capture, closes model sessions and the
    /// audit log. Every step runs even if an earlier one throws.
    private func teardown() async {
        guard !teardownDone else { return }
        teardownDone = true
        let start = MonotonicInstant.now()
        var issues: [String] = []
        if let c = components {
            let attempts: [String?] = [
                await Self.attempt("input") {
                    await c.executor.abortAll(reason: "teardown")
                    try await c.lifecycle.releaseInput()
                },
                await Self.attempt("overlay") {
                    await c.overlay.clear()
                    try await c.lifecycle.hideOverlay()
                },
                await Self.attempt("capture") { try await c.lifecycle.stopCapture() },
            ]
            issues += attempts.compactMap { $0 }
            for role in ModelRole.allCases {
                guard let rs = c.sessions[role] else { continue }
                if let i = await Self.attempt("model.\(role.rawValue)", { await rs.session.close() }) { issues.append(i) }
            }
            if let i = await Self.attempt("audit", { try await c.lifecycle.closeAudit() }) { issues.append(i) }
        }
        await drain()
        if let latency, ranTask {
            let end = MonotonicInstant.now()
            latency.record(LatencySample(stage: .teardown, from: start, to: end))
            if let requestedAt { latency.record(LatencySample(stage: .taskTotal, from: requestedAt, to: end)) }
            emit(.latency(latency.recorder.summaries()))
        }
        for f in forwarders { f.cancel() }
        forwarders = []
        await hands?.finish()
        emit(.teardown(issues: issues))
    }

    private func finish(_ outcome: SessionOutcome) -> SessionOutcome {
        self.outcome = outcome
        emit(.finished(outcome))
        continuation.finish()
        return outcome
    }

    // MARK: - Events

    private nonisolated var emitter: @Sendable (SessionEvent) -> Void {
        let cont = continuation
        let activity = activity
        return { e in
            activity.bump()
            cont.yield(e)
        }
    }

    private nonisolated func emit(_ e: SessionEvent) { emitter(e) }

    private func startForwarding(_ loop: AgentLoop) {
        let emit = emitter
        let latency = loop.latency
        forwarders.append(Task { [weak self] in
            for await s in loop.stateChanges {
                emit(.state(s))
                // A double Escape while paused stops the loop: end the pause too.
                if s == .idle { await self?.loopStoppedWhilePaused() }
            }
        })
        forwarders.append(Task { [weak self] in
            for await u in loop.updates {
                switch u {
                case .turnStarted(let n): emit(.turnStarted(n))
                case .thought(let t): emit(.thought(t))
                case .say(let s): emit(.say(s))
                case .question(let q, let id):
                    emit(.promptRequest(PromptRequest(id: id, prompt: .question(q))))
                    emit(.prompt(.question(q)))
                case .confirmationNeeded(let r, let id):
                    emit(.promptRequest(PromptRequest(id: id, prompt: .confirm(r))))
                    emit(.prompt(.confirm(r)))
                case .receipt(let r): emit(.receipt(r))
                case .warning(let w): emit(.warning(w))
                case .plan(let p): emit(.plan(p))
                case .watcher(let w): emit(.watcher(w))
                case .activity(let a): emit(.activity(a.map(SessionActivity.init)))
                case .turnFinished: emit(.latency(latency.recorder.summaries()))
                case .noCommand(let r): emit(.noCommand(r))
                case .parseIssue(let i): emit(.parseIssue(i))
                case .requestFinished(let summary, let verified):
                    await self?.stopRequestTimer()
                    emit(.requestFinished(summary: summary, verified: verified))
                case .waitingForNextRequest: emit(.waitingForNextRequest)
                case .requestStarted(let n, let text, let source):
                    await self?.startRequestTimer()
                    emit(.requestStarted(number: n, text: text, source: source))
                case .quickRequest(let n): emit(.quickRequest(turn: n))
                case .approvedByRequest(let seq): emit(.approvedByRequest(seq: seq))
                }
            }
        })
    }

    private func loopStoppedWhilePaused() {
        guard let w = pauseWait else { return }
        pauseWait = nil
        w.resume(returning: .stop)
    }

    /// Lets the forwarders catch up with everything the loop has emitted so far.
    private func drain() async {
        var last = activity.value
        var quiet = 0
        for _ in 0..<100 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
            let now = activity.value
            if now == last { quiet += 1 } else { quiet = 0; last = now }
            if quiet >= 3 { return }
        }
    }

    private static func attempt(_ name: String, _ body: @Sendable () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch {
            return "\(name): \(message(error))"
        }
    }

    private static func nanoseconds(from start: MonotonicInstant, to end: MonotonicInstant) -> UInt64 {
        end.nanoseconds >= start.nanoseconds ? end.nanoseconds - start.nanoseconds : 0
    }

    /// Why a live run without a focus source does not start.
    public static let noFocusSource = "Second Hand cannot read which element has keyboard focus, so it does not start: it would not know where its typing goes."

    /// Why a live run without an app launcher does not start.
    public static let noLauncher = "Second Hand cannot open apps here, so it does not start."

    static func message(_ error: any Error) -> String {
        if let e = error as? RuntimeError { return e.message }
        if let e = error as? ModelError { return e.message }
        return String(describing: error)
    }
}

// MARK: - Voice

extension Session: VoiceTarget {
    public func voiceMode() async -> VoiceMode {
        if outcome != nil || teardownDone { return .over }
        guard used else { return .idle }
        let state = await loop?.state ?? .idle
        return staysOpen ? .conversation(state) : .running(state)
    }

    public func takesLiveAudio() async -> Bool { liveAudioSession() != nil }

    public func pushAudio(_ chunk: AudioChunk) async {
        guard used, outcome == nil else { return }
        await liveAudioSession()?.pushAudio(chunk)
    }

    public func userStartedSpeaking() async {
        guard used else { return }
        await loop?.userStartedSpeaking()
    }

    public func userFinishedSpeaking(_ utterance: Utterance) async {
        guard used else { return }
        await loop?.userFinishedSpeaking(utterance)
    }

    /// The question pending now (voice binds its answer to it when the user starts to speak).
    public func pendingQuestionID() async -> PromptID? {
        guard used, outcome == nil, let loop, case .waitingForUser(.question) = await loop.state else { return nil }
        return await loop.pendingPromptID
    }

    /// Plans ahead for a draft task (a warm session that has not run yet).
    public func prepare(draft: String) async {
        guard !used else { return }
        await loop?.prepare(draft: draft)
    }

    /// The words so far of a request still being spoken: a warm session's first one (a stable
    /// draft also plans ahead), or the next one while the session waits for it. The loop may
    /// open the app they name and send the request's first model turn early
    /// (`AgentLoop.hearDraft`); it ignores them in any other state.
    public func hear(draft: String, stable: Bool) async {
        guard outcome == nil, !teardownDone, let loop else { return }
        if stable, !used { await loop.prepare(draft: draft) }
        await loop.hearDraft(draft, stable: stable)
    }

    public func noteVoice(_ event: VoiceEvent) async {
        guard used, outcome == nil, !event.isAudio else { return }
        if case .utteranceEnded(let u) = event {
            lastUtterance = (u.text.trimmingCharacters(in: .whitespacesAndNewlines), ContinuousClock.now)
        }
        emit(.voice(event))
    }

    /// The actor, if it is a live session that takes microphone audio.
    private func liveAudioSession() -> (any LiveModelSession)? {
        guard let actor = components?.sessions[.actor]?.session else { return nil }
        let inner = (actor as? MeteredModelSession)?.inner ?? actor
        guard let live = inner as? any LiveModelSession, live.capabilities.liveAudioIn else { return nil }
        return live
    }
}

extension SessionActivity {
    init(_ a: AgentActivity) {
        switch a {
        case .planning: self = .planning
        case .checkingResult: self = .checkingResult
        case .recovering: self = .recovering
        }
    }
}

/// Set once a model session failed to start.
final class StartFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

/// Counts emitted events, so `drain` can tell when forwarding has gone quiet.
final class ActivityCounter: Sendable {
    private let count = Mutex<UInt64>(0)
    func bump() { count.withLock { $0 &+= 1 } }
    var value: UInt64 { count.withLock { $0 } }
}
