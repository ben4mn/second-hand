import CoreGraphics
import CoreVideo
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import Testing
@testable import SecondHandCapture
@testable import SecondHandRuntime

// T7: the picture is as large as the model's cap asks for (above 1280), never more pixels than
// the display has points, within a provider's pixel limit; up to 1280 exactly as before.

private func caps(_ cap: Int, pixels: Int? = nil) -> ProviderCapabilities { ProviderCapabilities(maxImageLongSide: cap, maxImagePixels: pixels) }
private let anthropic = AnthropicSession.defaultCapabilities

/// (display in pixels, points per pixel) -> what the loop sends a role whose caps are `role`.
private func sent(_ w: Int, _ h: Int, scale: CGFloat, _ role: ProviderCapabilities) -> (stream: PixelSize, sent: PixelSize) {
    let points = CGSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)
    let capture = LiveConfiguration.defaultCapture.sized(for: [role])
    let stream = TileBudgetSizer.outputSize(points: points, scale: scale, budget: capture.tileBudget, atMostOnePixelPerPoint: capture.atMostOnePixelPerPoint)
    return (stream, LivePicture.size(points: points, scale: scale, capture: capture, role: role))
}

@Suite struct PictureSizeTests {
    /// Item 1 and 6: three displays, caps 1280, 1568 (with and without a pixel limit) and 2560.
    @Test func sizesForThreeDisplaysAndFourCaps() {
        let table: [(Int, Int, CGFloat, ProviderCapabilities, PixelSize)] = [
            (3440, 1440, 1, caps(1280), PixelSize(width: 1280, height: 536)),
            (3440, 1440, 1, caps(1568), PixelSize(width: 1568, height: 656)),
            (3440, 1440, 1, anthropic, PixelSize(width: 1568, height: 656)),
            (3440, 1440, 1, caps(2560), PixelSize(width: 2560, height: 1072)),
            (3024, 1964, 2, caps(1280), PixelSize(width: 1084, height: 704)),
            (3024, 1964, 2, caps(1568), PixelSize(width: 1512, height: 982)),
            (3024, 1964, 2, anthropic, PixelSize(width: 1312, height: 852)),
            (3024, 1964, 2, caps(2560), PixelSize(width: 1512, height: 982)),
            (1920, 1080, 1, caps(1280), PixelSize(width: 1152, height: 648)),
            (1920, 1080, 1, caps(1568), PixelSize(width: 1568, height: 882)),
            (1920, 1080, 1, anthropic, PixelSize(width: 1408, height: 792)),
            (1920, 1080, 1, caps(2560), PixelSize(width: 1920, height: 1080)),
        ]
        for (w, h, scale, role, want) in table {
            let got = sent(w, h, scale: scale, role).sent
            #expect(got == want, "\(w)x\(h) at \(scale)x, cap \(role.maxImageLongSide), limit \(role.maxImagePixels ?? 0): \(got)")
            if let px = role.maxImagePixels { #expect(got.width * got.height <= px, "within the provider's pixel limit") }
        }
    }

    /// Item 1: up to 1280 the capture is exactly what it was (the tile budget, no point bound).
    @Test func capsUpTo1280ChangeNothing() {
        for cap in [640, 1024, 1280] {
            #expect(LiveConfiguration.defaultCapture.sized(for: [caps(cap), caps(1280)]) == LiveConfiguration.defaultCapture, "\(cap)")
        }
        let before = TileBudgetSizer.outputSize(for: PixelSize(width: 3440, height: 1440), budget: .default)
        #expect(sent(3440, 1440, scale: 1, caps(1280)).stream == before)
        // The largest cap of the roles in use sizes the stream; a role's own cap then applies.
        let mixed = LiveConfiguration.defaultCapture.sized(for: [caps(1280), caps(2560)])
        #expect(LivePicture.size(points: CGSize(width: 3440, height: 1440), scale: 1, capture: mixed, role: caps(1280)) == PixelSize(width: 1280, height: 536))
    }

    /// Item 2: never more pixels than points, at any cap; the cap still applies below that.
    @Test func neverMorePixelsThanPoints() {
        for (w, h, scale) in [(3024, 1964, CGFloat(2)), (2880, 1800, 2), (1920, 1080, 1), (3440, 1440, 1), (5120, 2880, 2)] {
            for cap in [1568, 2560, 4096] {
                let s = sent(w, h, scale: scale, caps(cap)).sent
                #expect(CGFloat(s.longSide) <= CGFloat(max(w, h)) / scale && s.longSide <= cap, "\(w)x\(h) at \(scale)x cap \(cap): \(s)")
            }
        }
        #expect(sent(3024, 1964, scale: 2, caps(2560)).sent == PixelSize(width: 1512, height: 982), "not 2560x1663")
        #expect((1436...1440).contains(sent(3024, 1964, scale: 2, caps(1440)).sent.longSide), "below the points, the cap (even sizes, the display's shape)")
    }

    /// Item 5: the readiness check draws its probes at the size the loop sends on the display.
    @Test func theCheckDrawsItsProbesAtTheSentSize() async throws {
        let wide = (points: CGSize(width: 3440, height: 1440), scale: CGFloat(1))
        for (role, want) in [(caps(1280), CGSize(width: 1280, height: 536)), (caps(2560), CGSize(width: 2560, height: 1072))] {
            let probes = try await SetupChecker.probeSource(count: 3, for: role, display: wide).probes()
            for p in probes {
                #expect(p.frame.encoded.pixelSize == want)
                #expect(p.frame.info.geometry.frame.size == wide.points)
            }
        }
        // A correct click on the picture hits its target (the layout is centred on that screen).
        let source = SetupChecker.probeSource(count: 1, for: caps(2560), display: wide)
        let probe = try #require(try await source.probes().first)
        let mapper = CoordinateMapper(geometry: probe.frame.info.geometry, pictureSize: probe.frame.encoded.pixelSize)
        var rng = SplitMix(seed: 7)
        let layout = SyntheticProbeSource.layout(rng: &rng)
        let target = layout[Int(rng.next() % UInt64(layout.count))].rect.offsetBy(dx: (3440 - 1280) / 2, dy: (1440 - 800) / 2)
        let k: CGFloat = 2560.0 / 3440.0 // one type with `target`'s: no CGFloat and Double mixed
        #expect(probe.hitTest(ActionPoint(Int((target.midX * k).rounded()), Int((target.midY * k).rounded())), mapper))
        // No display known (headless): the default screen at the cap, as before.
        #expect(try await SetupChecker.probeSource(count: 1, for: caps(1280), display: (.zero, 1)).probes()[0].frame.encoded.pixelSize
            == CGSize(width: 1280, height: 800))
    }

