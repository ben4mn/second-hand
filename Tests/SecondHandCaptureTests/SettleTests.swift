import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Testing
@testable import SecondHandCapture

private let ms: UInt64 = 1_000_000

private func at(_ milliseconds: UInt64) -> MonotonicInstant { MonotonicInstant(nanoseconds: 1_000 * ms + milliseconds * ms) }

/// Discrete-event simulation of `waitForSettle`: frames at given times (ms after
/// start, with whether each counts as a change), evaluator re-run at every frame and
/// at every deadline it asks for. Returns the result and when it finished.
private func simulate(after: FrameID?, minQuietMs: Int, timeoutMs: Int, changeTimeoutMs: Int? = nil,
                      prior: ChangeSnapshot = ChangeSnapshot(latest: FrameID(10), lastChanged: FrameID(5), lastChangeAt: MonotonicInstant(nanoseconds: 0)),
                      frames: [(UInt64, Bool)]) -> SettleResult {
    let request = SettleRequest(start: at(0), after: after, minQuietMs: minQuietMs, timeoutMs: timeoutMs,
                                changeTimeoutMs: changeTimeoutMs, baseline: prior.latest)
    var snapshot = prior
    var nextID = (prior.latest?.rawValue ?? 0) + 1
    var pending = frames.sorted { $0.0 < $1.0 }
    var now = at(0)
    for _ in 0..<10_000 {
        switch SettleEvaluator.evaluate(request, snapshot, now: now) {
        case let .finished(r): return r
        case let .pending(deadline):
            #expect(deadline > now, "evaluator asked to wake in the past")
            if let f = pending.first, at(f.0) <= deadline {
                pending.removeFirst()
                now = at(f.0)
                snapshot.latest = FrameID(nextID)
                if f.1 {
                    snapshot.lastChanged = FrameID(nextID)
                    snapshot.lastChangeAt = now
                }
                nextID += 1
            } else {
                now = deadline
            }
        }
    }
    Issue.record("simulation did not finish")
    return SettleResult(frameID: nil, changed: false, timedOut: true)
}

