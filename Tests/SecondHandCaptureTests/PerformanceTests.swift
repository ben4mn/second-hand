import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandCapture

/// Timing budgets. Numbers are printed so CI logs and PRs can quote them. Budgets are
/// asserted at 1x locally and `perfBudgetFactor`x on CI runners.
@Suite(.serialized) struct PerformanceTests {
    func report(_ name: String, _ samples: [UInt64]) -> Double {
        let sorted = samples.sorted()
        let p50 = Double(sorted[sorted.count / 2]) / 1e6
        let p90 = Double(sorted[sorted.count * 9 / 10]) / 1e6
        print("[perf] \(name): p50 \(String(format: "%.3f", p50)) ms, p90 \(String(format: "%.3f", p90)) ms, n=\(samples.count)")
        return p50
    }

    /// Change detection on a moving window across a full capture-size frame.
    @Test(arguments: [(1120, 700), (1280, 800), (1568, 980)])
    func changeDetectionUnder1ms(w: Int, h: Int) {
        let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
        var frames: [CVPixelBuffer] = []
        for i in 0..<24 {
            let rect = LumaRect(x: 40 + i * 20, y: 100 + i * 7, w: 300, h: 200, luma: UInt8(truncatingIfNeeded: 30 + i))
            frames.append(Scene(width: w, height: h, rects: [rect]).render())
        }
        let d = ChangeDetector()
        for f in frames.prefix(4) { _ = d.process(f, geometry: geometry) } // warm-up
        var samples: [UInt64] = []
        for round in 0..<10 {
            for (i, f) in frames.enumerated() {
                let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let r = d.process(f, geometry: geometry)
                samples.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
                if round == 0 && i > 0 { #expect(r?.changed == true) }
            }
        }
        let p50 = report("changeDetect \(w)x\(h)", samples)
        #expect(p50 < 1.0 * perfBudgetFactor, "change detection p50 \(p50) ms")
    }

    /// Full ingest path (detection + ring insert + notify) on a source.
    @Test func ingestUnder1ms() {
        let (source, _, clock) = makeSource()
        var frames: [CVPixelBuffer] = []
        for i in 0..<24 { frames.append(Scene(width: 1120, height: 700, rects: [LumaRect(x: i * 30, y: 200, w: 200, h: 200, luma: 0)]).render()) }
        for f in frames.prefix(4) { source.push(f, clock: clock) }
        var samples: [UInt64] = []
        for i in 0..<240 {
            clock.advance(milliseconds: 33)
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            source.push(frames[i % frames.count], clock: clock)
            samples.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
        }
        let p50 = report("ingest 1120x700", samples)
        #expect(p50 < 1.0 * perfBudgetFactor)
    }

    @Test(arguments: [(1022, 664), (1280, 800)])
    func jpegEncodeUnder15ms(w: Int, h: Int) throws {
        let encoder = FrameEncoder()
        var rects: [LumaRect] = []
        for i in 0..<200 { rects.append(LumaRect(x: (i * 61) % w, y: (i * 37) % h, w: 40, h: 14, luma: UInt8(truncatingIfNeeded: i * 53))) }
        let pb = Scene(width: w, height: h, background: 240, rects: rects).render()
        for _ in 0..<3 { _ = try encoder.encode(pb, as: .jpeg(quality: 0.8), maxLongSide: nil) } // warm-up (pipeline compile)
        var samples: [UInt64] = []
        var bytes = 0
        for _ in 0..<30 {
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            bytes = try encoder.encode(pb, as: .jpeg(quality: 0.8), maxLongSide: nil).data.count
            samples.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
        }
        let p50 = report("jpeg q0.8 \(w)x\(h) (\(bytes / 1024) KB)", samples)
        #expect(p50 < 15 * perfBudgetFactor, "JPEG encode p50 \(p50) ms")
    }

    /// Encode with a downscale from a Retina-size buffer (the no-budget fallback path).
    @Test func jpegEncodeWithDownscale() throws {
        let encoder = FrameEncoder()
        let pb = Scene(width: 2880, height: 1800, background: 200, rects: [LumaRect(x: 100, y: 100, w: 900, h: 400, luma: 20)]).render()
        for _ in 0..<3 { _ = try encoder.encode(pb, as: .jpeg(quality: 0.8), maxLongSide: 1280) }
        var samples: [UInt64] = []
        for _ in 0..<20 {
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            _ = try encoder.encode(pb, as: .jpeg(quality: 0.8), maxLongSide: 1280)
            samples.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0)
        }
        let p50 = report("jpeg q0.8 2880x1800->1280x800", samples)
        #expect(p50 < 25 * perfBudgetFactor)
    }
}
