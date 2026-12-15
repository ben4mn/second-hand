import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import SecondHandCore

// The thin ScreenCaptureKit adapter. Everything that can be tested without a
// screen lives elsewhere; this file only talks to SCK.

public enum CaptureError: Error, Hashable, Sendable {
    case displayNotFound(CGDirectDisplayID)
    case noDisplays
}

final class ScreenCaptureKitProducer: NSObject, FrameProducer, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let configuration: CaptureConfiguration
    private let queue = DispatchQueue(label: "com.ben4mn.secondhand.capture", qos: .userInteractive)
    // Guarded by `lock`.
    private let lock = NSLock()
    private var stream: SCStream?
    private var geometry: DisplayGeometry?
    private var handler: (@Sendable (CapturedFrame) -> Void)?

    init(configuration: CaptureConfiguration) {
        self.configuration = configuration
    }

    func start(displayID: CGDirectDisplayID?, handler: @escaping @Sendable (CapturedFrame) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let target = displayID ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == target }) ?? (displayID == nil ? content.displays.first : nil) else {
            throw content.displays.isEmpty ? CaptureError.noDisplays : CaptureError.displayNotFound(target)
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter { app in
            (configuration.excludeCurrentProcess && app.processID == pid)
                || configuration.excludedBundleIDs.contains(app.bundleIdentifier)
        }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

        let bounds = CGDisplayBounds(display.displayID)
        let scale = CGFloat(filter.pointPixelScale)
        let geometry = DisplayGeometry(displayID: display.displayID, frame: bounds, scale: scale)
        let source = PixelSize(width: Int((bounds.width * scale).rounded()), height: Int((bounds.height * scale).rounded()))
        let output = TileBudgetSizer.outputSize(for: source, budget: configuration.tileBudget)

        let config = SCStreamConfiguration()
        config.width = output.width
        config.height = output.height
        config.pixelFormat = CaptureConfiguration.pixelFormat
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(2 * configuration.targetFps))
        config.queueDepth = configuration.queueDepth
        config.showsCursor = configuration.showsCursor
        config.colorSpaceName = CGColorSpace.sRGB
        config.scalesToFit = true
        config.capturesAudio = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock {
            self.stream = stream
            self.geometry = geometry
            self.handler = handler
        }
        Log.capture.info("starting capture of display \(display.displayID) at \(output.width)x\(output.height), scale \(scale)")
        try await stream.startCapture()
    }

    func stop() async {
        let stream = lock.withLock { () -> SCStream? in
            defer { self.stream = nil; self.handler = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        let (handler, geometry) = lock.withLock { (self.handler, self.geometry) }
        guard let handler, let geometry else { return }
        let capturedAt = (info[.displayTime] as? UInt64).map(Self.uptimeInstant(machTime:)) ?? .now()
        handler(CapturedFrame(pixelBuffer: pixelBuffer, capturedAt: capturedAt, geometry: geometry))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Log.capture.error("capture stream stopped: \(error.localizedDescription, privacy: .public)")
    }

    /// Converts mach absolute time to CLOCK_UPTIME_RAW nanoseconds (the same clock).
    static func uptimeInstant(machTime: UInt64) -> MonotonicInstant {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ns = machTime / UInt64(tb.denom) * UInt64(tb.numer) + (machTime % UInt64(tb.denom)) * UInt64(tb.numer) / UInt64(tb.denom)
        let now = MonotonicInstant.now()
        return ns <= now.nanoseconds ? MonotonicInstant(nanoseconds: ns) : now
    }
}

extension CaptureFrameSource {
    /// Displays that can be captured, with their geometry (global points, top-left origin).
    public static func availableDisplays() async throws -> [DisplayGeometry] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        return content.displays.map { d in
            let bounds = CGDisplayBounds(d.displayID)
            let scale = bounds.width > 0 ? CGFloat(d.width) / bounds.width : 1
            let mode = CGDisplayCopyDisplayMode(d.displayID)
            let pixelScale = mode.map { CGFloat($0.pixelWidth) / max(1, CGFloat($0.width)) } ?? scale
            return DisplayGeometry(displayID: d.displayID, frame: bounds, scale: pixelScale)
        }
    }

    /// True if this process may capture the screen (does not prompt).
    public static var hasScreenRecordingPermission: Bool { CGPreflightScreenCaptureAccess() }
}
