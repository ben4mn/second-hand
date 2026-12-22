import Foundation
import Synchronization
import SecondHandCore
import SecondHandProtocol

/// When and how often to retry a request that failed before any output arrived.
public struct RetryPolicy: Hashable, Sendable {
    /// Retries after the first attempt.
    public var maxRetries: Int
    /// First backoff, seconds; doubles each retry.
    public var baseDelay: Double
    /// Longest single wait, seconds (also caps `retry-after`).
    public var maxDelay: Double
    /// Random extra wait, 0...jitter × delay.
    public var jitter: Double

    public init(maxRetries: Int = 3, baseDelay: Double = 0.5, maxDelay: Double = 8, jitter: Double = 0.2) {
        self.maxRetries = maxRetries
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.jitter = jitter
    }

    public static let none = RetryPolicy(maxRetries: 0)

    /// Delay before retry number `attempt` (0-based), honoring a server `retry-after`.
    public func delay(attempt: Int, retryAfter: Double?, random: Double = Double.random(in: 0...1)) -> Double {
        if let r = retryAfter, r >= 0 { return min(r, maxDelay) }
        let d = min(baseDelay * pow(2, Double(attempt)), maxDelay)
        return d + d * jitter * random
    }
}

/// Shared networking settings for provider sessions.
public struct ProviderEnvironment: Sendable {
    /// Base configuration for the session's `URLSession`. Tests add stub protocol classes.
    public var configuration: URLSessionConfiguration
    public var retry: RetryPolicy
    /// Open the TLS/HTTP-2 connection at `start` with a cheap request, so the first
    /// turn does not pay for the handshake.
    public var prewarm: Bool
    /// How the session waits between retries (injectable for tests).
    public var sleep: @Sendable (Double) async throws -> Void
    /// How the session waits, in seconds, before it sends a copy of a request that has said
    /// nothing yet (`SessionOptions.hedgeAfterMs`). Cancelled when the reply arrives.
    /// Injectable, so tests decide when it fires instead of waiting.
    public var hedgeSleep: @Sendable (Double) async throws -> Void

    public init(configuration: URLSessionConfiguration = ProviderEnvironment.defaultConfiguration(),
                retry: RetryPolicy = RetryPolicy(), prewarm: Bool = true,
                sleep: @escaping @Sendable (Double) async throws -> Void = ProviderEnvironment.realSleep,
                hedgeSleep: @escaping @Sendable (Double) async throws -> Void = ProviderEnvironment.realSleep) {
        self.configuration = configuration
        self.retry = retry
        self.prewarm = prewarm
        self.sleep = sleep
        self.hedgeSleep = hedgeSleep
    }

    /// `Task.sleep` for that many seconds.
    public static let realSleep: @Sendable (Double) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }

    /// Ephemeral (no cookies or cache), HTTP/2-friendly settings.
    public static func defaultConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 600
        c.httpMaximumConnectionsPerHost = 4
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        return c
    }
}

/// Maps HTTP failures to `ModelError`, with any secret removed from the message.
enum HTTPErrorMapper {
    static func error(status: Int, body: Data, secrets: [String]) -> ModelError {
        let detail = message(from: body)
        let text = Redactor.redact("HTTP \(status)\(detail.map { ": \($0)" } ?? "")", secrets: secrets)
        switch status {
        case 401, 403: return ModelError(kind: .auth, message: text)
        case 408: return ModelError(kind: .network, message: text, retryable: true)
        case 429: return ModelError(kind: .rateLimited, message: text, retryable: true)
        case 400, 404, 409, 413, 415, 422: return ModelError(kind: .invalidRequest, message: text)
        case 500...599: return ModelError(kind: .provider, message: text, retryable: true)
        default: return ModelError(kind: .provider, message: text)
        }
    }

