import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandCapture
@testable import SecondHandRuntime

// L3: the stale check with the real frame source and change detector, on synthetic frames
// at the stream's full rate (60 a second, as seen live). A blinking caret near the click and
// a small animation far from it must not make the click stale, however long the model thinks.

/// A producer that never touches the screen; the test ingests frames directly.
private final class NoProducer: FrameProducer, @unchecked Sendable {
    func start(displayID: CGDirectDisplayID?, handler: @escaping @Sendable (CapturedFrame) -> Void) async throws {}
    func stop() async {}
}

/// A 1440x900-pt display at 1 pixel per point, light gray, with dark rectangles.
private func frame(_ rects: [CGRect]) -> CVPixelBuffer {
    let w = 1440, h = 900
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
    precondition(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &pb) == kCVReturnSuccess)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    for r in 0..<h { memset(y + r * row, 230, w) }
    for rect in rects {
        for r in Int(rect.minY)..<Int(rect.maxY) { memset(y + r * row + Int(rect.minX), 20, Int(rect.width)) }
    }
    let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    let cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    for r in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) { memset(c + r * cRow, 128, CVPixelBufferGetWidthOfPlane(buffer, 1) * 2) }
    return buffer
}

private let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 1)
/// Where the model clicks: in a text document, 30 pt from the caret.
private let anchor = CGPoint(x: 700, y: 400)
/// A 1-pt text caret, 18 pt tall, blinking every 0.5 s.
private let caret = CGRect(x: 680, y: 391, width: 1, height: 18)
/// A 10x10-pt progress indicator far from the click, changing every frame.
private let spinner = CGRect(x: 100, y: 800, width: 10, height: 10)

/// Frames for `seconds` at 60 a second; returns the first frame's id (the one the model saw).
private func play(_ source: CaptureFrameSource, seconds: Double, spinnerOn: Bool = true) -> FrameID {
    var first: FrameID?
    let count = Int(seconds * 60)
    // The two picture states each element can be in, made once.
    var pictures: [Int: CVPixelBuffer] = [:]
    for i in 0..<count {
        let caretOn = (i / 30) % 2 == 0
        let spinnerDark = spinnerOn && i % 2 == 0
        let key = (caretOn ? 1 : 0) + (spinnerDark ? 2 : 0)
        let pb = pictures[key] ?? frame((caretOn ? [caret] : []) + (spinnerDark ? [spinner] : []))
        pictures[key] = pb
        let info = source.ingest(CapturedFrame(pixelBuffer: pb, capturedAt: MonotonicInstant(nanoseconds: UInt64(i) * 16_666_667), geometry: geometry))
        if first == nil { first = info?.id }
    }
    return first!
}

@Suite struct LiveCaptureStaleTests {
    /// The live configuration keeps the frame the model saw for as long as a model thinks: a
    /// caret near the click and an animation elsewhere do not make it stale after 6 s.
    @Test func aCaretNearTheClickAndAnAnimationElsewhereAreNotAChange() {
        let source = CaptureFrameSource(configuration: LiveConfiguration.defaultCapture, producer: NoProducer(), clock: SystemCaptureClock())
        let seen = play(source, seconds: 6)
        #expect(!source.hasChanged(since: seen, until: nil, near: anchor, radius: 48))
        #expect(source.hasChanged(since: seen, until: nil, near: CGPoint(x: 105, y: 805), radius: 48), "at the animation itself it is a change")
    }

    /// Why the live clicks were stale: with the old ring (90 frames, 1.5 s at 60 a second) the
    /// frame the model saw was gone after 6 s, and the fallback counts a change anywhere.
    @Test func theOldRingLostTheFrameTheModelSaw() {
        let source = CaptureFrameSource(configuration: CaptureConfiguration(), producer: NoProducer(), clock: SystemCaptureClock())
        let seen = play(source, seconds: 6)
        #expect(source.frameInfo(seen) == nil, "evicted")
        #expect(source.hasChanged(since: seen, until: nil, near: anchor, radius: 48), "stale because of the animation 400 pt away")
        let quiet = CaptureFrameSource(configuration: CaptureConfiguration(), producer: NoProducer(), clock: SystemCaptureClock())
        #expect(!quiet.hasChanged(since: play(quiet, seconds: 6, spinnerOn: false), until: nil, near: anchor, radius: 48),
                "the caret alone never counts, even then")
    }

    /// T3: the live capture's tile budget (768 tiles of 32 px, about 0.79 MP) sizes the stream
    /// before any model cap: a 3440x1440 display is captured at 1342x562, so a model cap of
    /// 1280 makes 1280x536, and any cap above 1342 (1920, 2560) changes nothing.
    @Test func theTileBudgetBindsBeforeALongSideCapAbove1342() {
        let stream = TileBudgetSizer.outputSize(for: PixelSize(width: 3440, height: 1440), budget: LiveConfiguration.defaultCapture.tileBudget)
        #expect(stream == PixelSize(width: 1342, height: 562))
        #expect(FrameEncoder.targetSize(for: stream, maxLongSide: 1280) == PixelSize(width: 1280, height: 536))
        for cap in [1920, 2560] { #expect(FrameEncoder.targetSize(for: stream, maxLongSide: cap) == stream, "never upscaled") }
    }

    /// The ring covers a long think at the full rate, and its memory stays small (a luma
    /// thumbnail per frame).
    @Test func theLiveRingCoversThirtySeconds() {
        #expect(LiveConfiguration.defaultCapture.ringCapacity >= 30 * 60)
        #expect(LiveConfiguration(catalog: TestCatalog.catalog, keys: EnvironmentKeyResolver(environment: [:])).capture == LiveConfiguration.defaultCapture)
    }
}
