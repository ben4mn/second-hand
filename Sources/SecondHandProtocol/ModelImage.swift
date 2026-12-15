import CoreGraphics
import Foundation

/// How a model's server resizes pictures before the model sees them, for models
/// that answer in pixels of that resized picture (`ModelCoordinateSpace.resizedPixels`).
///
/// This is the Qwen2.5-VL "smart resize": each side becomes a multiple of `factor`,
/// and the area is scaled into `minPixels...maxPixels` keeping the aspect ratio.
/// Ollama applies it to Qwen2.5-VL-based models (Qwen2.5-VL, UI-TARS-1.5, Holo1.5):
/// a 1280x800 picture is seen as 1288x812, a 768x480 one is upscaled to 1148x728.
public struct ImageResizeRule: Hashable, Sendable, Codable {
    public var factor: Int
    public var minPixels: Int
    public var maxPixels: Int

    public init(factor: Int, minPixels: Int, maxPixels: Int) {
        self.factor = factor
        self.minPixels = minPixels
        self.maxPixels = maxPixels
    }

    /// Ollama's rule for Qwen2.5-VL-based models (measured 2026-12-14).
    public static let qwen25VL = ImageResizeRule(factor: 28, minPixels: 1024 * 28 * 28, maxPixels: 16384 * 28 * 28)

    /// The size the model sees for a picture of `size`.
    public func resized(_ size: CGSize) -> CGSize {
        let f = Double(max(1, factor))
        let h = Double(size.height), w = Double(size.width)
        guard h > 0, w > 0 else { return size }
        var hBar = max(f, (h / f).rounded(.toNearestOrEven) * f)
        var wBar = max(f, (w / f).rounded(.toNearestOrEven) * f)
        if hBar * wBar > Double(maxPixels) {
            let beta = (h * w / Double(maxPixels)).squareRoot()
            hBar = max(f, (h / beta / f).rounded(.down) * f)
            wBar = max(f, (w / beta / f).rounded(.down) * f)
        } else if hBar * wBar < Double(minPixels) {
            let beta = (Double(minPixels) / (h * w)).squareRoot()
            hBar = (h * beta / f).rounded(.up) * f
            wBar = (w * beta / f).rounded(.up) * f
        }
        return CGSize(width: wBar, height: hBar)
    }
}

/// The coordinates a model actually answers in. Measured per model: some models
/// answer on a 0...1000 grid even when asked for pixels.
public enum ModelCoordinateSpace: String, Hashable, Sendable, Codable, CaseIterable {
    /// Pixels of the picture as sent.
    case pixels
    /// 0...1000 on each axis, x first.
    case norm1000
    /// Pixels of the picture after the server resized it (see `ImageResizeRule`).
    case resizedPixels
}

/// A JSON value, for per-model request parameters in the catalog.
public enum JSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// The value as a Foundation JSON object (for `JSONSerialization`).
    public var foundationValue: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? Int(n) as Any : n as Any
        case .string(let s): s
        case .array(let a): a.map(\.foundationValue)
        case .object(let o): o.mapValues(\.foundationValue)
        }
    }
}
