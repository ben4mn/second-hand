import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol

// Virtual time for runtime tests that drive the real arbiter and executor: one clock for
// the loop, Hands and the model, which jumps ahead whenever every task is waiting.
// (A copy of the agent tests' clock and model; the two test targets cannot share code.)

/// A virtual clock. `startAutoAdvance()` moves time forward to the earliest sleeper
/// whenever nothing has touched the clock for a few real milliseconds.
final class VirtualClock: AgentClock, InputClock, @unchecked Sendable {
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

    /// Hands' sleeps run on the same virtual time.
    func sleep(seconds: Double) async { try? await sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }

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
    /// virtual moment without racing the driver.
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
    /// time can jump while a woken task is still waiting for a thread. These tests run the
    /// whole loop, Hands and the tap, with many short-lived tasks (each `untilStopped`
    /// starts one), next to the rest of the suite: at 5 polls a jump could pass a task
    /// that had not run yet and fire the stream watchdog (seen as runs that ended early).
    static let defaultStablePolls = Int(ProcessInfo.processInfo.environment["SH_VCLOCK_POLLS"] ?? "") ?? 20
    static let pollNanoseconds: UInt64 = ProcessInfo.processInfo.environment["CI"] == nil ? 1_000_000 : 3_000_000

    func stopAutoAdvance() {
        lock.withLock { driverRunning = false }
    }
}

// MARK: - Model

/// A scripted model on virtual time. Each step waits `afterMs` from the previous one.
actor VirtualModel: ModelSession {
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
    /// A model that looks: picks each turn from what it was sent (and the turn's number, from
    /// 1). Used instead of `turns` when set.
    private let respond: (@Sendable (TurnInput, Int) -> [Step])?

    init(clock: VirtualClock, turns: [[Step]], capabilities: ProviderCapabilities = ProviderCapabilities(maxImageLongSide: 1440),
         respond: (@Sendable (TurnInput, Int) -> [Step])? = nil) {
        self.respond = respond
        self.clock = clock
        self.turns = turns
        self.capabilities = capabilities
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
        sentAt.append(clock.now())
        let steps = if let respond { respond(input, sent.count) } else { turns.isEmpty ? (fallback ?? []) : turns.removeFirst() }
        active = true
        playback = Task { await self.play(steps) }
    }

    private func play(_ steps: [Step]) async {
        var out = 0
        for s in steps {
            if s.afterMs > 0 { do { try await clock.sleep(ms: s.afterMs) } catch { return } }
            guard active, !Task.isCancelled else { return }
            if case .turnFinished(_, let r) = s.event { finish(r); return }
            if case .actionText(let t) = s.event { out += t.count }
            continuation.yield(s.event)
        }
        finish(.completed, outputTokens: out / 4)
    }

    private func finish(_ reason: StopReason, outputTokens: Int = 0) {
        guard active else { return }
        active = false
        finishedAt.append(clock.now())
        finishReasons.append(reason)
        continuation.yield(.turnFinished(TokenUsage(inputTokens: 100, outputTokens: outputTokens), reason))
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
}


// MARK: - Event tap

/// The event tap, on the virtual clock: every user event and every event Hands posts
/// reaches the arbiter in order, `lagMs` after it happened (0: at once, as before).
final class VirtualTap: @unchecked Sendable {
    private let lock = NSLock()
    private let arbiter: InputArbiter
    private let clock: VirtualClock
    private var queue: [(event: TapEvent, at: UInt64)] = []
    private var lag: UInt64 = 0
    private var draining = false

    init(arbiter: InputArbiter, clock: VirtualClock) {
        self.arbiter = arbiter
        self.clock = clock
    }

    /// How late the tap delivers from now on.
    var lagMs: Int {
        get { lock.withLock { Int(lag / 1_000_000) } }
        set { lock.withLock { lag = UInt64(max(0, newValue)) * 1_000_000 } }
    }

    /// Feeds what Hands posts back into the tap, like the real one (tap-sync markers too).
    func watch(_ sink: RecordingEventSink) {
        sink.onTap { [self] e in send(TapEvent(e, type: e.type, at: clock.now())) }
    }

    func send(_ e: TapEvent) {
        let now = clock.now().nanoseconds
        lock.lock()
        if lag == 0, queue.isEmpty {
            lock.unlock()
            arbiter.observe(e)
            return
        }
        queue.append((e, now &+ lag))
        let start = !draining
        draining = true
        lock.unlock()
        if start { Task { await drain() } }
    }

    private func drain() async {
        while true {
            let next: (event: TapEvent, at: UInt64)? = lock.withLock {
                if queue.isEmpty { draining = false }
                return queue.first
            }
            guard let next else { return }
            let now = clock.now().nanoseconds
            if next.at > now { try? await clock.sleep(nanoseconds: next.at - now) }
            lock.withLock { _ = queue.removeFirst() }
            arbiter.observe(next.event)
        }
    }
}
