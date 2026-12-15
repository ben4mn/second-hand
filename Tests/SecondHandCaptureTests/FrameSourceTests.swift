import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandCapture

@Suite struct FrameRingTests {
    func record(_ id: UInt64, pixels: Bool = true) -> FrameRecord {
        let info = FrameInfo(id: FrameID(id), capturedAt: MonotonicInstant(nanoseconds: id), geometry: testGeometry,
                             pictureSize: CGSize(width: 2, height: 2), changeScore: 0)
        return FrameRecord(info: info, thumbnail: LumaThumbnail(width: 1, height: 1, pixels: [0], pixelArea: 1),
                           changed: false, mass: 0, cells: CellMask(columns: 1, rows: 1),
                           pixels: pixels ? PixelBufferBox(makeNV12(width: 2, height: 2)) : nil)
    }

    @Test func evictsOldestAndDropsOldPixels() {
        var ring = FrameRing(capacity: 5, pixelRetention: 2)
        #expect(ring.latest == nil && ring.oldest == nil)
        for i in 1...8 { ring.append(record(UInt64(i))) }
        #expect(ring.count == 5)
        #expect(ring.oldest?.info.id == FrameID(4) && ring.latest?.info.id == FrameID(8))
        #expect(ring.records.map { $0.pixels != nil } == [false, false, false, true, true])
        #expect(ring.record(FrameID(3)) == nil)
        #expect(ring.record(FrameID(6))?.info.id == FrameID(6))
        #expect(ring.record(FrameID(99)) == nil)
        #expect(ring.records(after: FrameID(6)).map(\.info.id) == [FrameID(7), FrameID(8)])
        #expect(ring.records(after: FrameID(8)).isEmpty)
        #expect(ring.records(after: FrameID(0)).count == 5)
        ring.removeAll()
        #expect(ring.count == 0)
    }

    @Test func retentionIsClamped() {
        #expect(FrameRing(capacity: 3, pixelRetention: 10).pixelRetention == 3)
        #expect(FrameRing(capacity: 0, pixelRetention: 0).capacity == 1)
        let c = CaptureConfiguration(targetFps: 0, queueDepth: 20, ringCapacity: 0, pixelRetention: 50)
        #expect(c.targetFps == 1 && c.queueDepth == 8 && c.ringCapacity == 1 && c.pixelRetention == 6)
        #expect(CaptureConfiguration().minimumFrameInterval == 1.0 / 60)
        #expect(CaptureConfiguration().queueDepth == 6 && !CaptureConfiguration().showsCursor)
    }
}

@Suite struct FrameSourceTests {
    let blank = Scene(width: W, height: H).render()

    func scene(_ rects: [LumaRect]) -> CVPixelBuffer { Scene(width: W, height: H, rects: rects).render() }

    @Test func idsAreMonotonicAndMetadataExact() {
        let (source, _, clock) = makeSource()
        #expect(source.latest() == nil)
        var last: FrameID?
        for i in 0..<5 {
            clock.advance(milliseconds: 33)
            let info = source.push(i % 2 == 0 ? blank : scene([LumaRect(x: 0, y: 0, w: 100, h: 100, luma: 0)]), clock: clock)
            if let last { #expect(info.id == last.next) }
            last = info.id
            #expect(info.capturedAt == clock.now())
            #expect(info.geometry == testGeometry)
            #expect(info.pictureSize == CGSize(width: W, height: H))
        }
        #expect(source.latest()?.id == last)
        #expect(source.frameInfo(FrameID(1))?.changeScore == 1)
        #expect(source.frameInfo(FrameID(2))!.changeScore > 0)
        #expect(source.frameInfo(FrameID(42)) == nil)
    }

    @Test func framesStreamIsMulticastAndFinishesOnStop() async throws {
        let (source, producer, clock) = makeSource()
        try await source.start()
        #expect(source.isRunning)
        let a = source.frames
        let b = source.frames
        producer.emit(blank, at: clock.now())
        producer.emit(blank, at: clock.now())
        await source.stop()
        #expect(!source.isRunning)
        var idsA: [FrameID] = []
        for await f in a { idsA.append(f.id) }
        var idsB: [FrameID] = []
        for await f in b { idsB.append(f.id) }
        #expect(idsA == [FrameID(1), FrameID(2)] && idsB == idsA)
        // A stream whose consumer goes away unsubscribes.
        do { _ = source.frames }
        source.push(blank, clock: clock)
    }

    @Test func lifecycleAndDisplaySwitch() async throws {
        let (source, producer, clock) = makeSource()
        try await source.switchDisplay(to: 7) // not running: just remembered
        #expect(source.displayID == 7 && producer.startCount == 0)
        try await source.start()
        try await source.start() // idempotent
        #expect(producer.startCount == 1 && producer.lastDisplayID == .some(7))
        producer.emit(blank, at: clock.now())
        producer.emit(blank, at: clock.now())
        #expect(source.latest()?.changeScore == 0)
        let other = DisplayGeometry(displayID: 9, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080), scale: 1)
        try await source.switchDisplay(to: 9)
        #expect(producer.stopCount == 1 && producer.startCount == 2 && producer.lastDisplayID == .some(9))
        producer.emit(blank, at: clock.now(), geometry: other)
        #expect(source.latest()?.id == FrameID(3) && source.latest()?.changeScore == 1)
        #expect(source.latest()?.geometry == other)
        // Old frames stay readable; a geometry change counts as changed everywhere.
        #expect(source.hasChanged(since: FrameID(2), near: CGPoint(x: 10, y: 10), radius: 4))

        producer.failNextStart = true
        await #expect(throws: CaptureError.self) { try await source.switchDisplay(to: 11) }
        #expect(!source.isRunning)
        await source.stop()
    }

