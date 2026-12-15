import CoreGraphics
import Foundation
import SecondHandCore

/// Time for the executor: "now" plus sleeping. Tests use a virtual clock.
public protocol InputClock: Sendable {
    func now() -> MonotonicInstant
    func sleep(seconds: Double) async
}

public struct SystemInputClock: InputClock {
    public init() {}
    public func now() -> MonotonicInstant { .now() }
    public func sleep(seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Where the real pointer is (global points, top-left origin).
public protocol PointerLocator: Sendable {
    func current() -> CGPoint
}

public struct SystemPointerLocator: PointerLocator {
    public init() {}
    public func current() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }
}

public struct FixedPointerLocator: PointerLocator {
    public let point: CGPoint
    public init(_ point: CGPoint) { self.point = point }
    public func current() -> CGPoint { point }
}

/// A safety decision handed to the executor by the agent. The agent wraps its
/// `SafetyPolicy` (SecondHandSafety) in an `InputGate`; Hands has no policy of its own.
public enum InputGateVerdict: Hashable, Sendable {
    case allow
    case confirm(reason: String)
    case block(reason: String)
}

public typealias InputGate = @Sendable (ParsedCommand, ActionContext) -> InputGateVerdict

/// How `scroll` notches become wheel events.
public enum ScrollMode: Hashable, Sendable {
    /// One line-unit event per notch.
    case lines
    /// One pixel-unit (continuous) event per notch of `pointsPerNotch`.
    case pixels(pointsPerNotch: Int)
}
