import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Synchronization
@testable import SecondHandCapture

/// A rectangle of one luma value, in picture pixels.
struct LumaRect {
    var x: Int, y: Int, w: Int, h: Int
    var luma: UInt8
}

/// A synthetic screen: a background plus rectangles, drawn into an NV12 buffer.
struct Scene {
    var width: Int
    var height: Int
    var background: UInt8 = 230
    /// Optional vertical gradient: background + row * step (wrapping not allowed).
    var rects: [LumaRect] = []

    func render(chroma: UInt8 = 128) -> CVPixelBuffer {
        let pb = makeNV12(width: width, height: height)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for row in 0..<height { memset(y + row * yRow, Int32(background), width) }
        for r in rects {
            let x0 = max(0, r.x), x1 = min(width, r.x + r.w)
            let y0 = max(0, r.y), y1 = min(height, r.y + r.h)
            guard x0 < x1, y0 < y1 else { continue }
            for row in y0..<y1 { memset(y + row * yRow + x0, Int32(r.luma), x1 - x0) }
        }
        let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let cRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for row in 0..<CVPixelBufferGetHeightOfPlane(pb, 1) { memset(c + row * cRow, Int32(chroma), CVPixelBufferGetWidthOfPlane(pb, 1) * 2) }
        return pb
    }
}

func makeNV12(width: Int, height: Int) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &pb)
    precondition(status == kCVReturnSuccess, "CVPixelBufferCreate failed: \(status)")
    let buffer = pb!
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
    return buffer
}

/// A 1440x900-pt Retina display at the origin.
let testGeometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)

/// A producer that never touches the screen; tests push frames through `emit`.
final class SyntheticProducer: FrameProducer, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CapturedFrame) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastDisplayID: CGDirectDisplayID??
    var failNextStart = false
    /// Set to make `refresh()` work: it emits what this returns, stamped now.
    var onRefresh: (@Sendable () -> (CVPixelBuffer, MonotonicInstant)?)?
    private(set) var refreshCount = 0
    var supportsRefresh: Bool { lock.withLock { onRefresh != nil } }

    func refresh() async -> Bool {
        let (h, make) = lock.withLock { () -> ((@Sendable (CapturedFrame) -> Void)?, (@Sendable () -> (CVPixelBuffer, MonotonicInstant)?)?) in
            refreshCount += 1
            return (handler, onRefresh)
        }
        guard let h, let (pb, t) = make?() else { return false }
        h(CapturedFrame(pixelBuffer: pb, capturedAt: t, geometry: testGeometry))
        return true
    }

    func start(displayID: CGDirectDisplayID?, handler: @escaping @Sendable (CapturedFrame) -> Void) async throws {
        try lock.withLock {
            if failNextStart {
                failNextStart = false
                throw CaptureError.displayNotFound(displayID ?? 0)
            }
            self.handler = handler
            startCount += 1
            lastDisplayID = .some(displayID)
        }
    }

    func stop() async {
        lock.withLock {
            handler = nil
            stopCount += 1
        }
    }

    /// Delivers a frame through the handler the source installed (if running).
    func emit(_ pb: CVPixelBuffer, at t: MonotonicInstant, geometry: DisplayGeometry = testGeometry) {
        let h = lock.withLock { handler }
        h?(CapturedFrame(pixelBuffer: pb, capturedAt: t, geometry: geometry))
    }
}

/// Builds a source on a synthetic producer and a manual clock.
func makeSource(_ config: CaptureConfiguration = CaptureConfiguration(),
                clock: ManualCaptureClock = ManualCaptureClock()) -> (CaptureFrameSource, SyntheticProducer, ManualCaptureClock) {
    let producer = SyntheticProducer()
    let source = CaptureFrameSource(configuration: config, producer: producer, clock: clock)
    return (source, producer, clock)
}

extension CaptureFrameSource {
    /// Ingests a frame stamped with the clock's current time.
    @discardableResult
    func push(_ pb: CVPixelBuffer, clock: ManualCaptureClock, geometry: DisplayGeometry = testGeometry) -> FrameInfo {
        ingest(CapturedFrame(pixelBuffer: pb, capturedAt: clock.now(), geometry: geometry))!
    }
}

/// Polls (yielding) until `condition` holds or ~2 s pass.
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return condition()
}

/// Wall-clock timing helpers.
func medianNs(_ samples: [UInt64]) -> UInt64 { samples.sorted()[samples.count / 2] }

/// Performance budgets are asserted at this multiple on CI runners (shared 3-core
/// VMs with a paravirtual GPU, where Core Image JPEG takes ~40-70 ms); locally at 1x.
let perfBudgetFactor: Double = ProcessInfo.processInfo.environment["CI"] != nil ? 6 : 1

struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
