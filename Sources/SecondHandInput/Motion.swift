import CoreGraphics
import Foundation
import SecondHandCore

/// One pointer position along a glide, `at` seconds after it starts.
public struct MotionStep: Hashable, Sendable {
    public let point: CGPoint
    public let at: Double
}

/// Pointer glide timing.
///
/// Duration is log-scaled with distance and calibrated so that a 600 pt move takes
/// `600 / speed` seconds (fast: 5200 pt/s ≈ 115 ms, smooth: 2600 pt/s ≈ 231 ms):
///
///     duration(d) = (600 / speed) * ln(1 + d / knee) / ln(1 + 600 / knee)
///
/// clamped to `[minDuration, maxDurationFactor * 600 / speed]`. Short moves stay
/// visible, long ones do not drag on. Steps run at `stepRate` Hz, at least `minSteps`,
/// with ease-in-out, and the last step lands exactly on the target.
public struct MotionProfile: Hashable, Sendable {
    public var fastSpeed: Double = 5200
    public var smoothSpeed: Double = 2600
    public var calibrationDistance: Double = 600
    public var knee: Double = 100
    public var minDuration: Double = 0.016
    public var maxDurationFactor: Double = 2.5
    public var stepRate: Double = 120
    public var minSteps: Int = 6

    public init() {}

    /// Points per second for a speed (`instant` is infinite).
    public func speed(_ s: MoveSpeed) -> Double {
        switch s {
        case .instant: .infinity
        case .fast: fastSpeed
        case .smooth: smoothSpeed
        }
    }

    /// Glide duration in seconds.
    public func duration(distance: Double, speed s: MoveSpeed) -> Double {
        guard s != .instant, distance >= 0.5 else { return 0 }
        let base = calibrationDistance / speed(s)
        let scaled = base * log1p(distance / knee) / log1p(calibrationDistance / knee)
        return min(max(scaled, minDuration), base * maxDurationFactor)
    }

    /// The timeline of a glide. `instant` (or no distance) is one step at 0.
    public func steps(from: CGPoint, to: CGPoint, speed s: MoveSpeed) -> [MotionStep] {
        let d = hypot(to.x - from.x, to.y - from.y)
        let total = duration(distance: d, speed: s)
        guard total > 0 else { return [MotionStep(point: to, at: 0)] }
        let n = max(minSteps, Int((total * stepRate).rounded(.up)))
        return (1...n).map { i in
            let t = Double(i) / Double(n)
            let e = Self.easeInOut(t)
            let p = i == n ? to : CGPoint(x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e)
            return MotionStep(point: p, at: total * t)
        }
    }

    /// Cubic ease-in-out on 0...1.
    public static func easeInOut(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }
}
