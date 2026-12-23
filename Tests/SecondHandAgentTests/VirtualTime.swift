import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing

// Virtual-time fakes for the agent loop. Every wait (model streaming, executor work,
// screen animation, settle detection, the loop's own sleeps) goes through one
// `VirtualClock`, which jumps to the next deadline whenever all tasks are blocked.
// Timings asserted in tests are virtual, so they do not depend on machine speed.

/// A virtual clock. `startAutoAdvance()` moves time forward to the earliest sleeper
/// whenever nothing has touched the clock for a few real milliseconds.
final class VirtualClock: AgentClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 1_000_000_000
    private var sleepers: [UInt64: (deadline: UInt64, cont: CheckedContinuation<Void, Error>)] = [:]
    private var cancelled: Set<UInt64> = []
    private var nextID: UInt64 = 0
    private var activity: UInt64 = 0
    private var driverRunning = false
    /// While set, time does not move on its own (`freeze`).
    private var frozen = false

    func now() -> MonotonicInstant {
        lock.lock(); defer { lock.unlock() }
        activity &+= 1 // a task reading the time is running: not quiet yet
        return MonotonicInstant(nanoseconds: current)
    }

    var nowMs: Double { Double(now().nanoseconds) / 1_000_000 }

    func ms(since start: MonotonicInstant) -> Double { now().seconds(since: start) * 1000 }

    func sleep(nanoseconds: UInt64) async throws {
        if nanoseconds == 0 {
            await Task.yield()
            try Task.checkCancellation()
            return
        }
        let id: UInt64 = lock.withLock { nextID += 1; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled.remove(id) != nil {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                sleepers[id] = (current &+ nanoseconds, cont)
                activity &+= 1
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let s = sleepers.removeValue(forKey: id)
            if s == nil { cancelled.insert(id) }
            activity &+= 1
            lock.unlock()
            s?.cont.resume(throwing: CancellationError())
        }
    }

    func sleep(ms: Int) async throws { try await sleep(nanoseconds: UInt64(ms) * 1_000_000) }

    /// Moves time to the earliest deadline and wakes everyone due.
    func advanceToNext() {
        lock.lock()
        guard let next = sleepers.values.map(\.deadline).min() else { lock.unlock(); return }
        current = max(current, next)
        let due = sleepers.filter { $0.value.deadline <= current }.sorted { $0.value.deadline < $1.value.deadline || ($0.value.deadline == $1.value.deadline && $0.key < $1.key) }
        for (id, _) in due { sleepers[id] = nil }
        activity &+= 1
        lock.unlock()
        for (_, s) in due { s.cont.resume() }
    }

    /// Pending sleepers' deadlines relative to now, in ms (for diagnostics).
    var debugSleepers: [Double] {
        lock.lock(); defer { lock.unlock() }
        return sleepers.values.map { Double($0.deadline &- current) / 1_000_000 }.sorted()
    }

    private var snapshot: (activity: UInt64, sleepers: Int) {
        lock.lock(); defer { lock.unlock() }
        return (activity, frozen ? 0 : sleepers.count)
    }

    /// Time stands still until `thaw`, however long everyone sleeps: a test can act at one
    /// virtual moment (give a request while the loop waits for one) without racing the driver.
    func freeze() { lock.withLock { frozen = true } }

    func thaw() { lock.withLock { frozen = false; activity &+= 1 } }

    /// Advances time whenever the system is quiet: the clock saw no activity for
    /// `stablePolls` real-time polls and someone is sleeping. The driver runs on its
    /// own thread, outside the Swift concurrency pool, so a busy or narrow pool on a
    /// small CI runner cannot starve it.
    func startAutoAdvance(stablePolls: Int = VirtualClock.defaultStablePolls) {
        let started: Bool = lock.withLock {
            if driverRunning { return false }
            driverRunning = true
            return true
        }
        guard started else { return }
        let poll = VirtualClock.pollNanoseconds
        let thread = Thread { [weak self] in
            var stable = 0
            var last: UInt64 = .max
            while true {
                Thread.sleep(forTimeInterval: Double(poll) / 1_000_000_000)
                guard let self, self.isDriving else { return }
                let s = self.snapshot
                if s.activity == last, s.sleepers > 0 { stable += 1 } else { stable = 0 }
                last = s.activity
                if stable >= stablePolls {
                    stable = 0
                    self.advanceToNext()
                }
            }
        }
        thread.name = "VirtualClock driver"
        thread.start()
    }

    private var isDriving: Bool { lock.withLock { driverRunning } }

    /// Quiet polls before time jumps. Slow CI machines need a longer quiet window, or
    /// time can jump while a woken task is still waiting for a thread.
    static let defaultStablePolls = Int(ProcessInfo.processInfo.environment["SH_VCLOCK_POLLS"] ?? "") ?? 5
    static let pollNanoseconds: UInt64 = ProcessInfo.processInfo.environment["CI"] == nil ? 1_000_000 : 3_000_000

    func stopAutoAdvance() {
        lock.withLock { driverRunning = false }
    }
}

