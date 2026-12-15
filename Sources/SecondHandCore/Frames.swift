import CoreGraphics
import Foundation

// Contracts for Eyes (SecondHandCapture implements `FrameSource`).

/// Metadata for one captured frame. The pixels stay inside the frame source
/// until someone asks for an `EncodedFrame`.
public struct FrameInfo: Hashable, Sendable {
    public let id: FrameID
    /// When the frame was captured, on the monotonic clock (`MonotonicInstant.now()`).
    public let capturedAt: MonotonicInstant
    /// The display this frame shows (one frame = one display).
    public let geometry: DisplayGeometry
    /// Pixel size of the captured picture (before any encode-time downscale).
    public let pictureSize: CGSize
    /// How different this frame is from the previous one, 0 (identical) ... 1 (all new).
    public let changeScore: Double

    public init(id: FrameID, capturedAt: MonotonicInstant, geometry: DisplayGeometry, pictureSize: CGSize, changeScore: Double) {
        self.id = id
        self.capturedAt = capturedAt
        self.geometry = geometry
        self.pictureSize = pictureSize
        self.changeScore = changeScore
    }
}

/// Image format for frames sent to a model.
public enum ImageEncoding: Hashable, Sendable {
    /// JPEG with quality 0...1.
    case jpeg(quality: Double)
    case png

    public var mimeType: String {
        switch self {
        case .jpeg: "image/jpeg"
        case .png: "image/png"
        }
    }
}

/// A frame encoded for sending to a model.
public struct EncodedFrame: Hashable, Sendable {
    public let frameID: FrameID
    public let encoding: ImageEncoding
    /// Pixel size of the encoded image. Coordinates in `.pixels` mode refer to this size,
    /// so build the `CoordinateMapper` from it.
    public let pixelSize: CGSize
    public let data: Data
    /// When encoding finished (monotonic). `encodedAt - FrameInfo.capturedAt` is the
    /// "capture→encoded" latency stage.
    public let encodedAt: MonotonicInstant

    public init(frameID: FrameID, encoding: ImageEncoding, pixelSize: CGSize, data: Data, encodedAt: MonotonicInstant) {
        self.frameID = frameID
        self.encoding = encoding
        self.pixelSize = pixelSize
        self.data = data
        self.encodedAt = encodedAt
    }
}

/// Result of `FrameSource.waitForSettle`.
public struct SettleResult: Hashable, Sendable {
    /// The newest frame when the wait ended (nil only if nothing was ever captured).
    public let frameID: FrameID?
    /// True if any frame after the `after` frame differed from it.
    public let changed: Bool
    /// True if the timeout hit before the screen was quiet for `minQuietMs`
    /// (or, with an `after` frame, before any change was seen).
    public let timedOut: Bool
    /// How long the call waited, in nanoseconds.
    public let waitedNanoseconds: UInt64

    public init(frameID: FrameID?, changed: Bool, timedOut: Bool, waitedNanoseconds: UInt64 = 0) {
        self.frameID = frameID
        self.changed = changed
        self.timedOut = timedOut
        self.waitedNanoseconds = waitedNanoseconds
    }

    /// Changed and then went quiet: the normal success case of `wait-change`.
    public var settled: Bool { changed && !timedOut }
}

/// Errors from a frame source.
public enum FrameSourceError: Error, Hashable, Sendable {
    /// The frame was evicted from the source's ring buffer, or never existed.
    case frameUnavailable(FrameID)
    case encodingFailed(String)
    case notRunning
}

/// Eyes: a continuous source of captured frames. Implemented by SecondHandCapture,
/// faked by `FakeFrameSource` in SecondHandTesting.
///
/// Implementations keep a small ring buffer of recent frames so commands bound
/// to a slightly older frame can still be mapped and stale-checked.
/// Synchronous members must be cheap and non-blocking (lock-protected state).
public protocol FrameSource: AnyObject, Sendable {
    /// Every new frame's metadata. Each access returns a new, independent stream
    /// (multicast); it finishes when the source stops.
    var frames: AsyncStream<FrameInfo> { get }

    /// The newest frame, if any.
    func latest() -> FrameInfo?

    /// Metadata for a recent frame still in the ring buffer.
    func frameInfo(_ id: FrameID) -> FrameInfo?

    /// Encodes a buffered frame for a model, downscaling so the long side is at most
    /// `maxLongSide` pixels (nil: no downscale). Throws `FrameSourceError`.
    func encode(_ id: FrameID, as encoding: ImageEncoding, maxLongSide: Int?) async throws -> EncodedFrame

    /// Waits until the screen settles.
    ///
    /// - With `after` set: wait for a frame that differs from `after`, then until no
    ///   frame has changed for `minQuietMs`. This backs `wait-change`.
    /// - With `after == nil`: only wait until the screen is quiet for `minQuietMs`.
    ///
    /// Returns at `timeoutMs` at the latest, with `timedOut == true`. Never throws;
    /// cancellation returns early with `timedOut == true`.
    func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int) async -> SettleResult

    /// True if the screen changed since frame `since`. With `near` (global screen
    /// points), only changes within `radius` points of it count. Used for the
    /// stale-command check before acting on an old frame.
    func hasChanged(since: FrameID, near: CGPoint?, radius: CGFloat) -> Bool

    /// Like `hasChanged(since:near:radius:)`, but only counts frames up to and
    /// including `until` (nil: up to the newest). The agent uses it to ignore changes
    /// its own input caused: a chained command is stale only if the screen changed
    /// near its target before the turn's first input ran.
    func hasChanged(since: FrameID, until: FrameID?, near: CGPoint?, radius: CGFloat) -> Bool
}

extension FrameSource {
    /// Default: ignores `until` (the conservative answer: any change counts).
    public func hasChanged(since: FrameID, until: FrameID?, near: CGPoint?, radius: CGFloat) -> Bool {
        hasChanged(since: since, near: near, radius: radius)
    }
}
