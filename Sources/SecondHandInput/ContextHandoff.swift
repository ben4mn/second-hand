import CoreGraphics
import Foundation
import SecondHandCore
import Synchronization

/// One Accessibility lookup per command, where nothing can have changed the target.
///
/// The agent looks up the element under a command's target for its safety review, then
/// hands the command to Hands, whose gate looks again right before it posts. Wired
/// through a handoff, the gate reuses the agent's lookup instead, only when all of these
/// hold:
/// - it was for the same screen point;
/// - it started at most `maxAgeMs` (50 ms) before the gate check (a safety-model call or
///   a wait for the user takes longer, and the agent looks up again after one);
/// - no real user input arrived since it started (`InputArbiter.lastUserInputAt`);
/// - Hands posted no input of its own from `agentQuietMs` (1 s) before it started until
///   the gate check (`InputExecutor.lastPostedAt`). The agent's own Tab can move focus to
///   a password field a moment later, so a lookup taken right after the agent's input is
///   never reused;
/// - no gate check used it yet (each lookup serves one).
///
/// So in the whole window from a second before the lookup to the gate check, neither
/// Hands nor the user did anything, and the gate check comes at most 50 ms after the
/// lookup. What the lookup does not cover is a change the app makes on its own in those
/// 50 ms; the gate's own lookup would not cover such a change a few milliseconds later
/// either. In practice this reuses the lookup for the first command of a turn (the
/// screen settled and the model wrote meanwhile) and looks up afresh for commands
/// chained right after other input.
///
/// Otherwise the gate looks up afresh, as it always does without a handoff (the script
/// runner, tests).
public final class ContextHandoff: Sendable {
    /// Does the real lookups.
    public let provider: any ActionContextProvider
    /// The oldest lookup the gate may reuse.
    public let maxAgeMs: Int
    /// How long Hands must have posted nothing before a lookup for it to be reused.
    public let agentQuietMs: Int
    private let clock: any TimeSource
    private let offered = Mutex<Lookup?>(nil)

    struct Lookup {
        var point: CGPoint?
        var context: ActionContext
        /// When the lookup started.
        var at: MonotonicInstant
    }

    /// `clock` must tell the same time as the arbiter's tap events and the executor's
    /// clock (the system clock, live).
    public init(provider: any ActionContextProvider, maxAgeMs: Int = 50, agentQuietMs: Int = 1000, clock: any TimeSource = SystemTimeSource()) {
        self.provider = provider
        self.maxAgeMs = maxAgeMs
        self.agentQuietMs = agentQuietMs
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
    /// `userInputAt`: the user's newest input; `agentInputAt`: Hands' newest post.
    func take(at point: CGPoint?, userInputAt: MonotonicInstant?, agentInputAt: MonotonicInstant?) -> ActionContext? {
        let now = clock.now()
        let maxAge = UInt64(max(0, maxAgeMs)) * 1_000_000
        let quiet = UInt64(max(0, agentQuietMs)) * 1_000_000
        return offered.withLock { offer in
            defer { offer = nil }
            guard let l = offer, l.point == point, now >= l.at, now.nanoseconds - l.at.nanoseconds <= maxAge else { return nil }
            if let input = userInputAt, input >= l.at { return nil }
            if let posted = agentInputAt, posted.nanoseconds &+ quiet >= l.at.nanoseconds { return nil }
            return l.context
        }
    }
}

private struct AgentSide: ActionContextProvider {
    let handoff: ContextHandoff
    func context(at screenPoint: CGPoint?) async -> ActionContext { await handoff.lookUp(at: screenPoint) }
}
