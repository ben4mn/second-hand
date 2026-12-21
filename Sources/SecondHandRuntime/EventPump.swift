import Foundation
import Synchronization

/// Carries a session's events to a UI on the main actor. Events the HUD ignores (per-
/// token thoughts, receipts, latency) are dropped before they leave the session's task,
/// and the rest arrive in batches, in order, at most once per `interval` (about 30
/// times a second by default). Nothing the HUD uses is lost: when the stream ends,
/// the last batch (with `.finished`) is still delivered.
public enum SessionEventPump {
    public static let defaultInterval: Duration = .milliseconds(33)

    @discardableResult
    public static func start(_ events: AsyncStream<SessionEvent>, interval: Duration = defaultInterval,
                             deliver: @escaping @MainActor @Sendable ([SessionEvent]) -> Void) -> Task<Void, Never> {
        let buffer = EventBuffer(interval: interval)
        return Task.detached {
            for await event in events where HUDState.shows(event) {
                guard let delay = buffer.add(event) else { continue } // a flush is already on its way
                Task { @MainActor in
                    if delay > .zero { try? await Task.sleep(for: delay) }
                    let batch = buffer.take()
                    if !batch.isEmpty { deliver(batch) }
                }
            }
        }
    }
}

/// Events waiting for the main actor, and when they last went.
final class EventBuffer: Sendable {
    private struct State {
        var events: [SessionEvent] = []
        var flushPending = false
        var lastFlush: ContinuousClock.Instant?
    }

    let interval: Duration
    private let state = Mutex(State())

    init(interval: Duration) { self.interval = interval }

    /// Adds an event. Returns how long to wait before flushing when a flush must be
    /// scheduled now, or nil when one is already pending (it will carry this event).
    func add(_ event: SessionEvent, now: ContinuousClock.Instant = .now) -> Duration? {
        state.withLock { s in
            s.events.append(event)
            guard !s.flushPending else { return nil }
            s.flushPending = true
            guard let last = s.lastFlush else { return .zero }
            let due = last + interval
            return due > now ? now.duration(to: due) : .zero
        }
    }

    /// Everything waiting, oldest first. Ends the pending flush.
    func take(now: ContinuousClock.Instant = .now) -> [SessionEvent] {
        state.withLock { s in
            let out = s.events
            s.events = []
            s.flushPending = false
            s.lastFlush = now
            return out
        }
    }
}
