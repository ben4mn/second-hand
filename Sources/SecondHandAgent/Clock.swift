import Foundation
import SecondHandCore

/// A `TimeSource` that can also sleep. The loop does every timed wait through it,
/// so tests can run the loop on virtual time.
public protocol AgentClock: TimeSource {
    /// Sleeps `nanoseconds` on this clock. Throws `CancellationError` if cancelled.
    func sleep(nanoseconds: UInt64) async throws
}

extension SystemTimeSource: AgentClock {
    public func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

extension TimeSource {
    /// Sleeps on this clock if it is an `AgentClock`, otherwise on the system clock.
    func agentSleep(nanoseconds: UInt64) async throws {
        if let c = self as? any AgentClock { try await c.sleep(nanoseconds: nanoseconds) } else { try await Task.sleep(nanoseconds: nanoseconds) }
    }

    func agentSleep(ms: Int) async throws {
        try await agentSleep(nanoseconds: UInt64(max(0, ms)) * 1_000_000)
    }
}
