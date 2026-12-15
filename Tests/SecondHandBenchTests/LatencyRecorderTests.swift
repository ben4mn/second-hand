import Foundation
import SecondHandCore
import Testing
@testable import SecondHandBench

@Suite struct LatencyRecorderTests {
    @Test func percentilesNearestRank() {
        let r = LatencyRecorder()
        for ms in 1...100 { r.record("s", nanoseconds: UInt64(ms) * 1_000_000) }
        #expect(r.percentile(50, of: "s") == 50)
        #expect(r.percentile(90, of: "s") == 90)
        #expect(r.percentile(99, of: "s") == 99)
        #expect(r.percentile(0, of: "s") == 1)
        #expect(r.percentile(100, of: "s") == 100)
        #expect(r.percentile(50, of: "missing") == nil)
        let s = r.summary("s")!
        #expect(s.count == 100 && s.total == 100)
        #expect(s.minMs == 1 && s.maxMs == 100 && s.meanMs == 50.5)
        #expect(s.p50Ms == 50 && s.p90Ms == 90 && s.p99Ms == 99)
    }

    @Test func rollingWindowKeepsNewest() {
        let r = LatencyRecorder(window: 512)
        for i in 0..<1000 { r.record("w", nanoseconds: UInt64(i)) }
        let samples = r.samples("w").sorted()
        #expect(samples.count == 512)
        #expect(samples.first == 488 && samples.last == 999)
        #expect(r.summary("w")?.total == 1000)
    }

    @Test func timeAndInstants() async {
        let r = LatencyRecorder()
        let v = r.time("sync") { 42 }
        #expect(v == 42)
        let a = await r.time("async") { () async -> Int in 7 }
        #expect(a == 7)
        r.record("span", from: MonotonicInstant(nanoseconds: 10), to: MonotonicInstant(nanoseconds: 3_000_010))
        r.record("span", from: MonotonicInstant(nanoseconds: 10), to: MonotonicInstant(nanoseconds: 5))
        #expect(r.samples("span").sorted() == [0, 3_000_000])
        #expect(r.stageNames == ["async", "span", "sync"])
        r.reset()
        #expect(r.stageNames.isEmpty)
    }

    @Test func jsonExportRoundTrips() throws {
        let r = LatencyRecorder(window: 8)
        r.record("b", nanoseconds: 2_000_000)
        r.record("a", nanoseconds: 1_000_000)
        let data = try r.exportJSON()
        let report = try JSONDecoder().decode(LatencyReport.self, from: data)
        #expect(report.window == 8)
        #expect(report.stages.map(\.stage) == ["a", "b"])
        #expect(report.stages[1].p50Ms == 2)
        #expect(try !r.exportJSON(pretty: false).isEmpty)
    }

    @Test func concurrentRecording() async {
        let r = LatencyRecorder(window: 512)
        await withTaskGroup(of: Void.self) { g in
            for t in 0..<8 {
                g.addTask { for i in 0..<1000 { r.record("c\(t % 2)", nanoseconds: UInt64(i)) } }
            }
        }
        #expect(r.summary("c0")?.total == 4000)
        #expect(r.samples("c1").count == 512)
    }
}