// MARK: - Model

/// A scripted model on virtual time. Each step waits `afterMs` from the previous one. It can take
/// its newest turn back (`TurnRetracting`) unless made with `canRetract` false.
actor VirtualModel: ModelSession, TurnRetracting {
    struct Step: Sendable {
        var event: ModelEvent
        var afterMs: Int
    }

    nonisolated let capabilities: ProviderCapabilities
    nonisolated let events: AsyncStream<ModelEvent>
    private let continuation: AsyncStream<ModelEvent>.Continuation
    private let clock: VirtualClock
    private var turns: [[Step]]
    private var playback: Task<Void, Never>?
    private var active = false
    private(set) var started = false
    private(set) var sent: [TurnInput] = []
    private(set) var sentAt: [MonotonicInstant] = []
    private(set) var finishedAt: [MonotonicInstant] = []
    private(set) var finishReasons: [StopReason] = []
    private(set) var interrupts = 0
    /// What to reply once the script runs out (nil: an empty turn).
    var fallback: [Step]?
    /// The inputs of the turns the model remembers: every `send` but those taken back.
    private(set) var history: [TurnInput] = []
    /// Turns taken back.
    private(set) var retractions = 0
    private var retractable = false
    nonisolated let canRetract: Bool

    init(clock: VirtualClock, turns: [[Step]], capabilities: ProviderCapabilities = ProviderCapabilities(maxImageLongSide: 1440),
         canRetract: Bool = true) {
        self.clock = clock
        self.turns = turns
        self.capabilities = capabilities
        self.canRetract = canRetract
        (events, continuation) = AsyncStream.makeStream()
    }

    /// A turn: first line after `ttftMs`, then one line every `msPerLine`, each split in
    /// two chunks to exercise line reassembly.
    static func turn(ttftMs: Int = 700, msPerLine: Int = 100, _ lines: [String]) -> [Step] {
        var steps: [Step] = []
        for (i, line) in lines.enumerated() {
            let text = line + "\n"
            let cut = text.index(text.startIndex, offsetBy: text.count / 2)
            steps.append(Step(event: .actionText(String(text[..<cut])), afterMs: i == 0 ? ttftMs : msPerLine / 2))
            steps.append(Step(event: .actionText(String(text[cut...])), afterMs: i == 0 ? 0 : msPerLine - msPerLine / 2))
        }
        return steps
    }

    static func reply(_ text: String, ttftMs: Int = 300) -> [Step] { [Step(event: .actionText(text), afterMs: ttftMs)] }

    func setFallback(_ steps: [Step]?) { fallback = steps }

    func start(_ config: SessionConfig) async throws { started = true }

    func send(_ input: TurnInput) async throws {
        precondition(!active, "send during an open turn")
        sent.append(input)
        history.append(input)
        retractable = true
        sentAt.append(clock.now())
        let steps = turns.isEmpty ? (fallback ?? []) : turns.removeFirst()
        active = true
        playback = Task { await self.play(steps) }
    }

    private func play(_ steps: [Step]) async {
        var out = 0
        for s in steps {
            if s.afterMs > 0 { do { try await clock.sleep(ms: s.afterMs) } catch { return } }
            guard active, !Task.isCancelled else { return }
            if case .turnFinished(let u, let r) = s.event { finish(r, requestsSent: u.requestsSent); return }
            if case .actionText(let t) = s.event { out += t.count }
            continuation.yield(s.event)
        }
        finish(.completed, outputTokens: out / 4)
    }

    /// `requestsSent`: the copies a scripted `.turnFinished` says went out (hedged requests).
    private func finish(_ reason: StopReason, outputTokens: Int = 0, requestsSent: Int = 1) {
        guard active else { return }
        active = false
        finishedAt.append(clock.now())
        finishReasons.append(reason)
        continuation.yield(.turnFinished(TokenUsage(inputTokens: 100, outputTokens: outputTokens, requestsSent: requestsSent), reason))
    }

    func interrupt() async {
        interrupts += 1
        guard active else { return }
        playback?.cancel()
        finish(.interrupted)
    }

    func close() async {
        playback?.cancel()
        continuation.finish()
    }

    func retractTurn() async {
        guard canRetract, retractable else { return }
        retractable = false
        retractions += 1
        history.removeLast()
        guard active else { return }
        playback?.cancel()
        finish(.interrupted)
    }
}

