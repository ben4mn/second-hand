import CoreGraphics
import Foundation
import SecondHandCore
import Synchronization

/// One Accessibility lookup per command, where that is safe.
///
/// The agent looks up the element under a command's target for its safety review, then
/// hands the command to Hands, whose gate looks again right before it posts. Wired
/// through a handoff, the gate reuses the agent's lookup instead, but only when all of
/// these hold:
/// - it was for the same screen point;
/// - it started at most `maxAgeMs` ago (a safety-model call or a wait for the user takes
///   longer, and the agent looks up again after one);
/// - no real user input arrived since it started (`InputArbiter.lastUserInputAt`): the
///   user may have switched apps or focused a password field;
/// - no gate check used it yet (each lookup serves one).
///
/// Otherwise the gate looks up afresh, as it always does without a handoff (the script
/// runner, tests). The blocked-app and secure-field checks therefore never act on a
/// lookup older than the gate's own would be.
public final class ContextHandoff: Sendable {
    /// Does the real lookups.
    public let provider: any ActionContextProvider
    /// The oldest lookup the gate may reuse.
    public let maxAgeMs: Int
    private let clock: any TimeSource
    private let offered = Mutex<Lookup?>(nil)

    struct Lookup {
        var point: CGPoint?
        var context: ActionContext
        /// When the lookup started.
        var at: MonotonicInstant
    }

    /// `clock` must tell the same time as the arbiter's tap events (the system clock, live).
    public init(provider: any ActionContextProvider, maxAgeMs: Int = 50, clock: any TimeSource = SystemTimeSource()) {
        self.provider = provider
        self.maxAgeMs = maxAgeMs
        self.clock = clock
    }

    /// The agent's provider: each lookup is real, and is offered to the next gate check.
    public var agentProvider: any ActionContextProvider { AgentSide(handoff: self) }

    fileprivate func lookUp(at point: CGPoint?) async -> ActionContext {
        let start = clock.now()
        let context = await provider.context(at: point)
        offered.withLock { $0 = Lookup(point: point, context: context, at: start) }
        return context
    }

    /// The agent's lookup for `point`, if the gate may use it (then it is used up).
    func take(at point: CGPoint?, userInputAt: MonotonicInstant?) -> ActionContext? {
        let now = clock.now()
        let maxAge = UInt64(max(0, maxAgeMs)) * 1_000_000
        return offered.withLock { offer in
            defer { offer = nil }
            guard let l = offer, l.point == point, now >= l.at, now.nanoseconds - l.at.nanoseconds <= maxAge else { return nil }
            if let input = userInputAt, input >= l.at { return nil }
            return l.context
        }
    }
}

private struct AgentSide: ActionContextProvider {
    let handoff: ContextHandoff
    func context(at screenPoint: CGPoint?) async -> ActionContext { await handoff.lookUp(at: screenPoint) }
}
