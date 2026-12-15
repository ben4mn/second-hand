import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandCapture

/// A capture of a 1440x900-pt Retina display at 1120x700 px (1.286 pt/px), close to
/// the default tile budget's 1088x680.
let W = 1120
let H = 700

@Suite struct ChangeDetectorTests {
    func detector(_ config: ChangeDetectionConfig = .default) -> ChangeDetector { ChangeDetector(config: config) }

    @Test func firstFrameIsFullChangeAndIdenticalFramesAreZero() throws {
        let d = detector()
        let pb = Scene(width: W, height: H).render()
        let first = try #require(d.process(pb, geometry: testGeometry))
        #expect(first.changed && first.score == 1)
        #expect(first.cells.count == first.cells.columns * first.cells.rows)
        #expect(first.thumbnail.width == 128 && first.thumbnail.height == 80)
        let again = try #require(d.process(Scene(width: W, height: H).render(), geometry: testGeometry))
        #expect(!again.changed && again.score == 0 && again.mass == 0)
        #expect(again.cells.isEmpty)
    }

    @Test func scoreIsMonotonicInDiffSize() throws {
        var last = 0.0
        for side in [12, 24, 48, 96, 192, 384, 700] {
            let d = detector()
            _ = d.process(Scene(width: W, height: H).render(), geometry: testGeometry)
            let scene = Scene(width: W, height: H, rects: [LumaRect(x: 100, y: 0, w: side, h: side, luma: 20)])
            let r = try #require(d.process(scene.render(), geometry: testGeometry))
            #expect(r.changed, "side \(side)")
            #expect(r.score > last, "side \(side): \(r.score) <= \(last)")
            last = r.score
        }
        #expect(last > 0.3 && last <= 1)
    }