    /// Pulls `error.message` (or `message`, or `error` as text) out of a JSON error body.
    static func message(from body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let e = obj["error"] as? [String: Any] {
                let type = (e["type"] as? String) ?? (e["code"] as? String) ?? (e["status"] as? String)
                let msg = e["message"] as? String
                return [type, msg].compactMap { $0 }.joined(separator: ": ")
            }
            if let m = obj["message"] as? String { return m }
            if let e = obj["error"] as? String { return e }
        }
        let s = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    static func error(_ urlError: URLError, secrets: [String]) -> ModelError {
        if urlError.code == .cancelled { return ModelError(kind: .cancelled, message: "Cancelled") }
        let retryable: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost, .notConnectedToInternet]
        return ModelError(kind: .network, message: Redactor.redact("Network error: \(urlError.localizedDescription)", secrets: secrets),
                          retryable: retryable.contains(urlError.code))
    }
}

/// Opens streaming HTTP requests with retry and backoff. Only failures before the
/// response body starts are retried; once a stream is open, errors go to the caller.
/// Copies share one `URLSession` (and its connections).
struct StreamingHTTPClient: Sendable {
    let environment: ProviderEnvironment
    private let connection: Connection
    /// A second `URLSession` (its own connections), made on first use, for the last copy of
    /// a hedged request: if the shared connection itself is what stalled, that copy does not
    /// wait on it too.
    private let spare: Connection
    private let warmed = Once()

    init(environment: ProviderEnvironment) {
        self.environment = environment
        connection = Connection(configuration: environment.configuration)
        spare = Connection(configuration: environment.configuration, lazily: true)
    }

    /// The `URLSession` requests go out on now.
    var session: URLSession { connection.current }

    /// The spare `URLSession` (see `spare`).
    var spareSession: URLSession { spare.current }

    /// Drops `failed` (a connection that stalled or timed out) for a fresh `URLSession`, so
    /// the resend and every session sharing this client do not reuse a half-open
    /// connection. Nothing happens if it was replaced already.
    func replace(_ failed: URLSession) {
        connection.replace(failed)
        spare.replace(failed)
    }

    /// Network errors that suggest the connection itself is broken.
    static func suggestsDeadConnection(_ e: URLError) -> Bool {
        [.timedOut, .networkConnectionLost].contains(e.code)
    }

    /// Opens `request` and returns the body stream of a 2xx response. `onRetry` hears of
    /// each backoff before it starts. Throws `ModelError` (never a raw error); a final
    /// failure keeps the server's `retry-after`. `onSpare`: on the spare `URLSession`.
    func open(_ request: URLRequest, onSpare: Bool = false, secrets: [String], trace: RequestTrace? = nil,
              onRetry: @Sendable (ModelError, Double) async -> Void = { _, _ in }) async throws -> URLSession.AsyncBytes {
        var attempt = 0
        while true {
            try checkCancelled()
            let failure: ModelError
            var retryAfter: Double?
            let session = onSpare ? spareSession : self.session
            trace?.sent(on: session)
            do {
                let (bytes, response) = try await session.bytes(for: request)
                trace?.progressed() // the server answered, whatever it said
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) { return bytes }
                var body = Data()
                for try await b in bytes {
                    body.append(b)
                    if body.count >= 64 * 1024 { break }
                }
                failure = HTTPErrorMapper.error(status: status, body: body, secrets: secrets)
                if let h = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after") {
                    retryAfter = Double(h.trimmingCharacters(in: .whitespaces))
                }
            } catch let e as ModelError {
                throw e
            } catch let e as URLError {
                failure = HTTPErrorMapper.error(e, secrets: secrets)
                if Self.suggestsDeadConnection(e) { replace(session) } // the retry goes out on a fresh connection
            } catch is CancellationError {
                throw ModelError(kind: .cancelled, message: "Cancelled")
            } catch {
                failure = ModelError(kind: .network, message: Redactor.redact("\(error)", secrets: secrets))
            }
            if failure.kind == .cancelled || Task.isCancelled { throw ModelError(kind: .cancelled, message: "Cancelled") }
            var failed = failure
            failed.retryAfter = retryAfter
            guard failure.retryable, attempt < environment.retry.maxRetries else { throw failed }
            let wait = environment.retry.delay(attempt: attempt, retryAfter: retryAfter)
            Log.providers.info("retrying after \(failure.kind.rawValue, privacy: .public), attempt \(attempt + 1, privacy: .public), wait \(wait, privacy: .public)s")
            await onRetry(failed, wait)
            do { try await environment.sleep(wait) } catch { throw ModelError(kind: .cancelled, message: "Cancelled") }
            attempt += 1
        }
    }

    /// Fire-and-forget HEAD to warm DNS, TLS and the HTTP/2 connection. Once per client:
    /// sessions that share it share the warm connection.
    func prewarm(_ url: URL) {
        guard warmed.claim() else { return }
        var r = URLRequest(url: url)
        r.httpMethod = "HEAD"
        r.timeoutInterval = 10
        let session = self.session
        Task.detached(priority: .utility) { _ = try? await session.data(for: r) }
    }

    private func checkCancelled() throws {
        if Task.isCancelled { throw ModelError(kind: .cancelled, message: "Cancelled") }
    }
}

