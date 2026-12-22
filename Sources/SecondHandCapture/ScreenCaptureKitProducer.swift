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
    private var filter: SCContentFilter?
    private var streamConfig: SCStreamConfiguration?

    init(configuration: CaptureConfiguration) {
        self.configuration = configuration
    }

    func start(displayID: CGDirectDisplayID?, handler: @escaping @Sendable (CapturedFrame) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let target = displayID ?? CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == target }) ?? (displayID == nil ? content.displays.first : nil) else {
            throw content.displays.isEmpty ? CaptureError.noDisplays : CaptureError.displayNotFound(target)
        }
        let excluded = await Self.excludedApplications(content.applications, configuration: configuration)
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

        let bounds = CGDisplayBounds(display.displayID)
        let scale = CGFloat(filter.pointPixelScale)
        let geometry = DisplayGeometry(displayID: display.displayID, frame: bounds, scale: scale)
        let output = TileBudgetSizer.outputSize(points: bounds.size, scale: scale, budget: configuration.tileBudget,
                                                atMostOnePixelPerPoint: configuration.atMostOnePixelPerPoint)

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
            self.filter = filter
            self.streamConfig = config
        }
        Log.capture.info("starting capture of display \(display.displayID) at \(output.width)x\(output.height), scale \(scale)")
        try await stream.startCapture()
    }

    /// The applications the filter excludes: this process (if configured) and
    /// `excludedBundleIDs`.
    ///
    /// The on-screen content lists only apps that have a window on screen right now.
    /// A process with no window yet (the overlay is created lazily, a test runner,
    /// an agent started from a hotkey) is missing from it, and a filter built from
    /// that list then shows every window it opens later. Exclusion is by application,
    /// so it must name this process even before it has a window: look it up in the
    /// full list, then in the current process's own shareable content.
    static func excludedApplications(_ onScreen: [SCRunningApplication],
                                     configuration: CaptureConfiguration) async -> [SCRunningApplication] {
        let pid = ProcessInfo.processInfo.processIdentifier
        var apps = onScreen.filter { configuration.excludedBundleIDs.contains($0.bundleIdentifier) }
        guard configuration.excludeCurrentProcess else { return apps }
        if let me = onScreen.first(where: { $0.processID == pid }) {
            apps.append(me)
        } else if let me = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            .applications.first(where: { $0.processID == pid }) {
            apps.append(me)
        } else if let me = try? await SCShareableContent.currentProcess.applications.first(where: { $0.processID == pid }) {
            apps.append(me)
        } else {
            Log.capture.error("could not find this process in shareable content; its windows may appear in frames")
        }
        return apps
    }

    func stop() async {
        let stream = lock.withLock { () -> SCStream? in
            defer { self.stream = nil; self.handler = nil; self.filter = nil; self.streamConfig = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
    }

    /// One still frame of the same content, size and format as the stream, delivered
    /// through the stream's handler on the stream's queue.
    var supportsRefresh: Bool { true }

    func refresh() async -> Bool {
        guard let (filter, config) = lock.withLock({ () -> (SCContentFilter, SCStreamConfiguration)? in
            guard let f = self.filter, let c = self.streamConfig else { return nil }
            return (f, c)
        }) else { return false }
        guard let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
              let pixelBuffer = sample.imageBuffer else { return false }
        let box = UncheckedBox(pixelBuffer)
        let capturedAt = MonotonicInstant.now()
        queue.async { [weak self] in
            guard let self else { return }
            let (handler, geometry) = self.lock.withLock { (self.handler, self.geometry) }
            guard let handler, let geometry else { return }
            handler(CapturedFrame(pixelBuffer: box.value, capturedAt: capturedAt, geometry: geometry))
        }
        return true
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

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
