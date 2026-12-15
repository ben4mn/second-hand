import Foundation

/// A point in points. Which space it lives in is stated by the field that holds it.
public struct PGPoint: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct PGSize: Codable, Hashable, Sendable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}

/// Axis-aligned rectangle with a top-left origin (y grows downward) unless stated otherwise.
public struct PGRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var center: PGPoint { PGPoint(x: midX, y: midY) }
    public var size: PGSize { PGSize(width: width, height: height) }

    /// Half-open containment: the right and bottom edges are outside.
    public func contains(_ p: PGPoint) -> Bool {
        p.x >= x && p.x < maxX && p.y >= y && p.y < maxY
    }

    public func contains(_ r: PGRect) -> Bool {
        let e = 1e-9
        return r.x >= x - e && r.maxX <= maxX + e && r.y >= y - e && r.maxY <= maxY + e
    }

    /// True when the interiors overlap. Rectangles that only share an edge do not intersect.
    public func intersects(_ r: PGRect) -> Bool {
        x < r.maxX && r.x < maxX && y < r.maxY && r.y < maxY
    }

    public func intersection(_ r: PGRect) -> PGRect? {
        let nx = max(x, r.x), ny = max(y, r.y)
        let mx = min(maxX, r.maxX), my = min(maxY, r.maxY)
        guard mx > nx, my > ny else { return nil }
        return PGRect(x: nx, y: ny, width: mx - nx, height: my - ny)
    }

    public func offsetBy(dx: Double, dy: Double) -> PGRect {
        PGRect(x: x + dx, y: y + dy, width: width, height: height)
    }

    public func insetBy(dx: Double, dy: Double) -> PGRect {
        PGRect(x: x + dx, y: y + dy, width: width - 2 * dx, height: height - 2 * dy)
    }
}