    @Test func fullScreenChangeScoresHigh() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H, background: 240).render(), geometry: testGeometry)
        let r = try #require(d.process(Scene(width: W, height: H, background: 10).render(), geometry: testGeometry))
        #expect(r.changed && r.score > 0.9)
        #expect(r.cells.count == r.cells.columns * r.cells.rows)
    }

    /// A blinking caret never counts: 1 pt and 2 pt wide, 18 px (23 pt) tall, black on
    /// white, at several sub-pixel positions. At this capture scale (1.29 pt/px) a 1 pt
    /// caret is 1 px of solid black; a 2 pt caret is 2 px antialiased to 78% coverage.
    @Test(arguments: [(1, UInt8(0)), (2, UInt8(56))]) func caretBlinkNeverCounts(width: Int, luma: UInt8) throws {
        let d = detector()
        let field = LumaRect(x: 200, y: 300, w: 400, h: 24, luma: 255)
        _ = d.process(Scene(width: W, height: H, rects: [field]).render(), geometry: testGeometry)
        for x in [203, 207, 209, 216] { // aligned and straddling thumbnail pixels
            for i in 0..<16 {
                let on = i % 2 == 0
                var rects = [field]
                if on { rects.append(LumaRect(x: x, y: 303, w: width, h: 18, luma: luma)) }
                let r = try #require(d.process(Scene(width: W, height: H, rects: rects).render(), geometry: testGeometry))
                #expect(!r.changed && r.score == 0, "caret w\(width) at x\(x) counted: mass \(r.mass)")
                #expect(r.mass < ChangeDetectionConfig.default.minChangedArea)
            }
        }
    }

    @Test func typingCountsOnceItAccumulates() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H).render(), geometry: testGeometry)
        var rects: [LumaRect] = []
        var counted = 0
        for i in 0..<4 { // four 7x11 px glyph-ish blocks at ~40% ink
            rects.append(LumaRect(x: 300 + i * 8, y: 300, w: 4, h: 11, luma: 30))
            rects.append(LumaRect(x: 302 + i * 8, y: 300, w: 2, h: 11, luma: 30))
            let r = try #require(d.process(Scene(width: W, height: H, rects: rects).render(), geometry: testGeometry))
            if r.changed { counted += 1 }
        }
        #expect(counted >= 1, "four typed glyphs never counted")
    }

    @Test func spinnerCountsEveryFrame() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H).render(), geometry: testGeometry)
        for i in 0..<12 { // a 24 px spinner: one dark quadrant rotating
            let q = [(0, 0), (12, 0), (12, 12), (0, 12)][i % 4]
            let scene = Scene(width: W, height: H, rects: [LumaRect(x: 500 + q.0, y: 400 + q.1, w: 12, h: 12, luma: 40)])
            let r = try #require(d.process(scene.render(), geometry: testGeometry))
            #expect(r.changed, "spinner frame \(i) mass \(r.mass)")
        }
    }

    @Test func gradualFadeAccumulatesIntoAChange() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H, background: 200).render(), geometry: testGeometry)
        var changes = 0
        var firstChange: Int?
        for step in 1...30 { // 2 luma levels per frame: each frame alone is under the noise floor
            let r = try #require(d.process(Scene(width: W, height: H, background: UInt8(200 - 2 * step)).render(), geometry: testGeometry))
            if r.changed {
                changes += 1
                if firstChange == nil { firstChange = step }
            }
        }
        #expect(firstChange == 3) // 6 levels = noise floor
        #expect(changes == 10) // every third frame re-crosses the floor
    }

    @Test func noiseBelowFloorIsIgnored() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H, background: 128).render(), geometry: testGeometry)
        for b: UInt8 in [129, 127, 131, 125, 128] {
            let r = try #require(d.process(Scene(width: W, height: H, background: b).render(), geometry: testGeometry))
            #expect(!r.changed)
        }
    }

    @Test func changedCellsAreLocal() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H).render(), geometry: testGeometry)
        // 60x60 px box at (700, 500): thumbnail (80, 57) -> cells (10, 7).
        let r = try #require(d.process(Scene(width: W, height: H, rects: [LumaRect(x: 700, y: 500, w: 60, h: 60, luma: 0)]).render(), geometry: testGeometry))
        #expect(r.changed)
        #expect(r.cells.contains(column: 10, row: 7))
        #expect(!r.cells.contains(column: 0, row: 0))
        #expect(r.cells.count <= 4)
    }

    @Test func spreadChangeMarksAtLeastTheBestCell() throws {
        // Many tiny changes, each cell under minCellArea, together over minChangedArea.
        let d = detector(ChangeDetectionConfig(minChangedArea: 64, minCellArea: 10_000))
        _ = d.process(Scene(width: W, height: H).render(), geometry: testGeometry)
        let r = try #require(d.process(Scene(width: W, height: H, rects: [LumaRect(x: 100, y: 100, w: 40, h: 40, luma: 0)]).render(), geometry: testGeometry))
        #expect(r.changed && r.cells.count == 1)
    }

    @Test func geometryOrSizeChangeResetsReference() throws {
        let d = detector()
        _ = d.process(Scene(width: W, height: H).render(), geometry: testGeometry)
        let other = DisplayGeometry(displayID: 2, frame: CGRect(x: 1440, y: 0, width: 1440, height: 900), scale: 2)
        #expect(d.process(Scene(width: W, height: H).render(), geometry: other)?.score == 1)
        #expect(d.process(Scene(width: 640, height: 360).render(), geometry: other)?.score == 1)
        #expect(d.process(Scene(width: 640, height: 360).render(), geometry: other)?.changed == false)
        d.reset()
        #expect(d.process(Scene(width: 640, height: 360).render(), geometry: other)?.score == 1)
    }

    @Test func analysisSizeAndSmallPictures() throws {
        let d = detector()
        #expect(d.analysisSize(for: PixelSize(width: 1280, height: 720)) == PixelSize(width: 128, height: 72))
        #expect(d.analysisSize(for: PixelSize(width: 64, height: 40)) == PixelSize(width: 64, height: 40))
        let r = try #require(d.process(Scene(width: 64, height: 40).render(), geometry: testGeometry))
        #expect(r.thumbnail.width == 64)
    }

    @Test func rejectsUnreadableFormats() {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &pb)
        #expect(detector().process(pb!, geometry: testGeometry) == nil)

        var gray: CVPixelBuffer?
        CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_OneComponent8, nil, &gray)
        #expect(detector().process(gray!, geometry: testGeometry)?.changed == true)
    }

    @Test func regionMass() {
        let a = LumaThumbnail(width: 4, height: 2, pixels: [0, 0, 0, 0, 0, 0, 0, 0], pixelArea: 2)
        let b = LumaThumbnail(width: 4, height: 2, pixels: [255, 3, 0, 0, 0, 0, 0, 255], pixelArea: 2)
        #expect(ChangeDetector.regionMass(a, b, x0: 0, y0: 0, x1: 4, y1: 2, noiseFloor: 6) == 4)
        #expect(ChangeDetector.regionMass(a, b, x0: 0, y0: 0, x1: 2, y1: 1, noiseFloor: 6) == 2)
        #expect(ChangeDetector.regionMass(a, b, x0: 1, y0: 0, x1: 3, y1: 2, noiseFloor: 6) == 0)
        #expect(ChangeDetector.regionMass(a, b, x0: 5, y0: 5, x1: 9, y1: 9, noiseFloor: 6) == 0)
        let c = LumaThumbnail(width: 2, height: 2, pixels: [0, 0, 0, 0], pixelArea: 1)
        #expect(ChangeDetector.regionMass(a, c, x0: 0, y0: 0, x1: 1, y1: 1, noiseFloor: 6) == .infinity)
    }

    @Test func configClamps() {
        let c = ChangeDetectionConfig(analysisWidth: 1, cellSize: 0, noiseFloor: -1, minChangedArea: -5, minCellArea: -1)
        #expect(c.analysisWidth == 8 && c.cellSize == 1 && c.noiseFloor == 0 && c.minChangedArea == 0 && c.minCellArea == 0)
        var m = CellMask(columns: 10, rows: 10)
        m.set(99)
        #expect(m.contains(99) && m.count == 1 && !m.isEmpty)
    }
}
