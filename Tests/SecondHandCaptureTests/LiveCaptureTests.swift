import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SecondHandCore
import Testing
@testable import SecondHandCapture

private let liveEnabled = ProcessInfo.processInfo.environment["SH_LIVE_CAPTURE"] == "1"

/// Real ScreenCaptureKit capture. Opt-in: `SH_LIVE_CAPTURE=1 swift test --filter LiveCaptureTests`.
/// Needs Screen Recording permission for the process running the tests; it never
/// asks for it. Opens a small animating window for 3 s.
@Suite(.serialized, .enabled(if: liveEnabled, "set SH_LIVE_CAPTURE=1 to run live capture"))
@MainActor
struct LiveCaptureTests {
    @Test func streamsCompleteFramesWithCorrectGeometry() async throws {
        guard CaptureFrameSource.hasScreenRecordingPermission else {
            Issue.record("[live] Screen Recording permission is not granted to the test runner; not requesting it.")
            return
        }
        let displays = try await CaptureFrameSource.availableDisplays()
        guard !displays.isEmpty else {
            Issue.record("[live] no capturable display (screen locked or display asleep?)")
            return
        }

        // A small window that changes color every 16 ms. Our own process is normally
        // excluded from capture, so this test turns that off.
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let main = CGMainDisplayID()
        let bounds = CGDisplayBounds(main)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 240, height: 240), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.level = .floating
        window.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 240))
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }

        let config = CaptureConfiguration(displayID: main, targetFps: 30, excludeCurrentProcess: false)
        let source = CaptureFrameSource(configuration: config)
        let counter = Counter()
        let stream = source.frames
        let consumer = Task { for await _ in stream { counter.add() } }

        try await source.start()
        let started = MonotonicInstant.now()
        var hue = 0.0
        while MonotonicInstant.now().seconds(since: started) < 3 {
            hue = (hue + 0.05).truncatingRemainder(dividingBy: 1)
            view.layer?.backgroundColor = NSColor(calibratedHue: hue, saturation: 1, brightness: 1, alpha: 1).cgColor
            CATransaction.flush()
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        let latest = try #require(source.latest())
        let encoded = try await source.encode(latest.id, as: .jpeg(quality: 0.8), maxLongSide: 1022)
        let settle = await source.waitForSettle(after: nil, minQuietMs: 50, timeoutMs: 500)
        await source.stop()
        _ = await consumer.value

        let count = counter.value
        let pixelSize = PixelSize(width: Int(bounds.width * latest.geometry.scale), height: Int(bounds.height * latest.geometry.scale))
        let expected = TileBudgetSizer.outputSize(for: pixelSize, budget: config.tileBudget)
        print("[live] \(count) complete frames in 3 s; display \(main) \(bounds) scale \(latest.geometry.scale); picture \(latest.pictureSize); jpeg \(encoded.data.count / 1024) KB \(encoded.pixelSize); settle \(settle)")
        #expect(count > 20, "only \(count) frames in 3 s")
        #expect(count <= 3 * 2 * config.targetFps + 10)
        #expect(latest.geometry.displayID == main)
        #expect(latest.geometry.frame == bounds)
        #expect(latest.geometry.scale >= 1)
        #expect(latest.pictureSize == expected.cgSize)
        #expect(TileBudget.default.tiles(for: expected) <= 768)
        #expect(encoded.pixelSize.width <= 1022)
        let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(CGSize(width: image.width, height: image.height) == encoded.pixelSize)
        #expect(source.hasChanged(since: FrameID(1), near: nil, radius: 0))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
