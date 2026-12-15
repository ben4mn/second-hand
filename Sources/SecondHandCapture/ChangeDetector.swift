import Accelerate
import CoreGraphics
import CoreVideo
import SecondHandCore

/// Tuning for change detection. All areas are in screen points squared, so the
/// thresholds mean the same thing at any capture resolution.
///
/// How it works: each frame's luma plane is area-downscaled (vImage) to a small
/// thumbnail about `analysisWidth` pixels wide, and compared with a *reference*
/// thumbnail. Per-pixel differences below `noiseFloor` are dropped; the rest are
/// summed into a "changed mass": the area, in pt², that would have to flip fully
/// from black to white to produce the same difference. The frame counts as a change
/// only if that mass reaches `minChangedArea`. The reference is replaced only when
/// a frame counts as a change, so slow fades accumulate until they count, while a
/// blinking caret (a few pt², flipping between the same two states) never does.
public struct ChangeDetectionConfig: Hashable, Sendable, Codable {
    /// Thumbnail width in pixels (height follows the aspect ratio). 128 gives cells
    /// of about 11x11 pt on a 1440-pt-wide display.
    public var analysisWidth: Int
    /// Side of one locality cell, in thumbnail pixels (8 -> 16 columns).
    public var cellSize: Int
    /// Per-thumbnail-pixel luma differences below this (0...255) are ignored.
    public var noiseFloor: Float
    /// Minimum changed mass in pt² for a frame to count as a change. 64 pt² (an
    /// 8x8-pt block flipping black to white) is above a blinking text caret
    /// (1-2 pt x 20 pt, 20-40 pt², up to ~50 with resampling) and below a button
    /// highlight, a checkbox toggle or a typed word. One typed character (~30-60 pt²
    /// with the caret move) may not count on its own; a second one does, because
    /// the reference only moves on counted changes.
    public var minChangedArea: Double
    /// Minimum changed mass in pt² for one cell to be marked as changed (used by
    /// `hasChanged(near:)`) in a frame that counts as a change. The cell with the
    /// most mass is always marked. 32 pt² keeps a thin caret blinking in one cell from
    /// being marked when an unrelated change elsewhere makes the frame count.
    public var minCellArea: Double

    public init(analysisWidth: Int = 128, cellSize: Int = 8, noiseFloor: Float = 6,
                minChangedArea: Double = 64, minCellArea: Double = 32) {
        self.analysisWidth = max(8, analysisWidth)
        self.cellSize = max(1, cellSize)
        self.noiseFloor = max(0, noiseFloor)
        self.minChangedArea = max(0, minChangedArea)
        self.minCellArea = max(0, minCellArea)
    }

    public static let `default` = ChangeDetectionConfig()
}

/// A small grayscale copy of a frame, kept per frame for locality checks.
struct LumaThumbnail: Hashable, Sendable {
    let width: Int
    let height: Int
    let pixels: [UInt8]
    /// Screen area of one thumbnail pixel, in pt².
    let pixelArea: Double
}

/// Which locality cells changed in one frame.
struct CellMask: Hashable, Sendable {
    let columns: Int
    let rows: Int
    private(set) var bits: [UInt64]

    init(columns: Int, rows: Int, all: Bool = false) {
        self.columns = columns
        self.rows = rows
        let count = columns * rows
        bits = Array(repeating: 0, count: (count + 63) / 64)
        if all { for i in 0..<count { set(i) } }
    }

    mutating func set(_ index: Int) { bits[index >> 6] |= 1 << UInt64(index & 63) }
    func contains(_ index: Int) -> Bool { bits[index >> 6] & (1 << UInt64(index & 63)) != 0 }
    func contains(column: Int, row: Int) -> Bool { contains(row * columns + column) }
    var isEmpty: Bool { bits.allSatisfy { $0 == 0 } }
    var count: Int { bits.reduce(0) { $0 + $1.nonzeroBitCount } }
}

/// Result of analysing one frame.
struct ChangeResult: Sendable {
    /// Counted as a change (mass >= `minChangedArea`, or the first frame).
    let changed: Bool
    /// 0...1: the changed mass as a fraction of the screen area; 0 when not `changed`.
    let score: Double
    /// Changed mass in pt² vs the reference (reported even when below threshold).
    let mass: Double
    let cells: CellMask
    let thumbnail: LumaThumbnail
}