@Suite struct SettleEvaluatorTests {
    @Test func changeThenQuiet() {
        // Change at 40 ms and 80 ms, then quiet: done exactly 120 ms after the last change.
        let r = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 3000,
                         frames: [(40, true), (80, true), (150, false), (190, false)])
        #expect(r.settled)
        #expect(r.changed && !r.timedOut)
        #expect(r.waitedNanoseconds == 200 * ms)
        #expect(r.frameID == FrameID(14))
    }

    @Test func continuousAnimationTimesOut() {
        let frames: [(UInt64, Bool)] = (1...200).map { (i: Int) -> (UInt64, Bool) in (UInt64(i) * 33, true) }
        let r = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 1000, frames: frames)
        #expect(r.changed && r.timedOut && !r.settled)
        #expect(r.waitedNanoseconds == 1000 * ms)
    }

    @Test func noChangeTimesOut() {
        let r = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 3000, frames: [(500, false), (900, false)])
        #expect(!r.changed && r.timedOut)
        #expect(r.waitedNanoseconds == 3000 * ms)
        #expect(r.frameID == FrameID(12))
    }

    @Test func noChangeWithChangeTimeoutReturnsEarly() {
        let r = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 3000, changeTimeoutMs: 250, frames: [])
        #expect(!r.changed && r.timedOut)
        #expect(r.waitedNanoseconds == 250 * ms)
        // A change before the change timeout keeps waiting for quiet as normal.
        let r2 = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 3000, changeTimeoutMs: 250, frames: [(200, true)])
        #expect(r2.settled && r2.waitedNanoseconds == 320 * ms)
        // changeTimeout beyond the timeout is capped by the timeout.
        let r3 = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 100, changeTimeoutMs: 250, frames: [])
        #expect(r3.timedOut && r3.waitedNanoseconds == 100 * ms)
    }

    @Test func changeBeforeCallAlreadyCounts() {
        // `after` is older than a change that already happened and has been quiet long enough.
        let prior = ChangeSnapshot(latest: FrameID(10), lastChanged: FrameID(9), lastChangeAt: at(0))
        let r = simulate(after: FrameID(8), minQuietMs: 0, timeoutMs: 3000, prior: prior, frames: [])
        #expect(r.settled && r.waitedNanoseconds == 0)
        // ...but not yet quiet: waits out the rest of the quiet period.
        let request = SettleRequest(start: at(50), after: FrameID(8), minQuietMs: 120, timeoutMs: 3000, baseline: FrameID(10))
        #expect(SettleEvaluator.evaluate(request, prior, now: at(50)) == .pending(at(120)))
    }

    @Test func changeExactlyAtAfterDoesNotCount() {
        let prior = ChangeSnapshot(latest: FrameID(10), lastChanged: FrameID(10), lastChangeAt: at(0))
        let r = simulate(after: FrameID(10), minQuietMs: 120, timeoutMs: 500, prior: prior, frames: [])
        #expect(!r.changed && r.timedOut)
    }

    @Test func withoutAfterWaitsOnlyForQuiet() {
        // Never changed: immediate.
        let fresh = ChangeSnapshot(latest: nil, lastChanged: nil, lastChangeAt: nil)
        let r0 = simulate(after: nil, minQuietMs: 120, timeoutMs: 3000, prior: fresh, frames: [])
        #expect(!r0.changed && !r0.timedOut && r0.waitedNanoseconds == 0 && r0.frameID == nil)
        // Long quiet already: immediate, unchanged.
        let r1 = simulate(after: nil, minQuietMs: 120, timeoutMs: 3000, frames: [])
        #expect(!r1.changed && !r1.timedOut && r1.waitedNanoseconds == 0)
        // Animation in progress (last change right at the call): waits until 120 ms
        // after the last change, reports changed.
        let busy = ChangeSnapshot(latest: FrameID(10), lastChanged: FrameID(10), lastChangeAt: at(0))
        let r2 = simulate(after: nil, minQuietMs: 120, timeoutMs: 3000, prior: busy, frames: [(10, true), (40, true)])
        #expect(r2.changed && !r2.timedOut && r2.waitedNanoseconds == 160 * ms)
        // ...and a recent change with no new frames: waits out the quiet period, unchanged.
        let r2b = simulate(after: nil, minQuietMs: 120, timeoutMs: 3000, prior: busy, frames: [])
        #expect(!r2b.changed && !r2b.timedOut && r2b.waitedNanoseconds == 120 * ms)
        // Endless animation: times out.
        let r3 = simulate(after: nil, minQuietMs: 120, timeoutMs: 400, prior: busy, frames: (1...100).map { (i: Int) -> (UInt64, Bool) in (UInt64(i) * 20, true) })
        #expect(r3.changed && r3.timedOut && r3.waitedNanoseconds == 400 * ms)
        // No baseline frame at the call: any change counts as changed.
        let noBaseline = SettleRequest(start: at(0), after: nil, minQuietMs: 10, timeoutMs: 400, baseline: nil)
        #expect(SettleEvaluator.evaluate(noBaseline, busy, now: at(10)) == .finished(SettleResult(frameID: FrameID(10), changed: true, timedOut: false, waitedNanoseconds: 10 * ms)))
    }

    @Test func quietCheckWinsAtTheTimeoutBoundary() {
        // Quiet period ends exactly at the timeout: settled, not timed out.
        let r = simulate(after: FrameID(10), minQuietMs: 100, timeoutMs: 300, frames: [(200, true)])
        #expect(r.settled && r.waitedNanoseconds == 300 * ms)
    }

    @Test func cancelledResult() {
        let request = SettleRequest(start: at(0), after: FrameID(3), minQuietMs: 1, timeoutMs: 1, baseline: FrameID(3))
        let s = ChangeSnapshot(latest: FrameID(5), lastChanged: FrameID(4), lastChangeAt: at(1))
        let r = SettleEvaluator.cancelled(request, s, now: at(7))
        #expect(r.changed && r.timedOut && r.waitedNanoseconds == 7 * ms && r.frameID == FrameID(5))
        let nilAfter = SettleRequest(start: at(0), after: nil, minQuietMs: 1, timeoutMs: 1, baseline: FrameID(4))
        #expect(!SettleEvaluator.cancelled(nilAfter, s, now: at(0)).changed)
        // Clock before start never underflows.
        #expect(SettleEvaluator.cancelled(nilAfter, s, now: MonotonicInstant(nanoseconds: 0)).waitedNanoseconds == 0)
        let negative = SettleRequest(start: at(0), after: nil, minQuietMs: -5, timeoutMs: -5, changeTimeoutMs: -1, baseline: nil)
        #expect(negative.minQuietNs == 0 && negative.timeoutNs == 0 && negative.changeTimeoutNs == 0)
    }
}