// MARK: - Screen

/// A screen on virtual time. `react(at:)` schedules a visible change (a frame when it
/// starts and one when its animation ends); settle and stale checks read that timeline.
final class VirtualScreen: FrameSource, @unchecked Sendable {
    let clock: VirtualClock
    let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
    let pictureSize = CGSize(width: 2880, height: 1800)
    var changeDelayMs = 50
    var animationMs = 150
    var encodeMs = 15
    /// Overrides the stale rule (default: any changed frame after `since`).
    var changeRule: (@Sendable (FrameID, CGPoint?, CGFloat, [FrameInfo]) -> Bool)?
    /// Overrides `changeDelayMs` and `animationMs` per reaction (1-based count): a frame at
    /// the delay, then one every 30 ms for the animation (0: the one frame only).
    var reactionPlan: (@Sendable (Int) -> (delayMs: Int, animationMs: Int))?

    /// Runs at the start of every encode (the first thing a turn does), with the 1-based count.
    var onEncode: (@Sendable (Int) async -> Void)?
    private var encodes = 0

    private let lock = NSLock()
    private var materialized: [FrameInfo] = []
    private var scheduled: [(at: UInt64, score: Double)] = []
    private var nextID: UInt64 = 1
    private(set) var settleCalls: [(after: FrameID?, quiet: Int, timeout: Int)] = []
    private(set) var reactions = 0

    init(clock: VirtualClock) {
        self.clock = clock
        materialized = [FrameInfo(id: FrameID(1), capturedAt: clock.now(), geometry: geometry, pictureSize: pictureSize, changeScore: 0)]
    }

    /// Schedules a visible change caused by an action that finished now.
    func react() {
        let now = clock.now().nanoseconds
        lock.withLock {
            reactions += 1
            let plan: (delayMs: Int, animationMs: Int) = reactionPlan?(reactions) ?? (changeDelayMs, animationMs)
            // A frame when the change starts, then one every 30 ms until the animation ends.
            let start = now + UInt64(plan.delayMs) * 1_000_000
            let end = start + UInt64(plan.animationMs) * 1_000_000
            var t = start
            while t < end {
                scheduled.append((t, t == start ? 0.4 : 0.1))
                t += 30_000_000
            }
            scheduled.append(plan.animationMs > 0 ? (end, 0.1) : (start, 0.4)) // no animation: the one frame
            scheduled.sort { $0.at < $1.at }
        }
    }

    /// Adds a changed frame right now (e.g. something else moved on screen).
    func changeNow() {
        lock.withLock { scheduled.append((clock.now().nanoseconds, 0.5)) }
        materialize()
    }

    @discardableResult
    private func materialize() -> [FrameInfo] {
        let now = clock.now().nanoseconds
        return lock.withLock {
            while let first = scheduled.first, first.at <= now {
                scheduled.removeFirst()
                nextID += 1
                materialized.append(FrameInfo(id: FrameID(nextID), capturedAt: MonotonicInstant(nanoseconds: first.at),
                                              geometry: geometry, pictureSize: pictureSize, changeScore: first.score))
            }
            return materialized
        }
    }

