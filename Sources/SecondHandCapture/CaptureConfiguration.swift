import CoreGraphics
import CoreVideo
import SecondHandCore

/// Settings for a `CaptureFrameSource`.
public struct CaptureConfiguration: Hashable, Sendable {
    /// Display to capture; nil means the main display (the one with the menu bar).
    /// v1 captures one display at a time; see `CaptureFrameSource.switchDisplay(to:)`.
    public var displayID: CGDirectDisplayID?
    /// Picks the stream's output size from the display's pixel size.
    public var tileBudget: TileBudget
    /// The stream's long side is at most the display's long side in points
    /// (`TileBudgetSizer.outputSize(points:scale:budget:atMostOnePixelPerPoint:)`).
    public var atMostOnePixelPerPoint = false
    /// Target frame rate. The stream's `minimumFrameInterval` is 1/(2 x targetFps)
    /// so a frame is never held back waiting for the next slot.
    public var targetFps: Int
    /// ScreenCaptureKit surface pool size (clamped to 6...8).
    public var queueDepth: Int
    /// Draw the mouse cursor into frames. Off by default: our own synthetic pointer
    /// moves would otherwise count as screen changes.
    public var showsCursor: Bool
    /// Frames kept for `frameInfo` / `hasChanged` (metadata + luma thumbnail).
    public var ringCapacity: Int
    /// Newest frames that keep their pixel buffers (encodable). Kept below
    /// `queueDepth` so the stream never runs out of surfaces.
    public var pixelRetention: Int
    /// Exclude this process's windows (all of Second Hand, including the overlay).
    public var excludeCurrentProcess: Bool
    /// Also exclude these apps.
    public var excludedBundleIDs: Set<String>
    /// Change detection thresholds.
    public var changeDetection: ChangeDetectionConfig
    /// During `waitForSettle(after:)`, if no frame has arrived for this long, take
    /// one still frame of the same content (`SCScreenshotManager`) and ingest it.
    /// The stream can fail to deliver an isolated change (seen in the macOS 15 VM:
    /// about one in three single updates never produced a frame until the next
    /// change), and a settle wait must not mistake that for "nothing happened".
    /// Nil turns it off.
    public var stillRefreshMs: Int?

    public init(displayID: CGDirectDisplayID? = nil, tileBudget: TileBudget = .default, targetFps: Int = 30,
                queueDepth: Int = 6, showsCursor: Bool = false, ringCapacity: Int = 90, pixelRetention: Int = 3,
                excludeCurrentProcess: Bool = true, excludedBundleIDs: Set<String> = [],
                changeDetection: ChangeDetectionConfig = .default, stillRefreshMs: Int? = 150) {
        self.displayID = displayID
        self.tileBudget = tileBudget
        self.targetFps = min(120, max(1, targetFps))
        self.queueDepth = min(8, max(6, queueDepth))
        self.showsCursor = showsCursor
        self.ringCapacity = max(1, ringCapacity)
        self.pixelRetention = max(1, min(pixelRetention, self.queueDepth - 2))
        self.excludeCurrentProcess = excludeCurrentProcess
        self.excludedBundleIDs = excludedBundleIDs
        self.changeDetection = changeDetection
        self.stillRefreshMs = stillRefreshMs.map { max(16, $0) }
    }

    /// `minimumFrameInterval` in seconds: 1 / (2 x targetFps).
    public var minimumFrameInterval: Double { 1 / (2 * Double(targetFps)) }

    /// Pixel format of captured frames: NV12, full range (420f).
    public static let pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
}

/// One complete frame from a producer.
struct CapturedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    /// CLOCK_UPTIME_RAW nanoseconds.
    let capturedAt: MonotonicInstant
    let geometry: DisplayGeometry
}

/// Where frames come from. The ScreenCaptureKit adapter implements this; tests
/// use synthetic producers so all logic runs without screen access.
protocol FrameProducer: AnyObject, Sendable {
    /// Starts delivering complete frames of `displayID` (nil: main display) to `handler`,
    /// one at a time, in capture order.
    func start(displayID: CGDirectDisplayID?, handler: @escaping @Sendable (CapturedFrame) -> Void) async throws
    func stop() async
    /// Delivers one fresh frame through the running handler, outside the stream's
    /// own schedule. Returns false if not running or it could not capture.
    func refresh() async -> Bool
    /// Whether `refresh()` can work at all (settle waits only poll if it can).
    var supportsRefresh: Bool { get }
}

extension FrameProducer {
    func refresh() async -> Bool { false }
    var supportsRefresh: Bool { false }
}
