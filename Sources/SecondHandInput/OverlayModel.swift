import CoreGraphics
import Foundation
import SecondHandCore

/// One drawing, in global screen points (top-left origin).
public enum OverlayMark: Hashable, Sendable {
    case point(CGPoint, label: String?)
    case circle(center: CGPoint, radius: CGFloat)
    case arrow(from: CGPoint, to: CGPoint)
    case box(CGRect)
    case label(CGPoint, text: String)

    /// The mark for an overlay command, mapped to screen points. Nil for `clear`
    /// and non-overlay commands.
    public static func from(_ command: Command, mapper: CoordinateMapper) -> OverlayMark? {
        switch command {
        case let .point(p, label): .point(mapper.screenPoint(p), label: label)
        case let .circle(c, r): .circle(center: mapper.screenPoint(c), radius: mapper.screenLength(r))
        case let .arrow(a, b): .arrow(from: mapper.screenPoint(a), to: mapper.screenPoint(b))
        case let .box(r): .box(mapper.screenRect(r).standardized)
        case let .label(p, text): .label(mapper.screenPoint(p), text: text)
        default: nil
        }
    }

    /// Generous bounds, for deciding which displays draw it.
    public var bounds: CGRect {
        switch self {
        case let .point(p, label):
            CGRect(x: p.x - 12, y: p.y - 12, width: label == nil ? 24 : 400, height: 48)
        case let .circle(c, r):
            CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r).insetBy(dx: -4, dy: -4)
        case let .arrow(a, b):
            CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).insetBy(dx: -16, dy: -16)
        case let .box(r):
            r.insetBy(dx: -4, dy: -4)
        case let .label(p, _):
            CGRect(x: p.x - 4, y: p.y - 4, width: 400, height: 40)
        }
    }
}

/// A display the overlay covers: its frame in global points (top-left origin, as
/// `CGDisplayBounds`) and backing scale.
public struct OverlayDisplay: Hashable, Sendable {
    public let id: UInt32
    public let frame: CGRect
    public let scale: CGFloat

    public init(id: UInt32, frame: CGRect, scale: CGFloat) {
        self.id = id
        self.frame = frame
        self.scale = scale
    }

    /// Global point to this display's local, top-left-origin layer coordinates.
    public func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - frame.minX, y: p.y - frame.minY) }
    public func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -frame.minX, dy: -frame.minY) }
}

/// RGBA color (Sendable, unlike `CGColor`).
public struct OverlayColor: Hashable, Sendable {
    public var r, g, b, a: CGFloat
    public init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

/// Look of the overlay.
public struct OverlayStyle: Hashable, Sendable {
    public var stroke = OverlayColor(1.0, 0.36, 0.2)
    public var labelBackground = OverlayColor(0.08, 0.08, 0.1, 0.85)
    public var labelText = OverlayColor(1, 1, 1)
    public var cursorFill = OverlayColor(1.0, 0.36, 0.2, 0.95)
    public var lineWidth: CGFloat = 3
    public var fontSize: CGFloat = 14
    public var pointRadius: CGFloat = 7
    public var arrowHeadLength: CGFloat = 16
    public var arrowHeadAngle: CGFloat = .pi / 7
    public var pulseRadius: CGFloat = 22
    public var pulseDuration: Double = 0.45

    public init() {}
}

/// Pure path geometry for overlay shapes.
public enum OverlayGeometry {
    /// The two barb end points of an arrow head at `to`, pointing from `from`.
    public static func arrowHead(from: CGPoint, to: CGPoint, length: CGFloat, angle: CGFloat) -> (CGPoint, CGPoint) {
        let theta = atan2(to.y - from.y, to.x - from.x)
        let a = theta + .pi - angle, b = theta + .pi + angle
        return (CGPoint(x: to.x + length * cos(a), y: to.y + length * sin(a)),
                CGPoint(x: to.x + length * cos(b), y: to.y + length * sin(b)))
    }

    public static func arrowPath(from: CGPoint, to: CGPoint, headLength: CGFloat, headAngle: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: from)
        path.addLine(to: to)
        if hypot(to.x - from.x, to.y - from.y) > 0.5 {
            let (l, r) = arrowHead(from: from, to: to, length: headLength, angle: headAngle)
            path.move(to: l)
            path.addLine(to: to)
            path.addLine(to: r)
        }
        return path
    }

    /// A classic pointer arrow with its tip at `tip` (top-left-origin coordinates).
    public static func cursorPath(tip: CGPoint, size: CGFloat = 22) -> CGPath {
        let s = size / 22
        let pts: [(CGFloat, CGFloat)] = [(0, 0), (0, 17), (4.5, 13), (7.5, 20), (10.5, 18.8), (7.6, 12), (13, 12)]
        let path = CGMutablePath()
        path.addLines(between: pts.map { CGPoint(x: tip.x + $0.0 * s, y: tip.y + $0.1 * s) })
        path.closeSubpath()
        return path
    }
}