    /// Item 3: everything in screen points is the same at the new size: a click maps to the same
    /// point, and the stale check answers the same.
    @Test func screenPointsStayTheSameAtTheNewSize() {
        let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 3440, height: 1440), scale: 1)
        let small = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 1280, height: 536))
        let big = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 2560, height: 1072))
        #expect(big.screenPoint(ActionPoint(1280, 536)) == CGPoint(x: 1720, y: 720))
        #expect(abs(small.screenPoint(ActionPoint(640, 268)).x - big.screenPoint(ActionPoint(1280, 536)).x) < 2)
        for stream in [PixelSize(width: 1342, height: 562), PixelSize(width: 2560, height: 1072)] {
            let source = CaptureFrameSource(configuration: LiveConfiguration.defaultCapture, producer: Idle(), clock: SystemCaptureClock())
            let seen = source.ingest(CapturedFrame(pixelBuffer: picture(stream, dark: nil), capturedAt: MonotonicInstant(nanoseconds: 1), geometry: geometry))!.id
            // A 40x40-pt control at (3000, 1200) turns dark.
            _ = source.ingest(CapturedFrame(pixelBuffer: picture(stream, dark: CGRect(x: 3000, y: 1200, width: 40, height: 40)),
                                            capturedAt: MonotonicInstant(nanoseconds: 2), geometry: geometry))
            #expect(source.hasChanged(since: seen, until: nil, near: CGPoint(x: 3020, y: 1220), radius: 48), "\(stream)")
            #expect(!source.hasChanged(since: seen, until: nil, near: CGPoint(x: 500, y: 300), radius: 48), "\(stream)")
        }
    }

    /// Item 4: the cost at 2560x1072 (printed): encoding, the change detector per frame, and
    /// the frame store's memory for 30 seconds.
    @Test func theCostAt2560() throws {
        let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 3440, height: 1440), scale: 1)
        let encoder = FrameEncoder()
        var report: [String] = []
        for stream in [PixelSize(width: 1342, height: 562), PixelSize(width: 2560, height: 1072)] {
            let pb = picture(stream, dark: CGRect(x: 100, y: 100, width: 800, height: 300))
            _ = try encoder.encode(pb, as: .jpeg(quality: 0.7), maxLongSide: 2560) // warm up
            var encodeNs: [UInt64] = [], detectNs: [UInt64] = []
            var bytes = 0
            for _ in 0..<5 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                bytes = try encoder.encode(pb, as: .jpeg(quality: 0.7), maxLongSide: 2560).data.count
                encodeNs.append(DispatchTime.now().uptimeNanoseconds - t0)
            }
            let detector = ChangeDetector()
            _ = detector.process(pb, geometry: geometry)
            var thumb = 0
            for _ in 0..<20 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                thumb = detector.process(pb, geometry: geometry)!.thumbnail.pixels.count
                detectNs.append(DispatchTime.now().uptimeNanoseconds - t0)
            }
            let ms = { (v: [UInt64]) in Double(v.sorted()[v.count / 2]) / 1e6 }
            let ring = Double(thumb * LiveConfiguration.defaultCapture.ringCapacity) / 1e6
            let full = Double(stream.width * stream.height * 3 / 2) / 1e6
            report.append("\(stream): encode \(String(format: "%.1f", ms(encodeNs))) ms (\(bytes / 1024) KB JPEG), detector \(String(format: "%.2f", ms(detectNs))) ms a frame, "
                          + "store \(String(format: "%.1f", ring)) MB of thumbnails for 30 s + \(LiveConfiguration.defaultCapture.pixelRetention) full frames of \(String(format: "%.1f", full)) MB")
            #expect(ms(detectNs) < 16, "the detector keeps up with 60 frames a second")
        }
        print("[T7 cost] " + report.joined(separator: " | "))
    }
}

private final class Idle: FrameProducer, @unchecked Sendable {
    func start(displayID: CGDirectDisplayID?, handler: @escaping @Sendable (CapturedFrame) -> Void) async throws {}
    func stop() async {}
}

/// A light-gray stream picture, with an optional dark rectangle given in screen points (3440 wide).
private func picture(_ size: PixelSize, dark: CGRect?) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
    precondition(CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &pb) == kCVReturnSuccess)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    for r in 0..<size.height { memset(y + r * row, 230, size.width) }
    if let d = dark {
        let k = CGFloat(size.width) / 3440
        for r in Int(d.minY * k)..<min(size.height, Int(d.maxY * k)) { memset(y + r * row + Int(d.minX * k), 20, Int(d.width * k)) }
    }
    let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    let cRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    for r in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) { memset(c + r * cRow, 128, CVPixelBufferGetWidthOfPlane(buffer, 1) * 2) }
    return buffer
}
