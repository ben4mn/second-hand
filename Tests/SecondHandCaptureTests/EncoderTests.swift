import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SecondHandCore
import Testing
@testable import SecondHandCapture

func decode(_ data: Data) -> CGImage? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

/// Mean gray value of a small region of a decoded image.
func gray(_ image: CGImage, x: Int, y: Int, w: Int = 4, h: Int = 4) -> Double {
    let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
    var total = 0.0
    for yy in y..<(y + h) {
        for xx in x..<(x + w) {
            // CGContext memory is top-down for this bitmap.
            let o = (yy * image.width + xx) * 4
            let sum: Int = Int(p[o]) + Int(p[o + 1]) + Int(p[o + 2])
            total += Double(sum) / 3
        }
    }
    return total / Double(w * h)
}

@Suite struct EncoderTests {
    let encoder = FrameEncoder()
    /// Left half black, right half white.
    let split = Scene(width: 1280, height: 800, background: 255, rects: [LumaRect(x: 0, y: 0, w: 640, h: 800, luma: 0)]).render()

    @Test func targetSize() {
        #expect(FrameEncoder.targetSize(for: PixelSize(width: 2880, height: 1800), maxLongSide: 1280) == PixelSize(width: 1280, height: 800))
        #expect(FrameEncoder.targetSize(for: PixelSize(width: 1800, height: 2880), maxLongSide: 1000) == PixelSize(width: 625, height: 1000))
        #expect(FrameEncoder.targetSize(for: PixelSize(width: 800, height: 500), maxLongSide: 1280) == PixelSize(width: 800, height: 500))
        #expect(FrameEncoder.targetSize(for: PixelSize(width: 800, height: 500), maxLongSide: nil) == PixelSize(width: 800, height: 500))
        #expect(FrameEncoder.targetSize(for: PixelSize(width: 800, height: 500), maxLongSide: 0) == PixelSize(width: 800, height: 500))
        #expect(FrameEncoder.targetSize(for: PixelSize(width: 4000, height: 2), maxLongSide: 100) == PixelSize(width: 100, height: 1))
    }

    @Test(arguments: [
        (nil as Int?, 1280, 800),
        (1022 as Int?, 1022, 639),
        (640 as Int?, 640, 400),
        (5000 as Int?, 1280, 800),
    ])
    func jpegDimensionsAndRoundTrip(maxLongSide: Int?, w: Int, h: Int) throws {
        let (data, size) = try encoder.encode(split, as: .jpeg(quality: 0.8), maxLongSide: maxLongSide)
        #expect(size == PixelSize(width: w, height: h))
        #expect(data.starts(with: [0xFF, 0xD8, 0xFF]))
        let image = try #require(decode(data))
        #expect(image.width == w && image.height == h)
        #expect(gray(image, x: w / 8, y: h / 2) < 20)
        #expect(gray(image, x: w * 7 / 8, y: h / 2) > 235)
        // Size sanity: a two-tone 1 MP JPEG is small, but not empty.
        #expect(data.count > 1_000 && data.count < 200_000)
    }

    @Test func pngRoundTripIsExact() throws {
        let (data, size) = try encoder.encode(split, as: .png, maxLongSide: 320)
        #expect(size == PixelSize(width: 320, height: 200))
        #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        let image = try #require(decode(data))
        #expect(image.width == 320 && image.height == 200)
        #expect(gray(image, x: 10, y: 100) < 3)
        #expect(gray(image, x: 300, y: 100) > 252)
    }

    @Test func jpegQualityAffectsSize() throws {
        // A busy picture: stripes of many grays.
        var rects: [LumaRect] = []
        for i in 0..<160 { rects.append(LumaRect(x: i * 8, y: (i * 37) % 700, w: 5, h: 100, luma: UInt8(truncatingIfNeeded: i * 53))) }
        let busy = Scene(width: 1280, height: 800, background: 128, rects: rects).render()
        let low = try encoder.encode(busy, as: .jpeg(quality: 0.2), maxLongSide: nil).data
        let high = try encoder.encode(busy, as: .jpeg(quality: 0.95), maxLongSide: nil).data
        #expect(low.count < high.count)
        // Out-of-range qualities are clamped rather than failing.
        #expect(try !encoder.encode(busy, as: .jpeg(quality: 7), maxLongSide: 100).data.isEmpty)
    }

    @Test func encodesBGRABuffersToo() throws {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, 200, 100, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        let (data, size) = try encoder.encode(pb!, as: .jpeg(quality: 0.8), maxLongSide: 100)
        #expect(size == PixelSize(width: 100, height: 50))
        #expect(decode(data)?.width == 100)
    }

    @Test func encodedFrameFromSourceDecodes() async throws {
        let (source, _, clock) = makeSource()
        let info = source.push(split, clock: clock)
        let e = try await source.encode(info.id, as: .jpeg(quality: 0.8), maxLongSide: 1022)
        #expect(e.pixelSize == CGSize(width: 1022, height: 639))
        #expect(e.encoding.mimeType == "image/jpeg")
        let image = try #require(decode(e.data))
        #expect(CGSize(width: image.width, height: image.height) == e.pixelSize)
    }
}