    private var nextScheduled: UInt64? { lock.withLock { scheduled.first?.at } }

    var frames: AsyncStream<FrameInfo> { AsyncStream { $0.finish() } }

    func latest() -> FrameInfo? { materialize().last }

    func frameInfo(_ id: FrameID) -> FrameInfo? { materialize().last { $0.id == id } }

    func encode(_ id: FrameID, as encoding: ImageEncoding, maxLongSide: Int?) async throws -> EncodedFrame {
        guard frameInfo(id) != nil else { throw FrameSourceError.frameUnavailable(id) }
        await onEncode?(lock.withLock { encodes += 1; return encodes })
        try? await clock.sleep(ms: encodeMs)
        var size = pictureSize
        if let m = maxLongSide, max(size.width, size.height) > CGFloat(m) {
            let k = CGFloat(m) / max(size.width, size.height)
            size = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
        }
        return EncodedFrame(frameID: id, encoding: encoding, pixelSize: size, data: Data("frame-\(id.rawValue)".utf8), encodedAt: clock.now())
    }

    func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int) async -> SettleResult {
        lock.withLock { settleCalls.append((after, minQuietMs, timeoutMs)) }
        let start = clock.now().nanoseconds
        let deadline = start + UInt64(timeoutMs) * 1_000_000
        let quiet = UInt64(minQuietMs) * 1_000_000
        while true {
            let frames = materialize()
            let now = clock.now().nanoseconds
            let changed = after.map { a in frames.contains { $0.id > a && $0.changeScore > 0 } } ?? true
            if !changed {
                guard let next = nextScheduled, next <= deadline else {
                    if deadline > now { try? await clock.sleep(nanoseconds: deadline - now) }
                    return SettleResult(frameID: latest()?.id, changed: false, timedOut: true, waitedNanoseconds: clock.now().nanoseconds - start)
                }
                try? await clock.sleep(nanoseconds: max(1, next - now))
                continue
            }
            let lastChange = frames.last { $0.changeScore > 0 }?.capturedAt.nanoseconds ?? 0
            let target = max(lastChange + quiet, now)
            if let next = nextScheduled, next <= min(target, deadline) {
                try? await clock.sleep(nanoseconds: max(1, next - now)) // more change coming first
                continue
            }
            if target > deadline {
                if deadline > now { try? await clock.sleep(nanoseconds: deadline - now) }
                return SettleResult(frameID: latest()?.id, changed: after != nil, timedOut: true, waitedNanoseconds: clock.now().nanoseconds - start)
            }
            if target > now { try? await clock.sleep(nanoseconds: target - now) }
            if materialize().count == frames.count {
                return SettleResult(frameID: latest()?.id, changed: after != nil, timedOut: false, waitedNanoseconds: clock.now().nanoseconds - start)
            }
        }
    }

    func hasChanged(since: FrameID, near: CGPoint?, radius: CGFloat) -> Bool {
        hasChanged(since: since, until: nil, near: near, radius: radius)
    }

    func hasChanged(since: FrameID, until: FrameID?, near: CGPoint?, radius: CGFloat) -> Bool {
        var frames = materialize()
        if let until { frames.removeAll { $0.id > until } }
        if let rule = changeRule { return rule(since, near, radius, frames) }
        return frames.contains { $0.id > since && $0.changeScore > 0 }
    }
}

// MARK: - Hands

