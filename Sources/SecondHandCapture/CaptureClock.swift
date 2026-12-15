import Foundation
import SecondHandCore
import Synchronization

/// The clock Capture uses for settle timing: reads monotonic time and sleeps until
/// a deadline. Frame timestamps and settle deadlines share this time base
/// (CLOCK_UPTIME_RAW in production).
public protocol CaptureClock: TimeSource {
    /// Suspends until `now() >= deadline`. Throws `CancellationError` if the task is cancelled.
    func sleep(until deadline: MonotonicInstant) async throws
}

/// The real clock: CLOCK_UPTIME_RAW and `Task.sleep`.
public struct SystemCaptureClock: CaptureClock {
    public init() {}

    public func now() -> MonotonicInstant { .now() }

    public func sleep(until deadline: MonotonicInstant) async throws {
        let now = MonotonicInstant.now()
        guard deadline > now else {
            try Task.checkCancellation()
            return
        }
        try await Task.sleep(nanoseconds: deadline.nanoseconds - now.nanoseconds)
    }
}

/// A clock that only moves when told to. Sleepers wake when `advance` passes their
/// deadline. For deterministic timing tests.
public final class ManualCaptureClock: CaptureClock {
    private struct Sleeper {
        let deadline: MonotonicInstant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: UInt64
        var sleepers: [UUID: Sleeper] = [:]
    }

    private let state: Mutex<State>

    public init(nanoseconds: UInt64 = 1_000_000_000) {
        state = Mutex(State(now: nanoseconds))
    }

    public func now() -> MonotonicInstant { state.withLock { MonotonicInstant(nanoseconds: $0.now) } }

    /// Deadlines of the tasks currently sleeping, sorted.
    public var pendingDeadlines: [MonotonicInstant] {
        state.withLock { $0.sleepers.values.map(\.deadline).sorted() }
    }

    public func advance(milliseconds: Double) {
        advance(nanoseconds: UInt64(milliseconds * 1_000_000))
    }

    public func advance(nanoseconds: UInt64) {
        let due: [CheckedContinuation<Void, any Error>] = state.withLock { s in
            s.now &+= nanoseconds
            let now = s.now
            let ids = s.sleepers.filter { $0.value.deadline.nanoseconds <= now }.map(\.key)
            return ids.compactMap { s.sleepers.removeValue(forKey: $0)?.continuation }
        }
        for c in due { c.resume() }
    }

    /// Advances to `instant` (no-op if it is in the past).
    public func advance(to instant: MonotonicInstant) {
        let delta = state.withLock { s in instant.nanoseconds > s.now ? instant.nanoseconds - s.now : 0 }
        advance(nanoseconds: delta)
    }

    public func sleep(until deadline: MonotonicInstant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                let resumeNow: Bool = state.withLock { s in
                    if deadline.nanoseconds <= s.now { return true }
                    s.sleepers[id] = Sleeper(deadline: deadline, continuation: c)
                    return false
                }
                if resumeNow { c.resume() }
            }
        } onCancel: {
            let c = state.withLock { $0.sleepers.removeValue(forKey: id)?.continuation }
            c?.resume(throwing: CancellationError())
        }
    }
}
