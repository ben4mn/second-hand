import Foundation
import Testing
@testable import SecondHandCapture

@Suite struct SizerTests {
    @Test func defaultBudgetOnCommonDisplays() {
        // 16:10 Retina MacBook (1440x900 pt @2x): 1120x700 would be 35x22 = 770 tiles.
        let mb = TileBudgetSizer.outputSize(for: PixelSize(width: 2880, height: 1800))
        #expect(TileBudget.default.tiles(for: mb) <= 768)
        #expect(mb.width % 2 == 0 && mb.height % 2 == 0)
        #expect(abs(Double(mb.width) / Double(mb.height) - 1.6) < 0.01)
        #expect(mb == PixelSize(width: 1088, height: 680))

        let uhd = TileBudgetSizer.outputSize(for: PixelSize(width: 3840, height: 2160))
        #expect(TileBudget.default.tiles(for: uhd) <= 768)
        #expect(uhd == PixelSize(width: 1152, height: 648))

        let capped = TileBudgetSizer.outputSize(for: PixelSize(width: 2880, height: 1800), budget: TileBudget(maxTiles: 4096, maxLongSide: 1280))
        #expect(capped == PixelSize(width: 1280, height: 800))
    }

    @Test func neverUpscales() {
        let small = TileBudgetSizer.outputSize(for: PixelSize(width: 800, height: 600))
        #expect(small == PixelSize(width: 800, height: 600))
        let odd = TileBudgetSizer.outputSize(for: PixelSize(width: 641, height: 481))
        #expect(odd == PixelSize(width: 640, height: 480))
        let tiny = TileBudgetSizer.outputSize(for: PixelSize(width: 1, height: 1))
        #expect(tiny == PixelSize(width: 2, height: 2))
    }

    @Test func portraitDisplays() {
        let p = TileBudgetSizer.outputSize(for: PixelSize(width: 1800, height: 2880))
        #expect(p.height > p.width)
        #expect(TileBudget.default.tiles(for: p) <= 768)
        let capped = TileBudgetSizer.outputSize(for: PixelSize(width: 1800, height: 2880), budget: TileBudget(maxTiles: 10_000, maxLongSide: 1280))
        #expect(capped == PixelSize(width: 800, height: 1280))
    }

    @Test func budgetBookkeeping() {
        let b = TileBudget(tileSize: 32, maxTiles: 4)
        #expect(b.tiles(for: PixelSize(width: 64, height: 64)) == 4)
        #expect(b.tiles(for: PixelSize(width: 65, height: 64)) == 6)
        #expect(b.admits(PixelSize(width: 64, height: 64)))
        #expect(!b.admits(PixelSize(width: 66, height: 64)))
        #expect(TileBudget(tileSize: 0, maxTiles: 0, maxLongSide: 1).tileSize == 1)
        #expect(PixelSize(width: 3, height: 4).cgSize == CGSize(width: 3, height: 4))
        #expect(PixelSize(width: 3, height: 4).description == "3x4")
    }

    /// Property test: hundreds of display sizes, scales and budgets.
    @Test func propertyBudgetNeverExceededAspectWithin1Percent() {
        var rng = SplitMix(seed: 0x5EC0_4D)
        let budgets: [TileBudget] = [
            .default,
            TileBudget(maxLongSide: 1280),
            TileBudget(maxTiles: 1568),
            TileBudget(maxTiles: 1024, maxLongSide: 1024),
            TileBudget(tileSize: 28, maxTiles: 1280),
            TileBudget(tileSize: 14, maxTiles: 4096),
            TileBudget(maxTiles: 256),
        ]
        var checked = 0
        for _ in 0..<600 {
            let wPt = rng.next(in: 800...3840)
            let aspects: [Double] = [1.6, 16.0 / 9, 4.0 / 3, 21.0 / 9, 32.0 / 9, 1.5, 1.0, 0.5625, 0.625]
            let aspect = aspects[rng.next(in: 0...8)]
            let hPt = max(400, Int((Double(wPt) / aspect).rounded()))
            let scales: [Double] = [1.0, 1.5, 2.0, 3.0]
            let scale = scales[rng.next(in: 0...3)]
            let src = PixelSize(width: Int(Double(wPt) * scale), height: Int(Double(hPt) * scale))
            for budget in budgets {
                let out = TileBudgetSizer.outputSize(for: src, budget: budget)
                #expect(budget.tiles(for: out) <= budget.maxTiles, "\(src) \(budget) -> \(out)")
                if let cap = budget.maxLongSide { #expect(out.longSide <= cap) }
                #expect(out.width % 2 == 0 && out.height % 2 == 0)
                #expect(out.width <= src.width && out.height <= src.height, "upscaled \(src) -> \(out)")
                let srcAspect = Double(src.width) / Double(src.height)
                let outAspect = Double(out.width) / Double(out.height)
                #expect(abs(outAspect / srcAspect - 1) < 0.01, "aspect \(src) -> \(out)")
                // Efficiency: when downscaled by the tile budget, use at least 85% of it.
                let belowCap: Bool = budget.maxLongSide.map { out.longSide < $0 - 8 } ?? true
                let limitedByTiles = out.width < src.width - 8 && out.height < src.height - 8 && belowCap
                if limitedByTiles {
                    #expect(Double(budget.tiles(for: out)) >= 0.85 * Double(budget.maxTiles), "wasteful \(src) \(budget) -> \(out)")
                }
                checked += 1
            }
        }
        #expect(checked == 600 * budgets.count)
    }
}

/// Deterministic PRNG for property tests.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func next(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }
}
