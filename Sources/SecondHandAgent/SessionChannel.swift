import SecondHandCore
import SecondHandProtocol

/// Owns the single consumer of one session's `events` and serializes turns on it, so
/// the actor's streaming turn and a role call that falls back to the actor session
/// never read each other's events.
actor SessionChannel {
    let session: any ModelSession
    private var iterator: AsyncStream<ModelEvent>.AsyncIterator
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ session: any ModelSession) {
        self.session = session
        iterator = session.events.makeAsyncIterator()
    }

    /// Waits until no turn is running on this session, then claims it.
    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the session to the next waiter, or frees it.
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    /// The next event (nil once the session closed). Never cancel a task waiting
    /// here: cancelling an `AsyncStream` consumer ends the stream for good.
    func next() async -> ModelEvent? {
        var it = iterator
        let e = await it.next(isolation: self)
        iterator = it
        return e
    }

    /// One complete turn: claims the session, sends, and collects the action text
    /// until `turnFinished`.
    func call(_ input: TurnInput) async -> RoleCallResult {
        await acquire()
        defer { release() }
        do { try await session.send(input) } catch {
            return RoleCallResult(text: "", stop: .error, error: error as? ModelError ?? ModelError(kind: .provider, message: "\(error)"))
        }
        var text = ""
        var err: ModelError?
        while let e = await next() {
            switch e {
            case .actionText(let t): text += t
            case .error(let m): err = m
            case .turnFinished(_, let r): return RoleCallResult(text: text, stop: r, error: err)
            default: break
            }
        }
        return RoleCallResult(text: text, stop: .error, error: ModelError(kind: .provider, message: "The session closed"))
    }
}

struct RoleCallResult: Sendable {
    var text: String
    var stop: StopReason
    var error: ModelError?
    var ok: Bool { stop == .completed || stop == .maxTokens }
}