/// The async `waitForSettle` on a real source, driven by a manual clock.
@Suite struct SettleAsyncTests {
    let blank = Scene(width: W, height: H).render()
    let boxed = Scene(width: W, height: H, rects: [LumaRect(x: 100, y: 100, w: 200, h: 100, luma: 0)]).render()

    @Test func changeThenQuietOnManualClock() async throws {
        let (source, _, clock) = makeSource()
        let start = clock.now()
        let f0 = source.push(blank, clock: clock)
        clock.advance(milliseconds: 1000) // first frame's "change" is long past
        let task = Task { await source.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 3000) }
        // Waiting for a change: the only deadline is the timeout.
        #expect(await eventually { clock.pendingDeadlines == [MonotonicInstant(nanoseconds: start.nanoseconds + 4000 * ms)] })
        clock.advance(milliseconds: 50)
        source.push(boxed, clock: clock)
        // Now waiting for quiet: deadline = change + 120 ms.
        let quietAt = MonotonicInstant(nanoseconds: clock.now().nanoseconds + 120 * ms)
        #expect(await eventually { clock.pendingDeadlines == [quietAt] })
        clock.advance(milliseconds: 60)
        source.push(boxed, clock: clock) // identical frame: not a change, quiet deadline unchanged
        #expect(await eventually { clock.pendingDeadlines == [quietAt] })
        clock.advance(to: quietAt)
        let r = await task.value
        #expect(r.settled)
        #expect(r.waitedNanoseconds == 170 * ms)
        #expect(r.frameID == FrameID(3))
    }

    /// The stream missed a change: after `stillRefreshMs` with no frame, the settle
    /// wait takes a still frame, sees the change, and settles on it.
    @Test func stillRefreshCatchesAChangeTheStreamMissed() async throws {
        let clock = ManualCaptureClock()
        let (source, producer, _) = makeSource(CaptureConfiguration(stillRefreshMs: 150), clock: clock)
        let screen = UncheckedSendable(boxed)
        producer.onRefresh = { (screen.value, clock.now()) }
        try await source.start()
        let f0 = source.push(blank, clock: clock)
        clock.advance(milliseconds: 1000)
        let task = Task { await source.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 3000) }
        // Two deadlines: the timeout and the still-refresh poll.
        #expect(await eventually { clock.pendingDeadlines.count == 2 })
        #expect(producer.refreshCount == 0)
        clock.advance(milliseconds: 150)
        #expect(await eventually { producer.refreshCount == 1 && source.latest()?.id == FrameID(2) })
        #expect(source.stillRefreshes == 1)
        // The still frame is the change; 120 ms of quiet after it settles.
        let quietAt = MonotonicInstant(nanoseconds: clock.now().nanoseconds + 120 * ms)
        #expect(await eventually { clock.pendingDeadlines.contains(quietAt) })
        clock.advance(to: quietAt)
        let r = await task.value
        #expect(r.changed && !r.timedOut)
        #expect(r.settled)
    }

    @Test func noStillRefreshWithoutAfterFrameOrWhenOff() async throws {
        let clock = ManualCaptureClock()
        let (off, offProducer, _) = makeSource(CaptureConfiguration(stillRefreshMs: nil), clock: clock)
        offProducer.onRefresh = { nil }
        try await off.start()
        let f0 = off.push(blank, clock: clock)
        let t1 = Task { await off.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 300) }
        #expect(await eventually { clock.pendingDeadlines.count == 1 })
        clock.advance(milliseconds: 300)
        _ = await t1.value
        #expect(offProducer.refreshCount == 0)
    }

    @Test func timeoutOnManualClock() async {
        let (source, _, clock) = makeSource()
        let f0 = source.push(blank, clock: clock)
        clock.advance(milliseconds: 500)
        let task = Task { await source.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 300) }
        #expect(await eventually { clock.pendingDeadlines.count == 1 })
        clock.advance(milliseconds: 300)
        let r = await task.value
        #expect(!r.changed && r.timedOut && r.waitedNanoseconds == 300 * ms)
    }

    @Test func changeTimeoutVariant() async {
        let (source, _, clock) = makeSource()
        let f0 = source.push(blank, clock: clock)
        clock.advance(milliseconds: 500)
        let task = Task { await source.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 3000, changeTimeoutMs: 200) }
        #expect(await eventually { clock.pendingDeadlines.count == 1 })
        clock.advance(milliseconds: 200)
        let r = await task.value
        #expect(!r.changed && r.timedOut && r.waitedNanoseconds == 200 * ms)
    }

    @Test func nilAfterReturnsImmediatelyWhenQuiet() async {
        let (source, _, clock) = makeSource()
        let empty = await source.waitForSettle(after: nil, minQuietMs: 120, timeoutMs: 3000)
        #expect(empty == SettleResult(frameID: nil, changed: false, timedOut: false, waitedNanoseconds: 0))
        source.push(blank, clock: clock)
        clock.advance(milliseconds: 500)
        let quiet = await source.waitForSettle(after: nil, minQuietMs: 120, timeoutMs: 3000)
        #expect(!quiet.changed && !quiet.timedOut && quiet.waitedNanoseconds == 0 && quiet.frameID == FrameID(1))
    }

    @Test func cancellationReturnsEarly() async {
        let (source, _, clock) = makeSource()
        let f0 = source.push(blank, clock: clock)
        let task = Task { await source.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 60_000) }
        #expect(await eventually { clock.pendingDeadlines.count == 1 })
        task.cancel()
        let r = await task.value
        #expect(r.timedOut && !r.changed)
        #expect(await eventually { clock.pendingDeadlines.isEmpty })
    }

    @Test func alreadyCancelledTaskReturnsImmediately() async {
        let (source, _, clock) = makeSource()
        let f0 = source.push(blank, clock: clock)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await source.waitForSettle(after: f0.id, minQuietMs: 120, timeoutMs: 60_000)
        }
        let r = await task.value
        #expect(r.timedOut)
    }

    @Test func realClockSettles() async {
        let producer = SyntheticProducer()
        let source = CaptureFrameSource(configuration: CaptureConfiguration(), producer: producer, clock: SystemCaptureClock())
        let boxed = PixelBufferBox(self.boxed)
        source.ingest(CapturedFrame(pixelBuffer: blank, capturedAt: .now(), geometry: testGeometry))
        let f0 = source.latest()!.id
        let feeder = Task {
            try? await Task.sleep(nanoseconds: 20 * ms)
            source.ingest(CapturedFrame(pixelBuffer: boxed.buffer, capturedAt: .now(), geometry: testGeometry))
        }
        let start = MonotonicInstant.now()
        // Generous timeout: on loaded CI runners the cooperative pool can be busy for seconds.
        let r = await source.waitForSettle(after: f0, minQuietMs: 30, timeoutMs: 20_000)
        _ = await feeder.value
        #expect(r.settled)
        let elapsed = MonotonicInstant.now().nanoseconds - start.nanoseconds
        #expect(elapsed >= 50 * ms)
        #expect(r.waitedNanoseconds >= 50 * ms && r.waitedNanoseconds <= elapsed)
    }

    @Test func manualClockBasics() async throws {
        let clock = ManualCaptureClock(nanoseconds: 0)
        try await clock.sleep(until: MonotonicInstant(nanoseconds: 0)) // past: returns at once
        clock.advance(to: MonotonicInstant(nanoseconds: 5))
        clock.advance(to: MonotonicInstant(nanoseconds: 1)) // backwards: no-op
        #expect(clock.now().nanoseconds == 5)
        let system = SystemCaptureClock()
        try await system.sleep(until: MonotonicInstant(nanoseconds: 0))
        try await system.sleep(until: MonotonicInstant(nanoseconds: system.now().nanoseconds + 1_000_000))
    }
}
