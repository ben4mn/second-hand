import Foundation
import SecondHandCore
import SecondHandProtocol

/// What a provider's stream decoder reports.
enum WireEvent: Equatable {
    /// Output for the action channel.
    case text(String)
    /// Reasoning or refusal text: shown, never parsed.
    case reasoning(String)
    /// Token counts; non-nil fields replace earlier values.
    case usage(input: Int?, output: Int?, cacheRead: Int?, cacheWrite: Int?)
    case stop(StopReason)
    case error(ModelError)
    /// The stream is complete.
    case done
}

/// Decodes one provider's SSE events.
protocol WireDecoder {
    mutating func decode(_ event: SSEEvent) -> [WireEvent]
}

/// One earlier exchange in a stateful session.
struct HistoryEntry {
    var input: TurnInput
    var output: String
    var includeImages: Bool
}

/// Everything a provider needs to build one request.
struct RequestContext {
    var config: SessionConfig
    var key: String?
    /// Earlier turns, oldest first (empty for stateless roles).
    var history: [HistoryEntry]
    var input: TurnInput
    /// True for actor and planner sessions, which keep history and cache it.
    var stateful: Bool
    var promptCaching: Bool
    var extraBody: [String: JSONValue] = [:]
    var imageResize: ImageResizeRule?
    /// Added after the newest turn's parts (nil for none).
    var turnReminder: String?
    /// Where the second cache breakpoint goes. False: on the newest turn (earlier pictures
    /// stay in the history, so the next request repeats it). True: on the end of the history
    /// (a text history: the newest turn's picture is gone from the next request, so caching
    /// it would be wasted, while the history before it is repeated byte for byte).
    var cacheHistoryEnd = false

    /// `body` with the catalog's extra parameters merged in, as JSON.
    func encode(_ body: [String: Any]) throws -> Data {
        var b = body
        for (k, v) in extraBody { b[k] = v.foundationValue }
        return try JSON.data(b)
    }
}

/// A provider's request format and stream format.
protocol WireAdapter: Sendable {
    var requiresKey: Bool { get }
    var prewarmURL: URL? { get }
    func makeRequest(_ context: RequestContext) throws -> URLRequest
    func makeDecoder() -> any WireDecoder
}

/// Settings shared by every HTTP session.
public struct SessionOptions: Hashable, Sendable {
    /// Earlier turns whose pictures stay in the request. 0 (the default): the current picture
    /// only; earlier turns stay as text (commands, receipts, "Frame N (picture no longer
    /// shown)."). Measured on a fast vision model, earlier pictures made the first command
    /// slower and moved its clicks. Above 0, older pictures are dropped in batches (when twice
    /// this many have piled up) so the cached prefix rarely changes.
    public var maxHistoryImages: Int
    /// Earlier turns kept at all; trimmed to half when exceeded.
    public var maxHistoryTurns: Int
    /// Mark cache breakpoints (where the provider supports them).
    public var promptCaching: Bool
    /// Output cap when `SessionConfig.maxOutputTokens` is nil: actor and planner.
    public var defaultMaxOutputTokens: Int
    /// Output cap when `SessionConfig.maxOutputTokens` is nil: watcher and safety.
    public var classifierMaxOutputTokens: Int
    /// Extra top-level request parameters (from the catalog's `extraParams`); they
    /// override what the client sets.
    public var extraBody: [String: JSONValue]
    /// The model's server resizes pictures (`resizedPixels` models): frame labels
    /// state the size the model sees, so its pixel answers match the label.
    public var imageResize: ImageResizeRule?
    /// The catalog's `turnReminder`; sent with actor turns on chat-completions servers.
    public var turnReminder: String?
    /// An interrupt of a request that has made no progress for this long counts as a
    /// stall: its connection is replaced for every session sharing it. Below the agent's
    /// role-call timeout (10 s), so a watcher or safety call that timed out counts too.
    public var staleConnectionSeconds: Double = 8

    public init(maxHistoryImages: Int = 0, maxHistoryTurns: Int = 30, promptCaching: Bool = true,
                defaultMaxOutputTokens: Int = 4096, classifierMaxOutputTokens: Int = 1024,
                extraBody: [String: JSONValue] = [:], imageResize: ImageResizeRule? = nil,
                turnReminder: String? = nil) {
        self.extraBody = extraBody
        self.turnReminder = turnReminder
        self.imageResize = imageResize
        self.maxHistoryImages = maxHistoryImages
        self.maxHistoryTurns = maxHistoryTurns
        self.promptCaching = promptCaching
        self.defaultMaxOutputTokens = defaultMaxOutputTokens
        self.classifierMaxOutputTokens = classifierMaxOutputTokens
    }