/// Executes commands on virtual time and makes the screen react to input.
actor VirtualHands: ActionExecutor {
    struct Record: Sendable {
        var command: ParsedCommand
        var startedAt: MonotonicInstant
        var finishedAt: MonotonicInstant
        var outcome: ReceiptOutcome
        var mapper: CoordinateMapper
    }

    nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private let interruptContinuation: AsyncStream<UserInterrupt>.Continuation
    private let clock: VirtualClock
    private let screen: VirtualScreen?
    var pointerMs = 20
    var keyMs = 20
    var msPerChar = 5

    /// How long a pointer command takes to post (the glide and the click).
    func setPointerMs(_ ms: Int) { pointerMs = ms }
    private(set) var records: [Record] = []
    private(set) var abortReasons: [String] = []
    private var interruptAt: (seq: Int, kind: UserInterrupt.Kind, typeDeltaOnly: Bool)?
    private var interrupted = false
    private var lateEvent: UserInterrupt.Kind?
    /// Runs when a command starts executing (before its own work).
    private var onExecute: (@Sendable (ParsedCommand) async -> Void)?

    func setOnExecute(_ hook: (@Sendable (ParsedCommand) async -> Void)?) { onExecute = hook }

    /// Runs at the start of every `abortAll`, with its reason.
    private var onAbort: (@Sendable (String) async -> Void)?

    func setOnAbort(_ hook: (@Sendable (String) async -> Void)?) { onAbort = hook }

    init(clock: VirtualClock, screen: VirtualScreen?) {
        self.clock = clock
        self.screen = screen
        (userInterrupts, interruptContinuation) = AsyncStream.makeStream()
    }

    private var refused: [(command: Command, reason: String)] = []

    /// `command` is refused (blocked, with `reason`) and posts nothing.
    func refuse(_ command: Command, reason: String = "refused") { refused.append((command, reason)) }

    /// The user takes over when the command with `seq` starts.
    func interrupt(atSeq seq: Int, kind: UserInterrupt.Kind, onTypeFragment: Bool = false) {
        interruptAt = (seq, kind, onTypeFragment)
    }

    /// The command with `seq` returns `.interrupted`, but the event saying why is only
    /// published later, once the loop has already reacted to the receipt.
    func interruptWithLateEvent(atSeq seq: Int, kind: UserInterrupt.Kind) {
        interruptAt = (seq, kind, false)
        lateEvent = kind
    }

    var commands: [ParsedCommand] { records.map(\.command) }

    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        if let onExecute { await onExecute(command) }
        let start = clock.now()
        if let i = interruptAt, i.seq == command.seq, !i.typeDeltaOnly || { if case .typeDelta = command.command { true } else { false } }() {
            interruptAt = nil
            interrupted = true
            if lateEvent == nil { interruptContinuation.yield(UserInterrupt(kind: i.kind, at: start)) }
        }
        var outcome = ReceiptOutcome.ok
        if interrupted {
            outcome = .interrupted
        } else if let r = refused.first(where: { $0.command == command.command }) {
            outcome = .blocked(reason: r.reason)
        } else {
            let ms: Int
            switch command.command {
            case .type(let t): ms = command.textAlreadyStreamed ? 0 : t.count * msPerChar
            case .typeDelta(let t): ms = t.count * msPerChar
            case .key, .hold, .release: ms = keyMs
            default: ms = pointerMs
            }
            if ms > 0 { try? await clock.sleep(ms: ms) }
            if !(command.textAlreadyStreamed), screen != nil {
                switch command.command {
                case .click, .key, .type, .typeDelta, .drag, .scroll: screen?.react()
                default: break
                }
            }
        }
        let r = Receipt(seq: command.seq, outcome: outcome, startedAt: start, finishedAt: clock.now())
        records.append(Record(command: command, startedAt: start, finishedAt: r.finishedAt, outcome: outcome, mapper: mapper))
        return r
    }

    func abortAll(reason: String) async {
        if let onAbort { await onAbort(reason) }
        abortReasons.append(reason)
        interrupted = false
        if let k = lateEvent {
            lateEvent = nil
            interruptContinuation.yield(UserInterrupt(kind: k, at: clock.now()))
        }
    }

    func simulateInterrupt(_ kind: UserInterrupt.Kind) {
        interruptContinuation.yield(UserInterrupt(kind: kind, at: clock.now()))
    }
}

// MARK: - Context and audit

/// Returns a fixed context, or one per anchor point.
struct FixedContext: ActionContextProvider {
    var byDefault: ActionContext
    var at: @Sendable (CGPoint?) -> ActionContext? = { _ in nil }

    func context(at screenPoint: CGPoint?) async -> ActionContext { at(screenPoint) ?? byDefault }
}

actor MemoryAudit: AuditSink {
    private(set) var records: [AuditRecord] = []
    func record(_ record: AuditRecord) { records.append(record) }
}

/// A fully wired loop on virtual time.
struct Rig {
    let clock: VirtualClock
    let screen: VirtualScreen
    let hands: VirtualHands
    let actor: VirtualModel
    let overlay = TestOverlay()
    let audit = MemoryAudit()
    let loop: AgentLoop

