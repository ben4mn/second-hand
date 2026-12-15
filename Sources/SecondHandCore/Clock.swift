import Foundation

/// A monotonic timestamp in nanoseconds, suitable for latency measurement.
public struct MonotonicInstant: Hashable, Comparable, Sendable {
    public let nanoseconds: UInt64

    public init(nanoseconds: UInt64) {
        self.nanoseconds = nanoseconds
    }

    public static func now() -> MonotonicInstant {
        MonotonicInstant(nanoseconds: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    }

    public static func < (lhs: MonotonicInstant, rhs: MonotonicInstant) -> Bool {
        lhs.nanoseconds < rhs.nanoseconds
    }

    /// Seconds elapsed from `earlier` to `self` (negative if `earlier` is later).
    public func seconds(since earlier: MonotonicInstant) -> Double {
        (Double(nanoseconds) - Double(earlier.nanoseconds)) / 1_000_000_000
    }
}

/// Abstracts "now" so timing code can be tested with a fake clock.
public protocol TimeSource: Sendable {
    func now() -> MonotonicInstant
}

public struct SystemTimeSource: TimeSource {
    public init() {}
    public func now() -> MonotonicInstant { .now() }
}

/// A manually advanced clock for tests.
public final class ManualTimeSource: TimeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64

    public init(nanoseconds: UInt64 = 0) {
        current = nanoseconds
    }

    public func now() -> MonotonicInstant {
        lock.lock()
        defer { lock.unlock() }
        return MonotonicInstant(nanoseconds: current)
    }

    public func advance(seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        current &+= UInt64(seconds * 1_000_000_000)
    }
}
