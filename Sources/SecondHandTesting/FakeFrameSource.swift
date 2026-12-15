import CoreGraphics
import Foundation
import SecondHandCore
import Synchronization

/// A scripted `FrameSource` for tests. Push frames by hand, queue settle results,
/// and override the stale-check rule.
public final class FakeFrameSource: FrameSource {
    /// Decides `hasChanged(since:near:radius:)`. Default: any newer frame has a
    /// `changeScore > 0`.
    public typealias ChangeRule = @Sendable (_ since: FrameID, _ near: CGPoint?, _ radius: CGFloat, _ frames: [FrameInfo]) -> Bool

    private struct State {
        var frames: [FrameInfo] = []
        var subscribers: [UUID: AsyncStream<FrameInfo>.Continuation] = [:]
        var settleQueue: [SettleResult] = []
        var settleCalls: [(after: FrameID?, minQuietMs: Int, timeoutMs: Int)] = []
        var encodeCalls: [(FrameID, ImageEncoding, Int?)] = []
        var changeRule: ChangeRule
    }

    private let state: Mutex<State>

    public static let defaultChangeRule: ChangeRule = { since, _, _, frames in
        frames.contains { $0.id > since && $0.changeScore > 0 }
    }

    public init(frames: [FrameInfo] = []) {
        state = Mutex(State(frames: frames, changeRule: Self.defaultChangeRule))
    }

    /// A frame of a 1440x900-point Retina display at the origin, 2880x1800 pixels.
    public static func makeFrame(_ id: UInt64, changeScore: Double = 0,
                                 geometry: DisplayGeometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2),
                                 pictureSize: CGSize = CGSize(width: 2880, height: 1800)) -> FrameInfo {
        FrameInfo(id: FrameID(id), capturedAt: .now(), geometry: geometry, pictureSize: pictureSize, changeScore: changeScore)
    }

    // MARK: Scripting

    /// Adds a frame and delivers it to every `frames` subscriber.
    public func push(_ frame: FrameInfo) {
        let subs = state.withLock { s in
            s.frames.append(frame)
            return Array(s.subscribers.values)
        }
        for c in subs { c.yield(frame) }
    }

    /// Queues the result of the next `waitForSettle` call. With an empty queue the
    /// fake answers immediately from the frames it has.
    public func enqueueSettle(_ result: SettleResult) {
        state.withLock { $0.settleQueue.append(result) }
    }

    public func setChangeRule(_ rule: @escaping ChangeRule) {
        state.withLock { $0.changeRule = rule }
    }

    /// Ends every `frames` stream.
    public func stop() {
        let subs = state.withLock { s in
            defer { s.subscribers.removeAll() }
            return Array(s.subscribers.values)
        }
        for c in subs { c.finish() }
    }

    public var settleCallCount: Int { state.withLock { $0.settleCalls.count } }
    public var encodeCallCount: Int { state.withLock { $0.encodeCalls.count } }

    // MARK: FrameSource

    public var frames: AsyncStream<FrameInfo> {
        let (stream, continuation) = AsyncStream<FrameInfo>.makeStream()
        let id = UUID()
        state.withLock { $0.subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    public func latest() -> FrameInfo? { state.withLock { $0.frames.last } }

    public func frameInfo(_ id: FrameID) -> FrameInfo? {
        state.withLock { s in s.frames.last { $0.id == id } }
    }

    public func encode(_ id: FrameID, as encoding: ImageEncoding, maxLongSide: Int?) async throws -> EncodedFrame {
        guard let info = frameInfo(id) else { throw FrameSourceError.frameUnavailable(id) }
        state.withLock { $0.encodeCalls.append((id, encoding, maxLongSide)) }
        var size = info.pictureSize
        if let maxLongSide, max(size.width, size.height) > CGFloat(maxLongSide) {
            let k = CGFloat(maxLongSide) / max(size.width, size.height)
            size = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
        }
        return EncodedFrame(frameID: id, encoding: encoding, pixelSize: size, data: Data("fake-frame-\(id.rawValue)".utf8), encodedAt: .now())
    }

    public func waitForSettle(after: FrameID?, minQuietMs: Int, timeoutMs: Int) async -> SettleResult {
        state.withLock { s in
            s.settleCalls.append((after, minQuietMs, timeoutMs))
            if !s.settleQueue.isEmpty { return s.settleQueue.removeFirst() }
            let latest = s.frames.last?.id
            let changed = after.map { a in s.frames.contains { $0.id > a && $0.changeScore > 0 } } ?? false
            return SettleResult(frameID: latest, changed: changed, timedOut: after != nil && !changed)
        }
    }

    public func hasChanged(since: FrameID, near: CGPoint?, radius: CGFloat) -> Bool {
        hasChanged(since: since, until: nil, near: near, radius: radius)
    }

    /// The rule sees only frames up to `until`.
    public func hasChanged(since: FrameID, until: FrameID?, near: CGPoint?, radius: CGFloat) -> Bool {
        let (rule, frames) = state.withLock { ($0.changeRule, $0.frames) }
        return rule(since, near, radius, until.map { u in frames.filter { $0.id <= u } } ?? frames)
    }
}
