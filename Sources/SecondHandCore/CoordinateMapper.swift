import CoreGraphics

/// Turns raw command coordinates (picture pixels or norm1000) into global screen
/// points for synthetic input and overlays, and back.
///
/// Build one per frame: `geometry` is the display the frame shows, and
/// `pictureSize` is the pixel size of the image **the model was sent**
/// (`EncodedFrame.pixelSize`), which may be smaller than the captured frame.
public struct CoordinateMapper: Hashable, Sendable {
    public let geometry: DisplayGeometry
    public let pictureSize: CGSize
    public let space: CoordinateSpace

    public init(geometry: DisplayGeometry, pictureSize: CGSize, space: CoordinateSpace = .pixels) {
        self.geometry = geometry
        self.pictureSize = pictureSize
        self.space = space
    }

    /// The size of the coordinate system commands are written in.
    public var coordinateExtent: CGSize {
        switch space {
        case .pixels: pictureSize
        case .norm1000: CGSize(width: 1000, height: 1000)
        }
    }

    /// Screen points per command unit, per axis.
    public var scale: CGSize {
        let ext = coordinateExtent
        guard ext.width > 0, ext.height > 0 else { return CGSize(width: 1, height: 1) }
        return CGSize(width: geometry.frame.width / ext.width, height: geometry.frame.height / ext.height)
    }

    /// Global screen point (top-left origin, points) for a raw command point,
    /// without clamping. May fall outside the display.
    public func unclampedScreenPoint(_ p: ActionPoint) -> CGPoint {
        let s = scale
        return CGPoint(
            x: geometry.frame.minX + CGFloat(p.x) * s.width,
            y: geometry.frame.minY + CGFloat(p.y) * s.height
        )
    }

    /// Global screen point for a raw command point, clamped onto the display
    /// (the far edge maps to its last physical pixel).
    public func screenPoint(_ p: ActionPoint) -> CGPoint {
        let u = unclampedScreenPoint(p)
        let f = geometry.frame
        let px = geometry.scale > 0 ? 1 / geometry.scale : 1
        return CGPoint(
            x: min(max(u.x, f.minX), max(f.minX, f.maxX - px)),
            y: min(max(u.y, f.minY), max(f.minY, f.maxY - px))
        )
    }

    /// True if the raw point lies inside the picture.
    public func contains(_ p: ActionPoint) -> Bool {
        let ext = coordinateExtent
        return p.x >= 0 && p.y >= 0 && CGFloat(p.x) <= ext.width && CGFloat(p.y) <= ext.height
    }

    /// A horizontal length (for example a circle radius) in screen points.
    public func screenLength(_ v: Int) -> CGFloat { CGFloat(v) * scale.width }

    /// A raw rectangle in global screen points (not clamped).
    public func screenRect(_ r: ActionRect) -> CGRect {
        let o = unclampedScreenPoint(r.origin)
        let s = scale
        return CGRect(x: o.x, y: o.y, width: CGFloat(r.width) * s.width, height: CGFloat(r.height) * s.height)
    }

    /// Inverse mapping: a global screen point to the nearest raw command point.
    public func actionPoint(fromScreen p: CGPoint) -> ActionPoint {
        let s = scale
        let x = (p.x - geometry.frame.minX) / s.width
        let y = (p.y - geometry.frame.minY) / s.height
        return ActionPoint(Int(x.rounded()), Int(y.rounded()))
    }
}
