import CoreImage
import CoreVideo
import Foundation
import ImageIO
import SecondHandCore

/// Encodes captured pixel buffers (NV12 or BGRA) to JPEG/PNG for a model.
///
/// Core Image reads the IOSurface directly (no CPU copy of the source), converts
/// YCbCr to RGB, downscales with high-quality downsampling on the GPU, and writes
/// the file in one pass. The only full-size allocation is the output image.
public final class FrameEncoder: @unchecked Sendable {
    // CIContext is thread-safe; the class holds nothing else mutable.
    private let context: CIContext
    private let colorSpace: CGColorSpace

    public init() {
        colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        context = CIContext(options: [
            .workingColorSpace: colorSpace,
            .outputColorSpace: colorSpace,
            .cacheIntermediates: false,
            .name: "SecondHandCapture.FrameEncoder",
        ])
    }

    /// Output size for a source of `size` with an optional long-side cap. Never upscales.
    public static func targetSize(for size: PixelSize, maxLongSide: Int?) -> PixelSize {
        guard let cap = maxLongSide, cap > 0, size.longSide > cap else { return size }
        let k = Double(cap) / Double(size.longSide)
        return PixelSize(width: max(1, Int((Double(size.width) * k).rounded())),
                         height: max(1, Int((Double(size.height) * k).rounded())))
    }

    /// Encodes `pixelBuffer`. Throws `FrameSourceError.encodingFailed`.
    public func encode(_ pixelBuffer: CVPixelBuffer, as encoding: ImageEncoding, maxLongSide: Int?) throws -> (data: Data, size: PixelSize) {
        let source = PixelSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        guard source.width > 0, source.height > 0 else { throw FrameSourceError.encodingFailed("empty pixel buffer") }
        let target = Self.targetSize(for: source, maxLongSide: maxLongSide)

        var image = CIImage(cvPixelBuffer: pixelBuffer)
        if target != source {
            let sx = CGFloat(target.width) / CGFloat(source.width)
            let sy = CGFloat(target.height) / CGFloat(source.height)
            image = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy), highQualityDownsample: true)
        }
        image = image.cropped(to: CGRect(x: 0, y: 0, width: target.width, height: target.height))

        let data: Data?
        switch encoding {
        case let .jpeg(quality):
            let q = min(1, max(0, quality))
            let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): q]
            data = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options)
        case .png:
            data = context.pngRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: [:])
        }
        guard let data, !data.isEmpty else { throw FrameSourceError.encodingFailed("Core Image returned no data") }
        return (data, target)
    }
}
