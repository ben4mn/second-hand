import CoreGraphics

/// Describes one display: its frame in global screen points and its backing scale.
/// Used to map between captured-frame pixels (what the model sees) and screen
/// points (what synthetic input needs).
public struct DisplayGeometry: Hashable, Sendable {
    public let displayID: UInt32
    /// Frame in global screen coordinates, in points (top-left origin, like CGEvent).
    public let frame: CGRect
    /// Backing scale factor (2.0 on Retina).
    public let scale: CGFloat

    public init(displayID: UInt32, frame: CGRect, scale: CGFloat) {
        self.displayID = displayID
        self.frame = frame
        self.scale = scale
    }

    /// Converts a point in an image of size `imageSize` (pixels, top-left origin)
    /// that covers this whole display into a global screen point.
    public func screenPoint(fromImagePoint p: CGPoint, imageSize: CGSize) -> CGPoint {
        guard imageSize.width > 0, imageSize.height > 0 else { return frame.origin }
        let sx = frame.width / imageSize.width
        let sy = frame.height / imageSize.height
        return CGPoint(x: frame.minX + p.x * sx, y: frame.minY + p.y * sy)
    }

    /// Inverse of `screenPoint(fromImagePoint:imageSize:)`.
    public func imagePoint(fromScreenPoint p: CGPoint, imageSize: CGSize) -> CGPoint {
        guard frame.width > 0, frame.height > 0 else { return .zero }
        let sx = imageSize.width / frame.width
        let sy = imageSize.height / frame.height
        return CGPoint(x: (p.x - frame.minX) * sx, y: (p.y - frame.minY) * sy)
    }

    public func contains(screenPoint p: CGPoint) -> Bool { frame.contains(p) }
}
