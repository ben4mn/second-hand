import Foundation

/// Identifies one captured screen frame. Every model command is tied to the
/// frame it was issued against, so the client can tell when the screen moved on.
public struct FrameID: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UInt64

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public var next: FrameID { FrameID(rawValue &+ 1) }

    public static func < (lhs: FrameID, rhs: FrameID) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String { "f\(rawValue)" }
}

/// Hands out monotonically increasing frame IDs. Safe to share across tasks.
public final class FrameIDGenerator: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64

    public init(start: UInt64 = 0) {
        current = start
    }

    public func next() -> FrameID {
        lock.lock()
        defer { lock.unlock() }
        current &+= 1
        return FrameID(current)
    }
}