    init(turns: [[VirtualModel.Step]], roles: [ModelRole: [[VirtualModel.Step]]] = [:], settings: AgentSettings = .testing,
         safety: any SafetyPolicy = DefaultSafetyPolicy(), context: ActionContext = ActionContext(frontmostBundleID: "com.apple.TextEdit"),
         contextAt: @escaping @Sendable (CGPoint?) -> ActionContext? = { _ in nil },
         actorCapabilities: ProviderCapabilities = ProviderCapabilities(maxImageLongSide: 1440), defaultWatcher: Bool = true,
         targets: (any TargetIdentifying)? = nil, elements: (any ElementSource)? = nil, launcher: (any AppLauncher)? = nil,
         actorCanRetract: Bool = true, configure: (VirtualClock, VirtualScreen) -> Void = { _, _ in }) {
        clock = VirtualClock()
        screen = VirtualScreen(clock: clock)
        configure(clock, screen)
        hands = VirtualHands(clock: clock, screen: screen)
        actor = VirtualModel(clock: clock, turns: turns, capabilities: actorCapabilities, canRetract: actorCanRetract)
        var roleSessions: [ModelRole: any ModelSession] = [:]
        for (role, t) in roles { roleSessions[role] = VirtualModel(clock: clock, turns: t) }
        // With `verifyDone`, a `done` after input in the same turn is always checked: by default the watcher agrees.
        if defaultWatcher, roleSessions[.watcher] == nil {
            roleSessions[.watcher] = VirtualModel(clock: clock, turns: Array(repeating: VirtualModel.reply("YES\nthe screen shows it"), count: 40))
        }
        loop = AgentLoop(dependencies: AgentDependencies(frames: screen, executor: hands, overlay: overlay, model: actor, safety: safety,
                                                         context: FixedContext(byDefault: context, at: contextAt), clock: clock,
                                                         roles: roleSessions, audit: audit, targets: targets, launcher: launcher,
                                                         elements: elements),
                         settings: settings)
        clock.startAutoAdvance()
        // Watchdog: a run that is still going after 50 s of real time is stopped, so a
        // broken test fails instead of hanging the suite.
        Task.detached { [weak loop, clock, actor, hands, screen] in
            try? await Task.sleep(nanoseconds: 50_000_000_000)
            guard let loop else { return }
            let st = await loop.state
            if st != .idle {
                print("WATCHDOG state=\(st) now=\(clock.nowMs) sleepers=\(clock.debugSleepers) actorSent=\(await actor.sent.count) "
                      + "actorFinished=\(await actor.finishedAt.count) records=\(await hands.records.count) settles=\(screen.settleCalls.count)")
            }
            await loop.stop()
        }
    }

    func role(_ r: ModelRole) -> VirtualModel? { loop.dependencies.roles[r] as? VirtualModel }
}

/// Overlay that records drawings.
actor TestOverlay: OverlayRenderer {
    private(set) var drawn: [ParsedCommand] = []
    private(set) var intents = 0
    func draw(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        drawn.append(command)
        return Receipt(seq: command.seq, outcome: .ok, startedAt: .now(), finishedAt: .now())
    }

    func showIntent(_ command: ParsedCommand, mapper: CoordinateMapper) async { intents += 1 }
    func clear() async {}
}

extension AgentSettings {
    /// Defaults for tests: no done verification unless a test turns it on, and no quick
    /// requests (these tests drive the model path; QuickRequestLoopTests turn them on).
    static var testing: AgentSettings {
        var s = AgentSettings()
        s.verifyDone = false
        s.quickRequests = false
        s.promptMinVisibleMs = 0 // tests answer prompts at once; the rule has its own tests
        s.sessionID = "test"
        return s
    }

    /// `testing`, with the planner asked (and waited for) before the first turn.
    static var testingPlanFirst: AgentSettings {
        var s = testing
        s.planFirst = true
        return s
    }
}

/// Polls `condition` (real time) until it holds or `seconds` pass.
func eventually(_ seconds: Double = 25, _ condition: @escaping () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return await condition()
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
