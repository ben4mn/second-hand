import Foundation
import SecondHandCore
import SecondHandProtocol
import Synchronization

/// Token totals per role for one run (every role's calls, not only the actor's turns).
public final class UsageMeter: Sendable {
    public struct Totals: Hashable, Sendable, Codable {
        public var model: String
        public var calls = 0
        public var inputTokens = 0
        public var outputTokens = 0
        public var cachedInputTokens = 0
        public var cacheWriteInputTokens = 0

        public init(model: String) { self.model = model }

        mutating func add(_ u: TokenUsage) {
            calls += 1
            inputTokens += u.inputTokens
            outputTokens += u.outputTokens
            cachedInputTokens += u.cachedInputTokens
            cacheWriteInputTokens += u.cacheWriteInputTokens
        }
    }

    private let totals = Mutex<[ModelRole: Totals]>([:])

    public init() {}

    public func record(_ usage: TokenUsage, role: ModelRole, model: String) {
        totals.withLock { $0[role, default: Totals(model: model)].add(usage) }
    }

    /// Totals keyed by `ModelRole.rawValue`.
    public func snapshot() -> [String: Totals] {
        totals.withLock { t in Dictionary(uniqueKeysWithValues: t.map { ($0.key.rawValue, $0.value) }) }
    }
}

/// Wraps a session and adds the usage of every finished turn to a `UsageMeter`.
/// Events pass through unchanged and in order. It takes a turn back (`TurnRetracting`) when the
/// session it wraps can (`canRetract`); a retracted turn's reported tokens stay counted.
public final class MeteredModelSession: TurnRetracting, Sendable {
    public let inner: any ModelSession
    public let role: ModelRole
    public let meter: UsageMeter
    public nonisolated let events: AsyncStream<ModelEvent>
    private let modelBox = ModelBox()

    public init(_ inner: any ModelSession, role: ModelRole, meter: UsageMeter) {
        self.inner = inner
        self.role = role
        self.meter = meter
        let (stream, cont) = AsyncStream<ModelEvent>.makeStream(bufferingPolicy: .unbounded)
        events = stream
        let source = inner.events
        let modelBox = self.modelBox
        Task {
            for await e in source {
                if case .turnFinished(let u, _) = e { meter.record(u, role: role, model: modelBox.value) }
                cont.yield(e)
            }
            cont.finish()
        }
    }

    public var capabilities: ProviderCapabilities { inner.capabilities }

    public func start(_ config: SessionConfig) async throws {
        modelBox.value = config.modelID
        try await inner.start(config)
    }

    public func send(_ input: TurnInput) async throws { try await inner.send(input) }
    public func interrupt() async { await inner.interrupt() }
    public func close() async { await inner.close() }

    /// True when the wrapped session can take a turn back.
    public var canRetract: Bool { (inner as? any TurnRetracting)?.canRetract ?? false }

    /// Takes the newest turn back in the wrapped session; nothing when it cannot (`canRetract`).
    public func retractTurn() async { await (inner as? any TurnRetracting)?.retractTurn() }
}

private final class ModelBox: Sendable {
    private let m = Mutex<String>("")
    var value: String {
        get { m.withLock { $0 } }
        set { m.withLock { $0 = newValue } }
    }
}
