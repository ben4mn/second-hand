import CoreGraphics
import CoreVideo
import Foundation
import SecondHandCore
import Synchronization

/// Eyes: the production `FrameSource`. A persistent ScreenCaptureKit stream of one
/// display feeds a ring of recent frames, a change detector and the settle logic.
///
/// ```swift
/// let eyes = CaptureFrameSource(configuration: .init(tileBudget: TileBudget(maxLongSide: 1280)))
/// try await eyes.start()
/// let settle = await eyes.waitForSettle(after: eyes.latest()?.id, minQuietMs: 120, timeoutMs: 3000)
/// ```
///
/// Thread safety: frames arrive on the producer's queue; every public member may be
/// called from any task. Change detection runs under its own lock so readers only
/// ever wait for a ring insert.
public final class CaptureFrameSource: FrameSource {
    public let configuration: CaptureConfiguration

    private struct State {
        var ring: FrameRing
        var lastChanged: FrameID?
        var lastChangeAt: MonotonicInstant?
        var subscribers: [UUID: AsyncStream<FrameInfo>.Continuation] = [:]
        var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
        var running = false
        var displayID: CGDirectDisplayID?
    }

    private let state: Mutex<State>
    private let detector: Mutex<ChangeDetector>
    private let ids = FrameIDGenerator()
    private let producer: any FrameProducer
    private let clock: any CaptureClock
    private let encoder: FrameEncoder
    private let lifecycle = AsyncLock()
    private let stillRefreshCount = Atomic<Int>(0)

    /// A source backed by ScreenCaptureKit. Call `start()` to begin capturing.
    public convenience init(configuration: CaptureConfiguration = CaptureConfiguration()) {
        self.init(configuration: configuration,
                  producer: ScreenCaptureKitProducer(configuration: configuration),
                  clock: SystemCaptureClock())
    }

    init(configuration: CaptureConfiguration, producer: any FrameProducer, clock: any CaptureClock,
         encoder: FrameEncoder = FrameEncoder()) {
        self.configuration = configuration
        self.producer = producer
        self.clock = clock
        self.encoder = encoder
        state = Mutex(State(ring: FrameRing(capacity: configuration.ringCapacity, pixelRetention: configuration.pixelRetention),
                            displayID: configuration.displayID))
        detector = Mutex(ChangeDetector(config: configuration.changeDetection))
    }

    // MARK: Lifecycle

    /// Starts the stream on the configured (or last switched-to) display.
    public func start() async throws {
        try await lifecycle.run {
            guard !state.withLock({ $0.running }) else { return }
            let display = state.withLock { $0.displayID }
            try await producer.start(displayID: display) { [weak self] frame in self?.ingest(frame) }
            state.withLock { $0.running = true }
        }
    }

    /// Stops the stream and finishes every `frames` stream. Buffered frames stay readable.
    public func stop() async {
        await lifecycle.run {
            await producer.stop()
            let subs = state.withLock { s in
                s.running = false
                defer { s.subscribers.removeAll() }
                return Array(s.subscribers.values)
            }
            for c in subs { c.finish() }
        }
    }

    public var isRunning: Bool { state.withLock { $0.running } }

    /// The display being captured (nil: main display).
    public var displayID: CGDirectDisplayID? { state.withLock { $0.displayID } }

    /// Moves capture to another display. v1 captures only one display (the active
    /// one); the coordinator calls this when the user's focus moves, for example to
    /// the display under the pointer. Frame IDs keep increasing across the switch;
    /// the first frame of the new display counts as a full change. If the source is
    /// running the stream restarts; otherwise the next `start()` uses the new display.
    public func switchDisplay(to displayID: CGDirectDisplayID?) async throws {
        try await lifecycle.run {
            let wasRunning = state.withLock { s in
                s.displayID = displayID
                return s.running
            }
            guard wasRunning else { return }
            await producer.stop()
            detector.withLock { $0.reset() }
            do {
                try await producer.start(displayID: displayID) { [weak self] frame in self?.ingest(frame) }
            } catch {
                state.withLock { $0.running = false }
                throw error
            }
        }
    }

    // MARK: Ingest

