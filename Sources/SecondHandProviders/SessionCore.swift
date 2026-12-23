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
    /// role-call timeout (5 s) and its first-byte timeout (8 s), so a watcher, safety or
    /// actor call that timed out counts too.
    public var staleConnectionSeconds: Double = 4
    /// Milliseconds a streamed call may go without output before an identical copy of its
    /// request goes out; a third goes out at 2.5 times as long, and the first copy with output
    /// wins. 0: no copies. Never for a server on this machine or the local network, where one
    /// machine would only do the work twice (`SessionCore.hedgeDelays`).
    public var hedgeAfterMs: Int

    public init(maxHistoryImages: Int = 0, maxHistoryTurns: Int = 30, promptCaching: Bool = true,
                defaultMaxOutputTokens: Int = 4096, classifierMaxOutputTokens: Int = 1024,
                extraBody: [String: JSONValue] = [:], imageResize: ImageResizeRule? = nil,
                turnReminder: String? = nil, hedgeAfterMs: Int = 1200) {
        self.hedgeAfterMs = hedgeAfterMs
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
///
/// Hedged requests: a streamed call that has said nothing after `hedgeDelays[0]` ms gets an
/// identical copy of its request, and a third at `hedgeDelays[1]` (on the client's spare
/// connection). The first copy whose stream carries text or reasoning (or finishes) wins: the
/// others are cancelled and only the winner's events reach `events`, so there is exactly one
/// reply. Until then a failed copy fails the call only when no other is still out (then with
/// the first error); a 429 or a retry-after answer stops further copies. Live (socket)
/// sessions do not use this engine, so they never send copies.
actor SessionCore {
    nonisolated let events: AsyncStream<ModelEvent>
    private let continuation: AsyncStream<ModelEvent>.Continuation
    private let wire: any WireAdapter
    nonisolated let http: StreamingHTTPClient
    private let keys: any APIKeyResolver
    nonisolated let options: SessionOptions
    /// When copies of a silent request go out, in ms after the first; empty: never.
    nonisolated let hedgeDelays: [Int]

    private(set) var config: SessionConfig?
    private var key: String?
    private(set) var history: [HistoryEntry] = []
    private var turnID = 0
    private(set) var turnOpen = false
    private var closed = false
    private var output = ""
    private var usage = TokenUsage()
    private var stopReason: StopReason?
    private var currentInput: TurnInput?
    /// The open turn's copies of its request, in the order they went out.
    private var copies: [Copy] = []
    /// The copy whose reply the turn delivers, once one has said something.
    private var winner: Int?
    /// Sends the next copy when its time comes.
    private var hedgeTask: Task<Void, Never>?
    /// Set after a 429 or a retry-after answer: no more copies this turn.
    private var hedgingStopped = false
    /// The first failure of a copy, kept while other copies are still out.
    private var firstError: ModelError?
    /// The history as it was before the newest `send`, until that turn is retracted
    /// (`retractTurn`) or the next `send`. Nil: nothing to take back.
    private var historyBeforeTurn: [HistoryEntry]?

    /// One copy of the turn's request.
    private struct Copy {
        let trace: RequestTrace
        var task: Task<Void, Never>?
        /// Still out: not failed, not cancelled.
        var running = true
        /// Events that came before any copy said something, delivered if this one wins.
        var held: [WireEvent] = []
    }

    /// With `connections`, the session uses the task's shared client for its host.
    init(wire: any WireAdapter, keys: any APIKeyResolver, environment: ProviderEnvironment, options: SessionOptions,
         connections: ProviderConnections? = nil) {
        self.wire = wire
        self.keys = keys
        self.options = options
        hedgeDelays = Self.hedgeDelays(hedgeAfterMs: options.hedgeAfterMs, server: wire.prewarmURL)
        http = connections?.client(for: wire.prewarmURL, environment: environment) ?? StreamingHTTPClient(environment: environment)
        (events, continuation) = AsyncStream.makeStream()
    }

    /// When copies go out: at `hedgeAfterMs` and at 2.5 times that (1.2 s and 3 s by default),
    /// so never more than 3 requests for one call. None when `hedgeAfterMs` is 0 or less, or
    /// for a server on this machine or the local network (`ProviderSessionFactory.isLocalNetwork`),
    /// where one machine would only do the same work twice.
    static func hedgeDelays(hedgeAfterMs ms: Int, server: URL?) -> [Int] {
        guard ms > 0, !ProviderSessionFactory.isLocalNetwork(server) else { return [] }
        return [ms, ms * 5 / 2]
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
        historyBeforeTurn = history
        turnID += 1
        turnOpen = true
        output = ""
        usage = TokenUsage()
        stopReason = nil
        currentInput = input
        copies = []
        winner = nil
        hedgingStopped = false
        firstError = nil
        let id = turnID
        sendCopy(id: id, request: request)
        if !hedgeDelays.isEmpty { hedgeTask = Task { await self.hedge(id: id, request: request) } }
    }

    func interrupt() {
        guard turnOpen else { return }
        // A request silent for this long is likely on a half-open connection (the agent's
        // stall limits are longer): do not let the resend or the other roles reuse it.
        for c in copies where c.running {
            if let stalled = c.trace.stalledSession(after: options.staleConnectionSeconds) { http.replace(stalled) }
        }
        finish(id: turnID, reason: .interrupted) // cancels every copy and the hedge timer
    }

    /// Takes back the newest turn (`TurnRetracting`): an open one ends as an interrupt does
    /// (every copy and the hedge timer cancelled, so a late reply is dropped by its turn id), and
    /// the history goes back to what it was before that turn's `send`, trimming and picture
    /// flags included. Nothing to take back: nothing happens.
    func retractTurn() {
        guard let before = historyBeforeTurn else { return }
        historyBeforeTurn = nil
        interrupt()
        history = before
    }

    func close() {
        interrupt()
        closed = true
        continuation.finish()
    }

    /// The `URLSession` each copy of the open turn's request went out on, in order.
    var copySessions: [URLSession?] { copies.map(\.trace.session) }

    // MARK: Copies

    private func sendCopy(id: Int, request: URLRequest) {
        let n = copies.count
        let trace = RequestTrace()
        copies.append(Copy(trace: trace))
        copies[n].task = Task { await self.runCopy(id: id, copy: n, request: request, trace: trace) }
    }

    /// Sends the next copy at each hedge time while no copy has said anything.
    private func hedge(id: Int, request: URLRequest) async {
        var waited = 0
        for at in hedgeDelays {
            do { try await http.environment.hedgeSleep(Double(at - waited) / 1000) } catch { return }
            waited = at
            guard !Task.isCancelled, turnOpen, id == turnID, winner == nil, !hedgingStopped else { return }
            let copy = copies.count + 1
            Log.providers.info("no output after \(at, privacy: .public) ms: sending copy \(copy, privacy: .public)")
            sendCopy(id: id, request: request)
        }
    }

    private func stopHedging() {
        hedgingStopped = true
        hedgeTask?.cancel()
        hedgeTask = nil
    }

    /// A 429 or a retry-after answer: the server asked for less, not more.
    private static func stopsCopies(_ error: ModelError) -> Bool { error.kind == .rateLimited || error.retryAfter != nil }

    private func runCopy(id: Int, copy n: Int, request: URLRequest, trace: RequestTrace) async {
        do {
            let bytes = try await http.open(request, onSpare: n >= 2, secrets: secrets, trace: trace) { [weak self] error, wait in
                await self?.retrying(id: id, copy: n, error, after: wait)
            }
            trace.progressed()
            var parser = SSEParser()
            var decoder = wire.makeDecoder()
            var done = false
            for try await b in bytes {
                guard let e = parser.push(b) else { continue }
                trace.progressed()
                if deliver(decoder.decode(e), id: id, copy: n) { done = true; break }
            }
            if !done {
                for e in parser.finish() where !done { done = deliver(decoder.decode(e), id: id, copy: n) }
            }
            if !done { streamEnded(id: id, copy: n) }
        } catch let e as ModelError {
            if e.kind == .cancelled || Task.isCancelled { copyCancelled(id: id, copy: n) } else { copyFailed(id: id, copy: n, e) }
        } catch is CancellationError {
            copyCancelled(id: id, copy: n)
        } catch let e as URLError {
            let err = HTTPErrorMapper.error(e, secrets: secrets)
            if StreamingHTTPClient.suggestsDeadConnection(e), let s = trace.stalledSession(after: 0) { http.replace(s) }
            if err.kind == .cancelled || Task.isCancelled { copyCancelled(id: id, copy: n) } else { copyFailed(id: id, copy: n, err) }
        } catch {
            if Task.isCancelled { copyCancelled(id: id, copy: n) } else {
                copyFailed(id: id, copy: n, ModelError(kind: .network, message: Redactor.redact("\(error)", secrets: secrets)))
            }
        }
    }

    /// Decoded events of copy `n`. Returns true when that copy should stop reading.
    private func deliver(_ events: [WireEvent], id: Int, copy n: Int) -> Bool {
        guard turnOpen, id == turnID else { return true }
        if let w = winner { return w == n ? apply(events, id: id) : true }
        copies[n].held += events
        for e in events {
            switch e {
            case .text(let t) where !t.isEmpty, .reasoning(let t) where !t.isEmpty:
                return claim(n, id: id)
            case .done:
                return claim(n, id: id) // a whole reply, even an empty one
            case .error(let err):
                copyFailed(id: id, copy: n, err)
                return true
            default:
                continue // usage, a stop reason, an empty delta: nothing said yet
            }
        }
        return false
    }

    /// Copy `n` said something first: it wins and its held events go out. Returns true when the turn is over.
    private func claim(_ n: Int, id: Int) -> Bool {
        winner = n
        hedgeTask?.cancel()
        hedgeTask = nil
        // The copy on the spare connection answered while every other copy heard nothing at all,
        // not even headers: the shared connection, not the server, is the likely stall, so later
        // requests get a fresh one.
        if n >= 2, let spare = copies[n].trace.session {
            let others = copies.indices.filter { $0 != n }.map { copies[$0].trace }
            if others.allSatisfy({ !$0.heard && $0.session !== spare }) {
                for t in others { if let s = t.session { http.replace(s) } }
            }
        }
        for i in copies.indices where i != n {
            copies[i].task?.cancel()
            copies[i].running = false
            copies[i].held = []
        }
        let held = copies[n].held
        copies[n].held = []
        return apply(held, id: id)
    }

    /// Copy `n`'s stream ended without a `done` event.
    private func streamEnded(id: Int, copy n: Int) {
        guard turnOpen, id == turnID else { return }
        if let w = winner {
            if w == n { endOfStream(id: id) }
            return
        }
        // Nothing said: a stop reason makes it a whole (empty) reply; otherwise it broke off.
        if copies[n].held.contains(where: { if case .stop = $0 { true } else { false } }) {
            if !claim(n, id: id) { endOfStream(id: id) }
        } else {
            copyFailed(id: id, copy: n, ModelError(kind: .network, message: "The stream ended before the reply finished", retryable: true))
        }
    }

    private func copyFailed(id: Int, copy n: Int, _ error: ModelError) {
        guard turnOpen, id == turnID else { return }
        if let w = winner {
            if w == n { fail(id: id, error) }
            return
        }
        copies[n].running = false
        copies[n].held = []
        if firstError == nil { firstError = error }
        if Self.stopsCopies(error) { stopHedging() }
        if !copies.contains(where: \.running) { fail(id: id, firstError ?? error) }
    }

    /// Copy `n` was cancelled. Our own cancels come after the turn ended or another copy won.
    private func copyCancelled(id: Int, copy n: Int) {
        guard turnOpen, id == turnID else { return }
        if let w = winner {
            if w == n { finish(id: id, reason: .interrupted) }
            return
        }
        copies[n].running = false
        if !copies.contains(where: \.running) { finish(id: id, reason: .interrupted) }
    }

    /// Copy `n` is sent again after a backoff: tell the consumer (it is not output), unless
    /// another copy is still out, so the turn is not really waiting on the backoff.
    private func retrying(id: Int, copy n: Int, _ error: ModelError, after seconds: Double) {
        guard turnOpen, id == turnID, winner == nil else { return }
        if Self.stopsCopies(error) { stopHedging() }
        guard !copies.indices.contains(where: { $0 != n && copies[$0].running }) else { return }
        let safe = ModelError(kind: error.kind, message: Redactor.redact(error.message, secrets: secrets), retryable: error.retryable,
                              retryAfter: error.retryAfter)
        continuation.yield(.retrying(safe, afterSeconds: seconds))
    }

    // MARK: Turn

    /// Applies the winning copy's decoded events. Returns true when the turn is over.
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

    /// Ends the turn: every copy still out and the hedge timer are cancelled.
    private func finish(id: Int, reason: StopReason) {
        guard turnOpen, id == turnID else { return }
        turnOpen = false
        hedgeTask?.cancel()
        hedgeTask = nil
        for c in copies { c.task?.cancel() }
        usage.requestsSent = max(1, copies.count)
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
