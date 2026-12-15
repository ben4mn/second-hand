import CoreVideo
import SecondHandCore

/// Holds a pixel buffer across threads. CVPixelBuffers are immutable once captured
/// (we only ever lock them read-only), so sharing the reference is safe.
final class PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

/// One buffered frame.
struct FrameRecord: Sendable {
    let info: FrameInfo
    let thumbnail: LumaThumbnail
    let changed: Bool
    let mass: Double
    let cells: CellMask
    /// Pixels; dropped once the frame is older than the ring's pixel retention.
    var pixels: PixelBufferBox?
}

/// The last `capacity` frames, oldest first. Only the newest `pixelRetention`
/// keep their pixel buffers.
///
/// Why: ScreenCaptureKit hands out IOSurface-backed buffers from a pool of
/// `queueDepth` surfaces. Holding more of them than the pool can spare stalls the
/// stream. So metadata, the luma thumbnail and change flags are kept for every
/// buffered frame (enough for coordinate mapping, `hasChanged` and settle), but
/// pixels only for the newest few. Encoding an older frame throws
/// `FrameSourceError.frameUnavailable`.
///
/// A value type; the frame source guards it with a lock.
struct FrameRing: Sendable {
    let capacity: Int
    let pixelRetention: Int
    private(set) var records: [FrameRecord] = []

    init(capacity: Int, pixelRetention: Int) {
        self.capacity = max(1, capacity)
        self.pixelRetention = max(1, min(pixelRetention, max(1, capacity)))
        records.reserveCapacity(self.capacity + 1)
    }

    var latest: FrameRecord? { records.last }
    var oldest: FrameRecord? { records.first }
    var count: Int { records.count }

    mutating func append(_ record: FrameRecord) {
        records.append(record)
        if records.count > capacity { records.removeFirst(records.count - capacity) }
        let firstWithPixels = records.count - pixelRetention
        if firstWithPixels > 0 { records[firstWithPixels - 1].pixels = nil }
    }

    /// Index of the frame with `id` (records are sorted by id).
    func index(of id: FrameID) -> Int? {
        var lo = 0
        var hi = records.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let v = records[mid].info.id
            if v == id { return mid }
            if v < id { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    func record(_ id: FrameID) -> FrameRecord? { index(of: id).map { records[$0] } }

    /// Frames newer than `id`, oldest first.
    func records(after id: FrameID) -> ArraySlice<FrameRecord> {
        let start = records.firstIndex { $0.info.id > id } ?? records.count
        return records[start...]
    }

    mutating func removeAll() { records.removeAll(keepingCapacity: true) }
}
