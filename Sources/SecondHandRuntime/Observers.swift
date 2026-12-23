import SecondHandCore
import SecondHandSafety
import Synchronization

/// Wraps the real executor: reports each command before it runs, and lets the session
/// pause the loop by injecting an interrupt into the same stream the user's real input
/// arrives on (the loop treats both the same way: abort the turn, release, pause).
actor ObservingExecutor: ActionExecutor {
    nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private nonisolated let continuation: AsyncStream<UserInterrupt>.Continuation
    private nonisolated let forwarder: Task<Void, Never>
    let inner: any ActionExecutor
    private let emit: @Sendable (SessionEvent) -> Void
    private var pauseLatched = false

    init(inner: any ActionExecutor, emit: @escaping @Sendable (SessionEvent) -> Void) {
        self.inner = inner
        self.emit = emit
        let (stream, cont) = AsyncStream<UserInterrupt>.makeStream(bufferingPolicy: .bufferingNewest(64))
        userInterrupts = stream
        continuation = cont
        let source = inner.userInterrupts
        forwarder = Task {
            for await i in source { cont.yield(i) }
        }
    }

    func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        if pauseLatched {
            let now = MonotonicInstant.now()
            return Receipt(seq: command.seq, outcome: .interrupted, startedAt: now, finishedAt: now)
        }
        emit(.command(command))
        return await inner.execute(command, mapper: mapper)
    }

    func abortAll(reason: String) async {
        await inner.abortAll(reason: reason)
    }

    func shutOff(reason: String) async {
        await inner.shutOff(reason: reason)
    }

    /// Stops what is running and tells the loop to pause, as if the user took over.
    func requestPause() async {
        pauseLatched = true
        await inner.abortAll(reason: "paused")
        continuation.yield(UserInterrupt(kind: .keyboard, at: .now()))
    }

    func clearPause() { pauseLatched = false }

    func finish() {
        forwarder.cancel()
        continuation.finish()
    }
}

/// Reports overlay commands; drawing goes to the real overlay.
final class ObservingOverlay: OverlayRenderer {
    let inner: any OverlayRenderer
    private let emit: @Sendable (SessionEvent) -> Void

    init(inner: any OverlayRenderer, emit: @escaping @Sendable (SessionEvent) -> Void) {
        self.inner = inner
        self.emit = emit
    }

    func draw(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        emit(.command(command))
        return await inner.draw(command, mapper: mapper)
    }

    func showIntent(_ command: ParsedCommand, mapper: CoordinateMapper) async {
        await inner.showIntent(command, mapper: mapper)
    }

    func clear() async { await inner.clear() }
}

/// Passes each audit record on (to nothing when the run has no audit log) and keeps the app
/// the newest one reached (`AuditRecord.bundleID`, the owner of what the input reached, else
/// the app in front). A pause because another app came to the front names that app: the
/// command the last-moment check refused is audited before the loop pauses.
final class ObservingAudit: AuditSink {
    let inner: (any AuditSink)?
    private let last = Mutex<String?>(nil)

    init(inner: (any AuditSink)?) { self.inner = inner }

    func record(_ record: AuditRecord) async {
        if let id = record.bundleID, !id.isEmpty { last.withLock { $0 = id } }
        await inner?.record(record)
    }

    /// The bundle id of the app the newest command with an owner reached, nil before any.
    var lastBundleID: String? { last.withLock { $0 } }
}

/// An overlay that draws nothing (CLI `--no-overlay`, headless runs).
public final class NullOverlay: OverlayRenderer {
    public init() {}
    public func draw(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        let now = MonotonicInstant.now()
        return Receipt(seq: command.seq, outcome: .ok, startedAt: now, finishedAt: now)
    }
    public func clear() async {}
}
