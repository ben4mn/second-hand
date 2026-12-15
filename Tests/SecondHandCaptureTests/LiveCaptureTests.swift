import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SecondHandCore
import Testing
@testable import SecondHandCapture

private let liveEnabled = ProcessInfo.processInfo.environment["SH_LIVE_CAPTURE"] == "1"

/// Real ScreenCaptureKit capture. Opt-in, test VM only:
///
///     scripts/vm/run-e2e.sh --live-tests --suite capture
///
/// Needs Screen Recording permission for the process running the tests; it never
/// asks for it. Opens small windows of its own and animates them.
@Suite(.serialized, .enabled(if: liveEnabled, "set SH_LIVE_CAPTURE=1 to run live capture"))
@MainActor
struct LiveCaptureTests {
    @Test func streamsCompleteFramesWithCorrectGeometry() async throws {
        try await requireCapture()
        // A window that changes color every 16 ms. Our own process is normally
        // excluded from capture, so this test turns that off.
        let main = CGMainDisplayID()
        let bounds = CGDisplayBounds(main)
        let (window, view) = makeWindow(NSRect(x: 40, y: 40, width: 240, height: 240), level: .floating)
        defer { window.close() }

        let config = CaptureConfiguration(displayID: main, targetFps: 30, excludeCurrentProcess: false)
        let source = CaptureFrameSource(configuration: config)
        let counter = Counter()
        let stream = source.frames
        let consumer = Task { for await _ in stream { counter.add() } }

        try await source.start()
        let animator = Animator(view)
        animator.start()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let animatingCount = counter.value
        // While the window keeps animating the screen never settles.
        let busy = await source.waitForSettle(after: nil, minQuietMs: 100, timeoutMs: 400)
        animator.stop()
        let stoppedAt = MonotonicInstant.now()
        let quiet = await source.waitForSettle(after: nil, minQuietMs: 100, timeoutMs: 2000)
        let settleMs = MonotonicInstant.now().seconds(since: stoppedAt) * 1000
        // Idle: frames per second with nothing moving.
        let idleStart = counter.value
        let idleFrom = try #require(source.latest())
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let idleFrames = counter.value - idleStart
        let idleEnd = max(idleFrom.id.rawValue, source.latest()?.id.rawValue ?? 0)
        let idleScores = (idleFrom.id.rawValue ..< idleEnd).compactMap { source.frameInfo(FrameID($0 + 1))?.changeScore }
        let idleChangedAtWindow = source.hasChanged(since: idleFrom.id, near: CGPoint(x: 160, y: bounds.height - 160), radius: 60)
        let stable = try #require(source.latest())

        // One more change inside the window, then settle on it.
        let center = CGPoint(x: 40 + 120, y: bounds.height - 40 - 120)  // global, top-left origin
        view.layer?.backgroundColor = NSColor.black.cgColor
        CATransaction.flush()
        let beforeStep = counter.value
        let step = await source.waitForSettle(after: stable.id, minQuietMs: 100, timeoutMs: 1500)
        print("[live] stable \(stable.id), frames during the one-change wait: \(counter.value - beforeStep)")
        let changedNear = source.hasChanged(since: stable.id, near: center, radius: 60)
        let changedFar = source.hasChanged(since: stable.id, near: CGPoint(x: bounds.maxX - 100, y: bounds.maxY - 100), radius: 60)

        let latest = try #require(source.latest())
        let encoded = try await source.encode(latest.id, as: .jpeg(quality: 0.8), maxLongSide: 1022)
        await source.stop()
        _ = await consumer.value

        let fps = Double(animatingCount) / 3
        let pixelSize = PixelSize(width: Int(bounds.width * latest.geometry.scale), height: Int(bounds.height * latest.geometry.scale))
        let expected = TileBudgetSizer.outputSize(for: pixelSize, budget: config.tileBudget)
        print("[live] fps animating \(String(format: "%.1f", fps)) (target \(config.targetFps), min interval \(config.minimumFrameInterval * 1000) ms); idle \(idleFrames) frames/s, max change score \(idleScores.max() ?? 0)")
        print("[live] display \(main) \(bounds) scale \(latest.geometry.scale); picture \(latest.pictureSize); jpeg \(encoded.data.count / 1024) KB \(encoded.pixelSize)")
        print("[live] settle while animating: \(busy); after stop: \(quiet) in \(String(format: "%.0f", settleMs)) ms")
        print("[live] one change: \(step); hasChanged near \(changedNear), far \(changedFar); still refreshes so far \(source.stillRefreshes)")
        #expect(fps > 20, "only \(fps) fps while animating")
        #expect(fps <= Double(2 * config.targetFps) + 3)
        // Idle frames may still arrive (the VM desktop is not perfectly still), but our
        // stopped window must not read as changed.
        #expect(!idleChangedAtWindow)
        #expect(latest.geometry.displayID == main)
        #expect(latest.geometry.frame == bounds)
        #expect(latest.geometry.scale >= 1)
        #expect(latest.pictureSize == expected.cgSize)
        #expect(TileBudget.default.tiles(for: expected) <= 768)
        #expect(encoded.pixelSize.width <= 1022)
        let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(CGSize(width: image.width, height: image.height) == encoded.pixelSize)
        #expect(busy.timedOut)
        #expect(!quiet.timedOut)
        #expect(settleMs < 400)
        #expect(step.changed && !step.timedOut)
        #expect(changedNear)
        #expect(!changedFar)
    }