/// The `URLSession` of one client, replaced when its connection fails.
private final class Connection: Sendable {
    private let configuration: URLSessionConfiguration
    private let session: Mutex<URLSession?>

    /// `lazily`: the `URLSession` is made on first use.
    init(configuration: URLSessionConfiguration, lazily: Bool = false) {
        self.configuration = configuration
        session = Mutex(lazily ? nil : URLSession(configuration: configuration))
    }

    var current: URLSession {
        session.withLock { s in
            if let s { return s }
            let made = URLSession(configuration: configuration)
            s = made
            return made
        }
    }

    func replace(_ failed: URLSession) {
        let old: URLSession? = session.withLock { s in
            guard let current = s, current === failed else { return nil }
            s = URLSession(configuration: configuration)
            return failed
        }
        old?.finishTasksAndInvalidate() // requests still on it finish; nothing new goes out on it
        if old != nil { Log.providers.info("replaced a stalled connection") }
    }
}

/// What one request is doing, for the session that sent it: the `URLSession` it went out
/// on, when it last made progress, and whether anything came back at all.
final class RequestTrace: Sendable {
    private let state = Mutex<(session: URLSession?, lastProgress: ContinuousClock.Instant, heard: Bool)>((nil, .now, false))
    func sent(on session: URLSession) { state.withLock { $0 = (session, .now, false) } }
    func progressed() { state.withLock { $0.lastProgress = .now; $0.heard = true } }
    /// The `URLSession` the request last went out on.
    var session: URLSession? { state.withLock { $0.session } }
    /// True once anything (the response headers, a byte) came back since the request last went out.
    var heard: Bool { state.withLock { $0.heard } }
    /// The `URLSession` of a request that has made no progress for `seconds`.
    func stalledSession(after seconds: Double) -> URLSession? {
        state.withLock { s in
            guard let session = s.session, ContinuousClock.now - s.lastProgress >= .milliseconds(Int(seconds * 1000)) else { return nil }
            return session
        }
    }
}

/// True for the first caller only.
private final class Once: Sendable {
    private let done = Mutex(false)
    func claim() -> Bool { done.withLock { d in defer { d = true }; return !d } }
}

/// The HTTP clients of one task's model sessions: one `URLSession` per provider host, so
/// the actor, planner, watcher and safety sessions on a host share one HTTP/2 connection
/// (instead of one TLS connection each) and open it once. Get one from
/// `ProviderSessionFactory.sharingConnections()`.
public final class ProviderConnections: Sendable {
    private let clients = Mutex<[String: StreamingHTTPClient]>([:])

    public init() {}

    /// The shared client for `url`'s host, made with `environment` on first use.
    func client(for url: URL?, environment: ProviderEnvironment) -> StreamingHTTPClient {
        guard let url, let key = Self.key(url) else { return StreamingHTTPClient(environment: environment) }
        return clients.withLock { c in
            if let existing = c[key] { return existing }
            let made = StreamingHTTPClient(environment: environment)
            c[key] = made
            return made
        }
    }

    /// The hosts with a shared client, as `scheme://host:port`, sorted.
    public var hosts: [String] { clients.withLock { $0.keys.sorted() } }

    static func key(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        return "\(scheme)://\(host):\(port)"
    }
}