/// Per-frame change detector. Not thread-safe: the frame source calls it from one
/// ingest path at a time.
final class ChangeDetector {
    let config: ChangeDetectionConfig

    private var reference: [Float] = []
    private var refWidth = 0
    private var refHeight = 0
    private var refGeometry: DisplayGeometry?
    private var thumb: [UInt8] = []
    private var current: [Float] = []
    private var diff: [Float] = []
    private var rowAccumulator: [Float] = []
    private var temp: UnsafeMutableRawPointer?
    private var tempSize = 0
    private var tempKey = (0, 0, 0, 0)

    init(config: ChangeDetectionConfig = .default) {
        self.config = config
    }

    deinit { temp?.deallocate() }

    /// Forgets the reference: the next frame counts as a full change.
    func reset() {
        refWidth = 0
        refHeight = 0
        refGeometry = nil
    }

    /// Thumbnail size for a picture of `size`.
    func analysisSize(for size: PixelSize) -> PixelSize {
        let w = max(1, min(config.analysisWidth, size.width))
        let h = max(1, Int((Double(w) * Double(size.height) / Double(max(1, size.width))).rounded()))
        return PixelSize(width: w, height: min(h, max(1, size.height)))
    }

    /// Analyses one NV12 / 420 bi-planar (or 8-bit one-component) pixel buffer.
    /// Returns nil if the buffer's luma plane cannot be read.
    func process(_ pixelBuffer: CVPixelBuffer, geometry: DisplayGeometry) -> ChangeResult? {
        guard downscaleLuma(pixelBuffer) else { return nil }
        let n = refWidthCandidate * refHeightCandidate
        let w = refWidthCandidate
        let h = refHeightCandidate
        let pixelArea = Double(geometry.frame.width) / Double(w) * Double(geometry.frame.height) / Double(h)
        let cols = (w + config.cellSize - 1) / config.cellSize
        let rows = (h + config.cellSize - 1) / config.cellSize

        if current.count != n { current = Array(repeating: 0, count: n) }
        thumb.withUnsafeBufferPointer { src in
            current.withUnsafeMutableBufferPointer { dst in
                vDSP_vfltu8(src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(n))
            }
        }
        let thumbnail = LumaThumbnail(width: w, height: h, pixels: Array(thumb[0..<n]), pixelArea: pixelArea)

        // First frame, or the picture/display changed: everything is new.
        guard refWidth == w, refHeight == h, refGeometry == geometry, reference.count == n else {
            reference = current
            refWidth = w
            refHeight = h
            refGeometry = geometry
            let mass = Double(geometry.frame.width * geometry.frame.height)
            return ChangeResult(changed: true, score: 1, mass: mass,
                                cells: CellMask(columns: cols, rows: rows, all: true), thumbnail: thumbnail)
        }

        if diff.count != n { diff = Array(repeating: 0, count: n) }
        var floor = config.noiseFloor
        var total: Float = 0
        current.withUnsafeBufferPointer { cur in
            reference.withUnsafeBufferPointer { ref in
                diff.withUnsafeMutableBufferPointer { d in
                    let dp = d.baseAddress!
                    vDSP_vsub(ref.baseAddress!, 1, cur.baseAddress!, 1, dp, 1, vDSP_Length(n))
                    vDSP_vabs(dp, 1, dp, 1, vDSP_Length(n))
                    vDSP_vthres(dp, 1, &floor, dp, 1, vDSP_Length(n))
                    vDSP_sve(dp, 1, &total, vDSP_Length(n))
                }
            }
        }
        let mass = Double(total) / 255 * pixelArea
        guard mass >= config.minChangedArea, mass > 0 else {
            return ChangeResult(changed: false, score: 0, mass: mass,
                                cells: CellMask(columns: cols, rows: rows), thumbnail: thumbnail)
        }

        let cellMasses = cellMassesOfDiff(width: w, height: h, columns: cols, rows: rows, pixelArea: pixelArea)
        var cells = CellMask(columns: cols, rows: rows)
        var best = 0
        for (i, m) in cellMasses.enumerated() {
            if m >= config.minCellArea { cells.set(i) }
            if m > cellMasses[best] { best = i }
        }
        if cells.isEmpty { cells.set(best) }

        reference = current
        let score = min(1, max(Double.leastNonzeroMagnitude, Double(total) / 255 / Double(n)))
        return ChangeResult(changed: true, score: score, mass: mass, cells: cells, thumbnail: thumbnail)
    }