    @Test func encodeUnavailableFrames() async throws {
        let (source, _, clock) = makeSource(CaptureConfiguration(ringCapacity: 10, pixelRetention: 2))
        for _ in 0..<5 { source.push(blank, clock: clock) }
        await #expect(throws: FrameSourceError.frameUnavailable(FrameID(99))) {
            try await source.encode(FrameID(99), as: .jpeg(quality: 0.8), maxLongSide: nil)
        }
        // Frame 3 is buffered (metadata) but its pixels were released.
        #expect(source.frameInfo(FrameID(3)) != nil)
        await #expect(throws: FrameSourceError.frameUnavailable(FrameID(3))) {
            try await source.encode(FrameID(3), as: .png, maxLongSide: nil)
        }
        let e = try await source.encode(FrameID(5), as: .jpeg(quality: 0.8), maxLongSide: 560)
        #expect(e.frameID == FrameID(5) && e.pixelSize == CGSize(width: 560, height: 350))
        #expect(e.encodedAt == clock.now())
    }

    @Test func hasChangedLocality() throws {
        let (source, _, clock) = makeSource()
        let base = source.push(blank, clock: clock)
        // A 60x60 px (77 pt) box appears around picture (730, 530) = screen (938, 681) pt.
        source.push(scene([LumaRect(x: 700, y: 500, w: 60, h: 60, luma: 0)]), clock: clock)
        let k: Double = 1440.0 / Double(W)
        let center = CGPoint(x: 730 * k, y: 530 * k)
        #expect(source.hasChanged(since: base.id, near: nil, radius: 0))
        #expect(source.hasChanged(since: base.id, near: center, radius: 48))
        #expect(source.hasChanged(since: base.id, near: CGPoint(x: center.x + 80, y: center.y), radius: 48))
        #expect(!source.hasChanged(since: base.id, near: CGPoint(x: 100, y: 100), radius: 48))
        #expect(!source.hasChanged(since: base.id, near: CGPoint(x: center.x - 300, y: center.y), radius: 48))
        #expect(!source.hasChanged(since: base.id, near: CGPoint(x: 5000, y: 5000), radius: 48)) // off this display
        // Nothing newer than the latest frame.
        #expect(!source.hasChanged(since: source.latest()!.id, near: nil, radius: 0))
        #expect(!source.hasChanged(since: FrameID(999), near: nil, radius: 0))
    }

    @Test func hasChangedIgnoresCaretAndSeesRevertedChanges() throws {
        let (source, _, clock) = makeSource()
        let field = LumaRect(x: 200, y: 300, w: 400, h: 24, luma: 255)
        let base = source.push(scene([field]), clock: clock)
        let k: Double = 1440.0 / Double(W)
        let caretPt = CGPoint(x: 205 * k, y: 312 * k)
        for i in 0..<10 {
            let caret = LumaRect(x: 205, y: 303, w: 1, h: 18, luma: 0)
            source.push(scene(i % 2 == 0 ? [field, caret] : [field]), clock: clock)
        }
        #expect(!source.hasChanged(since: base.id, near: caretPt, radius: 48))
        #expect(!source.hasChanged(since: base.id, near: nil, radius: 0))

        // A tooltip appears and vanishes: the screen is back to `base`, but history knows.
        let tip = LumaRect(x: 600, y: 200, w: 120, h: 30, luma: 40)
        source.push(scene([field, tip]), clock: clock)
        source.push(scene([field]), clock: clock)
        let tipPt = CGPoint(x: 660 * k, y: 215 * k)
        #expect(source.hasChanged(since: base.id, near: tipPt, radius: 20))
        #expect(!source.hasChanged(since: base.id, near: caretPt, radius: 20))
    }

    @Test func hasChangedDirectComparisonCatchesSwingsTheReferenceMisses() {
        // Reference 200. Frame 2 is 197 and frame 3 is 203: each is 3 levels from the
        // reference (under the noise floor, so neither counts), but 6 apart from each other.
        let (source, _, clock) = makeSource()
        let base = source.push(Scene(width: W, height: H, background: 200).render(), clock: clock)
        let low = source.push(Scene(width: W, height: H, background: 197).render(), clock: clock)
        let high = source.push(Scene(width: W, height: H, background: 203).render(), clock: clock)
        #expect(low.changeScore == 0 && high.changeScore == 0)
        #expect(!source.hasChanged(since: base.id, near: nil, radius: 0))
        #expect(source.hasChanged(since: low.id, near: nil, radius: 0))
        #expect(source.hasChanged(since: low.id, near: CGPoint(x: 700, y: 400), radius: 48))
    }

    @Test func hasChangedAfterEviction() {
        let (source, _, clock) = makeSource(CaptureConfiguration(ringCapacity: 3))
        source.push(blank, clock: clock)                                                   // 1 (change: first)
        source.push(scene([LumaRect(x: 0, y: 0, w: 300, h: 300, luma: 0)]), clock: clock) // 2 change
        for _ in 0..<4 { source.push(scene([LumaRect(x: 0, y: 0, w: 300, h: 300, luma: 0)]), clock: clock) } // 3-6 same
        #expect(source.frameInfo(FrameID(1)) == nil)
        #expect(source.hasChanged(since: FrameID(1), near: CGPoint(x: 1400, y: 880), radius: 1)) // conservative
        #expect(!source.hasChanged(since: FrameID(3), near: nil, radius: 0)) // also evicted, nothing changed since
    }

    /// One writer, many readers, Swift 6 strict concurrency, ring smaller than the run.
    @Test func ringUnderConcurrency() async throws {
        let (source, _, clock) = makeSource(CaptureConfiguration(ringCapacity: 16, pixelRetention: 3))
        var built: [PixelBufferBox] = []
        for i in 0..<8 { built.append(PixelBufferBox(Scene(width: 320, height: 200, rects: [LumaRect(x: i * 30, y: 50, w: 40, h: 40, luma: 0)]).render())) }
        let frames = built
        let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 320, height: 200), scale: 1)
        let writes = 400
        try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask {
                for i in 0..<writes {
                    clock.advance(milliseconds: 1)
                    source.ingest(CapturedFrame(pixelBuffer: frames[i % frames.count].buffer, capturedAt: clock.now(), geometry: geometry))
                    if i % 16 == 0 { await Task.yield() }
                }
                return 0
            }
            for reader in 0..<12 {
                group.addTask {
                    var seen = 0
                    var lastLatest: FrameID?
                    while seen < 2000 {
                        if let l = source.latest() {
                            if let prev = lastLatest { #expect(l.id >= prev, "latest went backwards") }
                            lastLatest = l.id
                            if let info = source.frameInfo(l.id) { #expect(info.id == l.id) }
                            _ = source.hasChanged(since: FrameID(l.id.rawValue > 5 ? l.id.rawValue - 5 : 1), near: CGPoint(x: 100, y: 70), radius: 30)
                            if reader % 4 == 0 {
                                _ = try? await source.encode(l.id, as: .jpeg(quality: 0.5), maxLongSide: 160)
                            }
                        }
                        seen += 1
                        if seen % 64 == 0 { await Task.yield() }
                        if source.latest()?.id.rawValue == UInt64(writes) { break }
                    }
                    return seen
                }
            }
            for try await _ in group {}
        }
        #expect(source.latest()?.id == FrameID(UInt64(writes)))
        #expect(source.frameInfo(FrameID(UInt64(writes - 15))) != nil)
        #expect(source.frameInfo(FrameID(UInt64(writes - 16))) == nil)
        let e = try await source.encode(FrameID(UInt64(writes)), as: .png, maxLongSide: nil)
        #expect(e.pixelSize == CGSize(width: 320, height: 200))
    }

}
