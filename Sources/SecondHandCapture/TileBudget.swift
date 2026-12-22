import CoreGraphics

/// An integer pixel size.
public struct PixelSize: Hashable, Sendable, Codable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var cgSize: CGSize { CGSize(width: width, height: height) }
    public var longSide: Int { max(width, height) }
    public var description: String { "\(width)x\(height)" }
}

/// How many pixels a provider wants per image, expressed as a budget of square
/// tiles (default 32x32 px) plus an optional cap on the long side.
///
/// The default (768 tiles of 32x32) is about 0.79 MP: a 2880x1800 display comes
/// out at 1088x680 (748 tiles), a 16:9 one at 1152x648 (756 tiles).
public struct TileBudget: Hashable, Sendable, Codable {
    /// Side of one tile in pixels.
    public var tileSize: Int
    /// Maximum number of tiles, counting partial tiles at the right and bottom edges as whole.
    public var maxTiles: Int
    /// Optional cap on the long side in pixels (for example 1280).
    public var maxLongSide: Int?

    public init(tileSize: Int = 32, maxTiles: Int = 768, maxLongSide: Int? = nil) {
        self.tileSize = max(1, tileSize)
        self.maxTiles = max(1, maxTiles)
        self.maxLongSide = maxLongSide.map { max(2, $0) }
    }

    public static let `default` = TileBudget()

    /// Number of tiles an image of this size uses (partial tiles count as whole).
    public func tiles(for size: PixelSize) -> Int {
        let t = tileSize
        return ((size.width + t - 1) / t) * ((size.height + t - 1) / t)
    }

    /// True if `size` fits the tile budget and the long-side cap.
    public func admits(_ size: PixelSize) -> Bool {
        tiles(for: size) <= maxTiles && (maxLongSide.map { size.longSide <= $0 } ?? true)
    }
}

/// Picks the capture output size for a display: the largest even-dimensioned size
/// with the display's aspect ratio that fits a `TileBudget`, never larger than the
/// source.
public enum TileBudgetSizer {
    /// - Parameters:
    ///   - source: the display's size in pixels (points x backing scale).
    ///   - budget: the provider's tile budget.
    /// - Returns: even width and height, at least 2x2, `<=` the source (rounded down
    ///   to even), within the budget, aspect ratio within 1 px of the source's on the
    ///   long side.
    public static func outputSize(for source: PixelSize, budget: TileBudget = .default) -> PixelSize {
        let srcW = max(2, source.width)
        let srcH = max(2, source.height)
        let landscape = srcW >= srcH
        let srcLong = Double(landscape ? srcW : srcH)
        let srcShort = Double(landscape ? srcH : srcW)
        let ratio = srcLong / srcShort

        func make(short s: Int) -> PixelSize {
            var long = evenRound(Double(s) * ratio)
            long = min(long, evenFloor(srcLong))
            long = max(long, s)
            return landscape ? PixelSize(width: long, height: s) : PixelSize(width: s, height: long)
        }

        // Upper bound for the short side: the source itself, the area budget, and the long-side cap.
        let tileArea = Double(budget.tileSize * budget.tileSize) * Double(budget.maxTiles)
        var k = min(1.0, (tileArea / (srcLong * srcShort)).squareRoot())
        if let cap = budget.maxLongSide { k = min(k, Double(cap) / srcLong) }
        var s = min(evenFloor(srcShort), evenFloor(srcShort * k) + 2)
        s = max(2, s)

        // Walk down in steps of 2 until the size fits. tiles(s) is monotone in s,
        // so the first fit from the top is the largest.
        while s > 2 {
            let candidate = make(short: s)
            if budget.admits(candidate) { return candidate }
            s -= 2
        }
        return make(short: 2)
    }

    /// The stream's size for a display of `points` at `scale` pixels per point. With
    /// `atMostOnePixelPerPoint` the long side is also at most the display's long side in points:
    /// one pixel per point is as legible as any 1x display, and more only costs tokens.
    public static func outputSize(points: CGSize, scale: CGFloat, budget: TileBudget, atMostOnePixelPerPoint: Bool) -> PixelSize {
        let source = PixelSize(width: Int((points.width * scale).rounded()), height: Int((points.height * scale).rounded()))
        var b = budget
        if atMostOnePixelPerPoint {
            let p = max(2, Int(max(points.width, points.height).rounded(.down)))
            b.maxLongSide = min(b.maxLongSide ?? p, p)
        }
        return outputSize(for: source, budget: b)
    }

    static func evenFloor(_ v: Double) -> Int { max(2, (Int(v.rounded(.down)) / 2) * 2) }
    static func evenRound(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
}