    /// Whole-app exclusion: no window of this process shows up in frames, whether it
    /// existed when capture started or appeared later, at normal or overlay level.
    @Test func excludesEveryWindowOfThisProcess() async throws {
        try await requireCapture()
        let main = CGMainDisplayID()
        let bounds = CGDisplayBounds(main)
        let magenta = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)

        // Case 1: capture starts while this process has no window on screen.
        let excluded = CaptureFrameSource(configuration: CaptureConfiguration(displayID: main, excludeCurrentProcess: true))
        try await excluded.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        let normalRect = NSRect(x: 300, y: 200, width: 200, height: 200)
        let panelRect = NSRect(x: 600, y: 200, width: 200, height: 200)
        let (normal, nv) = makeWindow(normalRect, level: .normal)
        let (panel, pv) = makeWindow(panelRect, level: .screenSaver)
        defer { normal.close(); panel.close() }
        for v in [nv, pv] { v.layer?.backgroundColor = magenta.cgColor }
        CATransaction.flush()
        let probes = [centerTopLeft(normalRect, bounds), centerTopLeft(panelRect, bounds)]

        let late = try await sample(excluded, at: probes)
        await excluded.stop()

        // Control: the same windows ARE visible when we do not exclude ourselves,
        // so the probe really looks at them.
        let control = CaptureFrameSource(configuration: CaptureConfiguration(displayID: main, excludeCurrentProcess: false))
        try await control.start()
        let seen = try await sample(control, at: probes)
        await control.stop()

        // Case 2: capture starts while the windows are already on screen.
        let excluded2 = CaptureFrameSource(configuration: CaptureConfiguration(displayID: main, excludeCurrentProcess: true))
        try await excluded2.start()
        let early = try await sample(excluded2, at: probes)
        await excluded2.stop()

        print("[live] exclusion probes (normal, screen-saver level): control \(seen); windows opened after start \(late); before start \(early)")
        #expect(seen.allSatisfy(isMagenta), "control capture does not show our windows: \(seen)")
        #expect(!late.contains(where: isMagenta), "our windows opened after capture started are in frames: \(late)")
        #expect(!early.contains(where: isMagenta), "our windows open before capture started are in frames: \(early)")
    }
}

// MARK: Helpers

@MainActor
private func requireCapture() async throws {
    await runAppKit()
    guard CaptureFrameSource.hasScreenRecordingPermission else {
        Issue.record("[live] Screen Recording permission is not granted to the test runner; not requesting it.")
        throw CancellationError()
    }
    let displays = try await CaptureFrameSource.availableDisplays()
    guard !displays.isEmpty else {
        Issue.record("[live] no capturable display (screen locked or display asleep?)")
        throw CancellationError()
    }
}

/// See LiveInputTests.runAppKit: keeps AppKit's run-loop stops away from the test
/// runner's plain CFRunLoopRun, which would otherwise exit(0) mid-test.
@MainActor
private func runAppKit() async {
    let app = NSApplication.shared
    if app.isRunning { return }
    app.setActivationPolicy(.accessory)
    let rl = CFRunLoopGetMain()
    CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { NSApp.run() } }
    CFRunLoopWakeUp(rl)
    while !NSApp.isRunning { await Task.yield() }
}

@MainActor
private func makeWindow(_ rect: NSRect, level: NSWindow.Level) -> (NSWindow, NSView) {
    let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
    window.level = level
    window.isReleasedWhenClosed = false
    let view = NSView(frame: NSRect(origin: .zero, size: rect.size))
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor.white.cgColor
    window.contentView = view
    window.orderFrontRegardless()
    return (window, view)
}

/// Center of an AppKit (bottom-left origin) rect on the main display, as a global top-left point.
private func centerTopLeft(_ r: NSRect, _ display: CGRect) -> CGPoint {
    CGPoint(x: r.midX, y: display.height - r.midY)
}

private struct RGB: CustomStringConvertible, Sendable {
    let r: Int, g: Int, b: Int
    var description: String { "(\(r),\(g),\(b))" }
}

private func isMagenta(_ c: RGB) -> Bool { c.r > 200 && c.g < 60 && c.b > 200 }

/// Waits for a quiet screen, encodes the newest frame as PNG and reads the colors at
/// the global points.
private func sample(_ source: CaptureFrameSource, at points: [CGPoint]) async throws -> [RGB] {
    try await Task.sleep(nanoseconds: 400_000_000)
    _ = await source.waitForSettle(after: nil, minQuietMs: 100, timeoutMs: 1500)
    let info = try #require(source.latest())
    let png = try await source.encode(info.id, as: .png, maxLongSide: nil)
    let src = try #require(CGImageSourceCreateWithData(png.data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    let w = image.width, h = image.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = try #require(CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let frame = info.geometry.frame
    return points.map { p in
        let x = min(w - 1, max(0, Int((p.x - frame.minX) / frame.width * CGFloat(w))))
        let y = min(h - 1, max(0, Int((p.y - frame.minY) / frame.height * CGFloat(h))))
        let i = (y * w + x) * 4   // the context's memory is top row first
        return RGB(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
    }
}

/// Changes a view's color every 16 ms on the main actor until stopped.
@MainActor
private final class Animator {
    let view: NSView
    var task: Task<Void, Never>?
    init(_ view: NSView) { self.view = view }
    func start() {
        task = Task { @MainActor [view] in
            var hue = 0.0
            while !Task.isCancelled {
                hue = (hue + 0.05).truncatingRemainder(dividingBy: 1)
                view.layer?.backgroundColor = NSColor(calibratedHue: hue, saturation: 1, brightness: 1, alpha: 1).cgColor
                CATransaction.flush()
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
    }
    func stop() {
        task?.cancel()
        task = nil
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