    private var refWidthCandidate = 0
    private var refHeightCandidate = 0

    /// Area-downscales the luma plane into `thumb`. Sets the candidate size.
    private func downscaleLuma(_ pb: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let planar = CVPixelBufferIsPlanar(pb)
        let srcW = planar ? CVPixelBufferGetWidthOfPlane(pb, 0) : CVPixelBufferGetWidth(pb)
        let srcH = planar ? CVPixelBufferGetHeightOfPlane(pb, 0) : CVPixelBufferGetHeight(pb)
        let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb),
              srcW > 0, srcH > 0 else { return false }
        if !planar {
            // Only single-channel 8-bit buffers can be read as luma directly.
            let format = CVPixelBufferGetPixelFormatType(pb)
            guard format == kCVPixelFormatType_OneComponent8 else { return false }
        }

        let size = analysisSize(for: PixelSize(width: srcW, height: srcH))
        refWidthCandidate = size.width
        refHeightCandidate = size.height
        let n = size.width * size.height
        if thumb.count < n { thumb = Array(repeating: 0, count: n) }

        var src = vImage_Buffer(data: base, height: vImagePixelCount(srcH), width: vImagePixelCount(srcW), rowBytes: rowBytes)
        return thumb.withUnsafeMutableBytes { raw -> Bool in
            var dst = vImage_Buffer(data: raw.baseAddress!, height: vImagePixelCount(size.height),
                                    width: vImagePixelCount(size.width), rowBytes: size.width)
            let key = (srcW, srcH, size.width, size.height)
            if key != tempKey || temp == nil {
                let needed = vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageGetTempBufferSize))
                guard needed >= 0 else { return false }
                temp?.deallocate()
                tempSize = max(1, needed)
                temp = UnsafeMutableRawPointer.allocate(byteCount: tempSize, alignment: 64)
                tempKey = key
            }
            return vImageScale_Planar8(&src, &dst, temp, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
    }

    /// Sums `diff` per cell, in pt².
    private func cellMassesOfDiff(width w: Int, height h: Int, columns: Int, rows: Int, pixelArea: Double) -> [Double] {
        let cs = config.cellSize
        if rowAccumulator.count != w { rowAccumulator = Array(repeating: 0, count: w) }
        var masses = Array(repeating: 0.0, count: columns * rows)
        diff.withUnsafeBufferPointer { d in
            rowAccumulator.withUnsafeMutableBufferPointer { acc in
                let a = acc.baseAddress!
                for r in 0..<rows {
                    let y0 = r * cs
                    let y1 = min(h, y0 + cs)
                    memcpy(a, d.baseAddress! + y0 * w, w * MemoryLayout<Float>.stride)
                    if y1 - y0 > 1 {
                        for y in (y0 + 1)..<y1 {
                            vDSP_vadd(a, 1, d.baseAddress! + y * w, 1, a, 1, vDSP_Length(w))
                        }
                    }
                    for c in 0..<columns {
                        let x0 = c * cs
                        let len = min(w, x0 + cs) - x0
                        var s: Float = 0
                        vDSP_sve(a + x0, 1, &s, vDSP_Length(len))
                        masses[r * columns + c] = Double(s) / 255 * pixelArea
                    }
                }
            }
        }
        return masses
    }

    /// Changed mass (pt²) between two thumbnails over the thumbnail-pixel rectangle
    /// `[x0, x1) x [y0, y1)`, with the same noise floor. Thumbnails of different size
    /// count as fully changed.
    static func regionMass(_ a: LumaThumbnail, _ b: LumaThumbnail, x0: Int, y0: Int, x1: Int, y1: Int, noiseFloor: Float) -> Double {
        guard a.width == b.width, a.height == b.height else { return .infinity }
        let xa = max(0, x0), xb = min(a.width, x1)
        let ya = max(0, y0), yb = min(a.height, y1)
        guard xa < xb, ya < yb else { return 0 }
        let floor = Int(noiseFloor.rounded(.up))
        var total = 0
        a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                for y in ya..<yb {
                    let row = y * a.width
                    for x in xa..<xb {
                        let d = abs(Int(pa[row + x]) - Int(pb[row + x]))
                        if d >= floor { total += d }
                    }
                }
            }
        }
        return Double(total) / 255 * a.pixelArea
    }
}