    func maxOutputTokens(_ config: SessionConfig) -> Int {
        config.maxOutputTokens ?? (config.role == .actor || config.role == .planner ? defaultMaxOutputTokens : classifierMaxOutputTokens)
    }
}

/// The turn engine shared by every HTTP provider: lifecycle, history, streaming,
/// interruption. Providers only supply a `WireAdapter`.
actor SessionCore {
    nonisolated let events: AsyncStream<ModelEvent>
    private let continuation: AsyncStream<ModelEvent>.Continuation
    private let wire: any WireAdapter
    nonisolated let http: StreamingHTTPClient
    private let keys: any APIKeyResolver
    nonisolated let options: SessionOptions

    private(set) var config: SessionConfig?
    private var key: String?
    private(set) var history: [HistoryEntry] = []
    private var turnTask: Task<Void, Never>?
    private var turnID = 0
    private(set) var turnOpen = false
    private var closed = false
    private var output = ""
    private var usage = TokenUsage()
    private var stopReason: StopReason?
    private var currentInput: TurnInput?
    /// The request of the open turn.
    private var trace: RequestTrace?

    /// With `connections`, the session uses the task's shared client for its host.
    init(wire: any WireAdapter, keys: any APIKeyResolver, environment: ProviderEnvironment, options: SessionOptions,
         connections: ProviderConnections? = nil) {
        self.wire = wire
        self.keys = keys
        self.options = options
        http = connections?.client(for: wire.prewarmURL, environment: environment) ?? StreamingHTTPClient(environment: environment)
        (events, continuation) = AsyncStream.makeStream()
    }

    private var secrets: [String] { key.map { [$0] } ?? [] }

    func start(_ config: SessionConfig) throws {
        guard !closed else { throw ModelError(kind: .invalidRequest, message: "The session is closed") }
        let k: String?
        do { k = try keys.apiKey(for: config.apiKey) } catch {
            throw ModelError(kind: .auth, message: "Could not read the API key (\(config.apiKey))")
        }
        if wire.requiresKey, (k ?? "").isEmpty {
            throw ModelError(kind: .auth, message: "No API key stored for \(config.apiKey)")
        }
        self.config = config
        key = (k ?? "").isEmpty ? nil : k
        if http.environment.prewarm, let url = wire.prewarmURL { http.prewarm(url) }
    }

    func send(_ input: TurnInput) throws {
        guard !closed else { throw ModelError(kind: .invalidRequest, message: "The session is closed") }
        guard let config else { throw ModelError(kind: .invalidRequest, message: "The session was not started") }
        guard !turnOpen else { throw ModelError(kind: .invalidRequest, message: "A turn is already running") }
        let stateful = config.role == .actor || config.role == .planner
        let ctx = RequestContext(config: config, key: key, history: stateful ? history : [], input: input,
                                 stateful: stateful, promptCaching: options.promptCaching, extraBody: options.extraBody,
                                 imageResize: options.imageResize,
                                 turnReminder: config.role == .actor ? options.turnReminder : nil,
                                 cacheHistoryEnd: options.maxHistoryImages <= 0)
        let request: URLRequest
        do { request = try wire.makeRequest(ctx) } catch let e as ModelError { throw e } catch {
            throw ModelError(kind: .invalidRequest, message: Redactor.redact("Could not build the request: \(error)", secrets: secrets))
        }
        turnID += 1
        turnOpen = true
        output = ""
        usage = TokenUsage()
        stopReason = nil
        currentInput = input
        let id = turnID
        let trace = RequestTrace()
        self.trace = trace
        turnTask = Task { await self.run(id: id, request: request, trace: trace) }
    }

    func interrupt() {
        guard turnOpen else { return }
        // A request silent for this long is likely on a half-open connection (the agent's
        // stall limits are longer): do not let the resend or the other roles reuse it.
        if let stalled = trace?.stalledSession(after: options.staleConnectionSeconds) { http.replace(stalled) }
        turnTask?.cancel()
        finish(id: turnID, reason: .interrupted)
    }

    func close() {
        interrupt()
        closed = true
        continuation.finish()
    }

    // MARK: Turn

    private func run(id: Int, request: URLRequest, trace: RequestTrace) async {
        do {
            let bytes = try await http.open(request, secrets: secrets, trace: trace) { [weak self] error, wait in
                await self?.retrying(id: id, error, after: wait)
            }
            trace.progressed()
            var parser = SSEParser()
            var decoder = wire.makeDecoder()
            var done = false
            for try await b in bytes {
                guard let e = parser.push(b) else { continue }
                trace.progressed()
                if apply(decoder.decode(e), id: id) { done = true; break }
            }
            if !done {
                for e in parser.finish() where !done { done = apply(decoder.decode(e), id: id) }
            }
            if !done { endOfStream(id: id) }
        } catch let e as ModelError {
            if e.kind == .cancelled || Task.isCancelled { finish(id: id, reason: .interrupted) } else { fail(id: id, e) }
        } catch is CancellationError {
            finish(id: id, reason: .interrupted)
        } catch let e as URLError {
            let err = HTTPErrorMapper.error(e, secrets: secrets)
            if StreamingHTTPClient.suggestsDeadConnection(e), let s = trace.stalledSession(after: 0) { http.replace(s) }
            if err.kind == .cancelled || Task.isCancelled { finish(id: id, reason: .interrupted) } else { fail(id: id, err) }
        } catch {
            if Task.isCancelled { finish(id: id, reason: .interrupted) } else {
                fail(id: id, ModelError(kind: .network, message: Redactor.redact("\(error)", secrets: secrets)))
            }
        }
    }

    /// The request is sent again after a backoff: tell the consumer (it is not output).
    private func retrying(id: Int, _ error: ModelError, after seconds: Double) {
        guard turnOpen, id == turnID else { return }
        let safe = ModelError(kind: error.kind, message: Redactor.redact(error.message, secrets: secrets), retryable: error.retryable,
                              retryAfter: error.retryAfter)
        continuation.yield(.retrying(safe, afterSeconds: seconds))
    }

    /// Applies decoded events. Returns true when the turn is over.
    private func apply(_ events: [WireEvent], id: Int) -> Bool {
        for e in events {
            guard turnOpen, id == turnID else { return true }
            switch e {
            case .text(let t):
                guard !t.isEmpty else { continue }
                output += t
                continuation.yield(.actionText(t))
            case .reasoning(let t):
                if !t.isEmpty { continuation.yield(.textDelta(t)) }
            case .usage(let input, let out, let read, let write):
                if let input { usage.inputTokens = input }
                if let out { usage.outputTokens = out }
                if let read { usage.cachedInputTokens = read }
                if let write { usage.cacheWriteInputTokens = write }
            case .stop(let r):
                stopReason = r
            case .error(let err):
                fail(id: id, err)
                return true
            case .done:
                finish(id: id, reason: stopReason ?? .completed)
                return true
            }
        }
        return false
    }

    private func endOfStream(id: Int) {
        guard turnOpen, id == turnID else { return }
        if let r = stopReason {
            finish(id: id, reason: r)
        } else if !output.isEmpty {
            finish(id: id, reason: .completed)
        } else {
            fail(id: id, ModelError(kind: .network, message: "The stream ended before the reply finished", retryable: true))
        }
    }

    private func fail(id: Int, _ error: ModelError) {
        guard turnOpen, id == turnID else { return }
        let safe = ModelError(kind: error.kind, message: Redactor.redact(error.message, secrets: secrets), retryable: error.retryable,
                              retryAfter: error.retryAfter)
        continuation.yield(.error(safe))
        finish(id: id, reason: .error)
    }

    private func finish(id: Int, reason: StopReason) {
        guard turnOpen, id == turnID else { return }
        turnOpen = false
        turnTask = nil
        trace = nil
        if reason != .error, let input = currentInput, let config, config.role == .actor || config.role == .planner {
            remember(input, output: output.isEmpty ? (reason == .interrupted ? "(interrupted before any output)" : "(no output)") : output)
        }
        currentInput = nil
        continuation.yield(.turnFinished(usage, reason))
    }

    /// Keeps the finished turn. With `maxHistoryImages` 0 it never keeps a picture, so no
    /// later request can carry a stale one.
    private func remember(_ input: TurnInput, output: String) {
        let keep = max(0, options.maxHistoryImages)
        history.append(HistoryEntry(input: input, output: output, includeImages: keep > 0))
        if history.count > options.maxHistoryTurns {
            history.removeFirst(history.count - max(1, options.maxHistoryTurns / 2))
        }
        guard keep > 0 else { return }
        if history.filter(\.includeImages).count > 2 * keep {
            let keepFrom = max(0, history.count - keep)
            for i in history.indices where i < keepFrom { history[i].includeImages = false }
        }
    }
}