    /// Analyses and buffers one frame; returns its metadata (nil if the luma plane
    /// could not be read).
    @discardableResult
    func ingest(_ frame: CapturedFrame) -> FrameInfo? {
        let picture = CGSize(width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer))
        let box = PixelBufferBox(frame.pixelBuffer)
        let delivered: (FrameInfo, [AsyncStream<FrameInfo>.Continuation], [AsyncStream<Void>.Continuation])? = detector.withLock { det in
            guard let result = det.process(frame.pixelBuffer, geometry: frame.geometry) else { return nil }
            let info = FrameInfo(id: ids.next(), capturedAt: frame.capturedAt, geometry: frame.geometry,
                                 pictureSize: picture, changeScore: result.score)
            let record = FrameRecord(info: info, thumbnail: result.thumbnail, changed: result.changed,
                                     mass: result.mass, cells: result.cells, pixels: box)
            return state.withLock { s in
                s.ring.append(record)
                if result.changed {
                    s.lastChanged = info.id
                    s.lastChangeAt = info.capturedAt
                }
                return (info, Array(s.subscribers.values), Array(s.waiters.values))
            }
        }
        guard let (info, subs, waiters) = delivered else {
            Log.capture.error("dropped a frame: unreadable luma plane")
            return nil
        }
        for c in subs { c.yield(info) }
        for w in waiters { w.yield() }
        return info
    }

    // MARK: FrameSource

    public var frames: AsyncStream<FrameInfo> {
        let (stream, continuation) = AsyncStream<FrameInfo>.makeStream(bufferingPolicy: .bufferingNewest(configuration.ringCapacity))
        let id = UUID()
        state.withLock { $0.subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func latest() -> FrameInfo? { state.withLock { $0.ring.latest?.info } }

    public func frameInfo(_ id: FrameID) -> FrameInfo? { state.withLock { $0.ring.record(id)?.info } }

    /// Changed-mass details of a buffered frame, for diagnostics and tests.
    func record(_ id: FrameID) -> FrameRecord? { state.withLock { $0.ring.record(id) } }

    public func encode(_ id: FrameID, as encoding: ImageEncoding, maxLongSide: Int?) async throws -> EncodedFrame {
        guard let pixels = state.withLock({ $0.ring.record(id)?.pixels }) else {
            throw FrameSourceError.frameUnavailable(id)
        }
        let (data, size) = try encoder.encode(pixels.buffer, as: encoding, maxLongSide: maxLongSide)
        return EncodedFrame(frameID: id, encoding: encoding, pixelSize: size.cgSize, data: data, encodedAt: clock.now())
    }

    public func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int) async -> SettleResult {
        await waitForSettle(after: after, minQuietMs: minQuietMs, timeoutMs: timeoutMs, changeTimeoutMs: nil)
    }

    /// `waitForSettle` with an early exit: with `after` set, if no change has started
    /// within `changeTimeoutMs`, return right then (`changed == false`,
    /// `timedOut == true`) instead of waiting the full `timeoutMs`. Use it when an
    /// action may legitimately do nothing visible (for example pressing a key in an
    /// empty field). Cancellation returns early with `timedOut == true`.
    public func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int, changeTimeoutMs: Int?) async -> SettleResult {
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let waiterID = UUID()
        let request: SettleRequest = state.withLock { s in
            s.waiters[waiterID] = wake
            return SettleRequest(start: clock.now(), after: after, minQuietMs: minQuietMs, timeoutMs: timeoutMs,
                                 changeTimeoutMs: changeTimeoutMs, baseline: s.ring.latest?.info.id)
        }
        defer { _ = state.withLock { $0.waiters.removeValue(forKey: waiterID) } }

        return await withTaskCancellationHandler {
            var timer: Task<Void, Never>?
            let refresher = after == nil ? nil : stillRefresher(from: request.baseline)
            defer {
                timer?.cancel()
                refresher?.cancel()
            }
            var iterator = wakes.makeAsyncIterator()
            while true {
                let snapshot = changeSnapshot()
                if Task.isCancelled { return SettleEvaluator.cancelled(request, snapshot, now: clock.now()) }
                switch SettleEvaluator.evaluate(request, snapshot, now: clock.now()) {
                case let .finished(result):
                    return result
                case let .pending(deadline):
                    timer?.cancel()
                    timer = Task { [clock] in
                        if (try? await clock.sleep(until: deadline)) != nil { wake.yield() }
                    }
                    if await iterator.next() == nil {
                        return SettleEvaluator.cancelled(request, changeSnapshot(), now: clock.now())
                    }
                }
            }
        } onCancel: {
            wake.finish()
        }
    }

    /// While a settle wait runs: every `stillRefreshMs` without a new frame, ask the
    /// producer for a still frame (see `CaptureConfiguration.stillRefreshMs`).
    private func stillRefresher(from baseline: FrameID?) -> Task<Void, Never>? {
        guard let interval = configuration.stillRefreshMs, producer.supportsRefresh else { return nil }
        let step = UInt64(interval) * 1_000_000
        return Task { [weak self, clock] in
            var seen = baseline
            while !Task.isCancelled {
                guard (try? await clock.sleep(until: MonotonicInstant(nanoseconds: clock.now().nanoseconds &+ step))) != nil,
                      let self, !Task.isCancelled else { return }
                let latest = self.state.withLock { $0.ring.latest?.info.id }
                if latest == seen {
                    if await self.producer.refresh() { self.stillRefreshCount.add(1, ordering: .relaxed) }
                }
                seen = self.state.withLock { $0.ring.latest?.info.id }
            }
        }
    }

    /// How many still frames settle waits have asked for (diagnostics, tests).
    public var stillRefreshes: Int { stillRefreshCount.load(ordering: .relaxed) }

    func changeSnapshot() -> ChangeSnapshot {
        state.withLock { ChangeSnapshot(latest: $0.ring.latest?.info.id, lastChanged: $0.lastChanged, lastChangeAt: $0.lastChangeAt) }
    }

    /// True if the screen changed since frame `since`.
    ///
    /// Two checks, either is enough: (1) history: any frame after `since` that
    /// counted as a change and marked a cell inside the region; (2) direct: the newest
    /// frame's thumbnail differs from `since`'s by at least `minChangedArea` pt² inside
    /// the region. The region is the square of half-side `radius` points around `near`
    /// (the whole display when `near` is nil). A point whose square misses this
    /// display reports false. If `since` has left the ring, the answer is
    /// conservative: true if anything changed after it anywhere.
    public func hasChanged(since: FrameID, near: CGPoint?, radius: CGFloat) -> Bool {
        hasChanged(since: since, until: nil, near: near, radius: radius)
    }

    public func hasChanged(since: FrameID, until: FrameID?, near: CGPoint?, radius: CGFloat) -> Bool {
        if let until, until <= since { return false }
        let snapshot: (base: FrameRecord?, later: [FrameRecord], lastChanged: FrameID?, oldest: FrameID?) = state.withLock { s in
            var later = Array(s.ring.records(after: since))
            if let until { later.removeAll { $0.info.id > until } }
            return (s.ring.record(since), later, s.lastChanged, s.ring.oldest?.info.id)
        }
        guard let latest = snapshot.later.last else { return false }
        guard let base = snapshot.base else {
            // Evicted (or never buffered): fall back to the global change history.
            return snapshot.lastChanged.map { $0 > since } ?? false
        }
        if base.info.geometry != latest.info.geometry || base.thumbnail.width != latest.thumbnail.width
            || base.thumbnail.height != latest.thumbnail.height {
            return true
        }
        let thumb = latest.thumbnail
        let config = configuration.changeDetection

        var x0 = 0, y0 = 0, x1 = thumb.width, y1 = thumb.height
        if let p = near {
            let frame = latest.info.geometry.frame
            guard frame.width > 0, frame.height > 0 else { return false }
            let r = max(0, radius)
            let region = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
            let hit = region.intersection(frame)
            guard !hit.isNull, hit.width > 0 || hit.height > 0 || frame.contains(p) else { return false }
            let sx = CGFloat(thumb.width) / frame.width
            let sy = CGFloat(thumb.height) / frame.height
            x0 = max(0, Int(((hit.minX - frame.minX) * sx).rounded(.down)))
            y0 = max(0, Int(((hit.minY - frame.minY) * sy).rounded(.down)))
            x1 = min(thumb.width, max(x0 + 1, Int(((hit.maxX - frame.minX) * sx).rounded(.up))))
            y1 = min(thumb.height, max(y0 + 1, Int(((hit.maxY - frame.minY) * sy).rounded(.up))))
        }

        // (1) History of flagged cells.
        let cs = config.cellSize
        let c0 = x0 / cs, c1 = (x1 - 1) / cs
        let r0 = y0 / cs, r1 = (y1 - 1) / cs
        for record in snapshot.later where record.changed {
            let cells = record.cells
            guard cells.columns == (thumb.width + cs - 1) / cs else { return true }
            for row in r0...min(r1, cells.rows - 1) {
                for col in c0...min(c1, cells.columns - 1) where cells.contains(column: col, row: row) {
                    return true
                }
            }
        }
        // (2) Direct comparison of then and now.
        let mass = ChangeDetector.regionMass(base.thumbnail, thumb, x0: x0, y0: y0, x1: x1, y1: y1, noiseFloor: config.noiseFloor)
        return mass >= config.minChangedArea && mass > 0
    }
}

/// Serializes async lifecycle calls (start/stop/switch) without blocking threads.
final class AsyncLock: Sendable {
    private let state = Mutex<(locked: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func run<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { s -> Bool in
                if !s.locked { s.locked = true; return true }
                s.waiters.append(c)
                return false
            }
            if ready { c.resume() }
        }
    }

    private func release() {
        let next = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if s.waiters.isEmpty { s.locked = false; return nil }
            return s.waiters.removeFirst()
        }
        next?.resume()
    }
}
