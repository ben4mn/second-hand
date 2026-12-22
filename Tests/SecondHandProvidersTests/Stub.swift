import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
import Synchronization
@testable import SecondHandProviders

/// One scripted HTTP response.
struct StubResponse: Sendable {
    var status = 200
    var headers: [String: String] = ["content-type": "text/event-stream"]
    var chunks: [Data] = []
    /// Real-time pause between chunks.
    var chunkDelay: TimeInterval = 0
    /// Real-time pause after the first chunk (to test cancelling mid-stream).
    var holdAfterFirst: TimeInterval = 0
    var error: URLError?
    /// The request is recorded at once, but nothing (not even the headers) comes back until
    /// the test opens the gate: a server that has not answered yet.
    var gate: StubGate?

    static func sse(_ text: String, chunkSize: Int = 64, delay: TimeInterval = 0) -> StubResponse {
        StubResponse(chunks: Data(text.utf8).chunked(chunkSize), chunkDelay: delay)
    }

    /// This response, held back until `gate` opens.
    func gated(_ gate: StubGate) -> StubResponse {
        var r = self
        r.gate = gate
        return r
    }

    static func status(_ code: Int, body: String = "", headers: [String: String] = ["content-type": "application/json"]) -> StubResponse {
        StubResponse(status: code, headers: headers, chunks: body.isEmpty ? [] : [Data(body.utf8)])
    }
}

/// A request the stub saw.
struct SeenRequest: Sendable {
    var url: URL
    var method: String
    var headers: [String: String]
    var body: Data

    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    func header(_ name: String) -> String? { headers.first { $0.key.lowercased() == name.lowercased() }?.value }
}

/// Scripted responses for one host. Each test uses its own random host, so tests
/// can run in parallel against the one `StubURLProtocol` class.
final class StubHost: Sendable {
    let host: String
    private let state = Mutex<(responses: [StubResponse], requests: [SeenRequest], heads: Int, stops: Int)>(([], [], 0, 0))

    /// `local`: a `.local` name, which counts as a server on the local network.
    init(_ responses: [StubResponse] = [], local: Bool = false) {
        host = "stub-\(UUID().uuidString.lowercased())" + (local ? ".local" : ".test")
        state.withLock { $0.responses = responses }
        StubURLProtocol.register(self)
    }

    var baseURL: URL { URL(string: "https://\(host)")! }
    func url(_ path: String) -> URL { baseURL.appending(path: path) }

    func enqueue(_ r: StubResponse) { state.withLock { $0.responses.append(r) } }
    var requests: [SeenRequest] { state.withLock { $0.requests } }
    var headCount: Int { state.withLock { $0.heads } }
    var stopCount: Int { state.withLock { $0.stops } }

    func take(_ request: SeenRequest) -> StubResponse? {
        state.withLock { s in
            if request.method == "HEAD" { s.heads += 1; return StubResponse(status: 200, headers: [:]) }
            s.requests.append(request)
            return s.responses.isEmpty ? nil : s.responses.removeFirst()
        }
    }

    func stopped() { state.withLock { $0.stops += 1 } }

    /// An environment whose sessions talk to the stub, with recorded (instant) backoff. The
    /// hedge timer runs on `hedges`, which only fires when the test says so: a test that
    /// does not touch it never sees a copy of a request.
    func environment(retry: RetryPolicy = RetryPolicy(maxRetries: 3, baseDelay: 0.5, maxDelay: 8, jitter: 0), sleeps: SleepLog = SleepLog(),
                     hedges: HedgeClock = HedgeClock()) -> ProviderEnvironment {
        let c = ProviderEnvironment.defaultConfiguration()
        c.protocolClasses = [StubURLProtocol.self]
        c.timeoutIntervalForRequest = 20 // a stuck stub fails the test instead of hanging the suite
        return ProviderEnvironment(configuration: c, retry: retry, prewarm: false, sleep: { sleeps.add($0) },
                                   hedgeSleep: { try await hedges.sleep($0) })
    }
}

final class SleepLog: Sendable {
    private let values = Mutex<[Double]>([])
    func add(_ v: Double) { values.withLock { $0.append(v) } }
    var all: [Double] { values.withLock { $0 } }
}

/// Opens once; a gated stub response waits for it.
final class StubGate: Sendable {
    private let state = Mutex(false)
    init() {}
    func open() { state.withLock { $0 = true } }
    var isOpen: Bool { state.withLock { $0 } }
}

/// The hedge timer under the test's control: every sleep parks until `fire()` ends it (oldest
/// first) or its task is cancelled. Nothing waits for real time.
final class HedgeClock: Sendable {
    private struct Sleeper {
        let id: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let state = Mutex<(next: Int, sleepers: [Sleeper], requested: [Double], cancelled: Set<Int>)>((0, [], [], []))

    init() {}

    func sleep(_ seconds: Double) async throws {
        let id = state.withLock { s in
            s.next += 1
            s.requested.append(seconds)
            return s.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                let early = state.withLock { s in
                    if s.cancelled.contains(id) { return true }
                    s.sleepers.append(Sleeper(id: id, continuation: c))
                    return false
                }
                if early { c.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let parked = state.withLock { s -> Sleeper? in
                if let i = s.sleepers.firstIndex(where: { $0.id == id }) { return s.sleepers.remove(at: i) }
                s.cancelled.insert(id)
                return nil
            }
            parked?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Ends the oldest pending sleep, as if its time had come. False if none was pending.
    @discardableResult
    func fire() -> Bool {
        let s = state.withLock { $0.sleepers.isEmpty ? nil : $0.sleepers.removeFirst() }
        s?.continuation.resume()
        return s != nil
    }

    /// Sleeps waiting now.
    var pending: Int { state.withLock { $0.sleepers.count } }
    /// Every sleep asked for, in seconds, in order.
    var requested: [Double] { state.withLock { $0.requested } }
}

/// Waits (in 5 ms steps, at most about 5 s) until `condition` holds; returns whether it did.
@discardableResult
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let hosts = Mutex<[String: StubHost]>([:])
    private let stopped = Mutex(false)
    /// Only touched on the loading thread (startLoading, the timer, stopLoading).
    private var timer: Timer?

    static func register(_ h: StubHost) { hosts.withLock { $0[h.host] = h } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, let stub = Self.hosts.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var headers: [String: String] = [:]
        for (k, v) in request.allHTTPHeaderFields ?? [:] { headers[k] = v }
        let seen = SeenRequest(url: url, method: request.httpMethod ?? "GET", headers: headers, body: Self.body(of: request))
        guard let r = stub.take(seen) else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        // Held back: check the gate from a timer on this thread's run loop (callbacks must
        // come from this thread), until it opens or the request is cancelled.
        if let gate = r.gate, !gate.isOpen {
            let timer = Timer(timeInterval: 0.002, repeats: true) { [weak self] t in
                guard let self, !self.stopped.withLock({ $0 }) else { t.invalidate(); return }
                guard gate.isOpen else { return }
                t.invalidate()
                self.respond(r, url: url)
            }
            RunLoop.current.add(timer, forMode: .common)
            self.timer = timer
            return
        }
        respond(r, url: url)
    }

    private func respond(_ r: StubResponse, url: URL) {
        if let e = r.error {
            client?.urlProtocol(self, didFailWithError: e)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: r.status, httpVersion: "HTTP/2", headerFields: r.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Callbacks go to the client from the thread that called startLoading, which
        // is what URLProtocol expects (older macOS stalls when they come from another
        // thread). Without pauses everything is delivered right here.
        guard r.chunkDelay > 0 || r.holdAfterFirst > 0 else {
            for chunk in r.chunks { client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        // With pauses: the first chunk now, the rest from a timer on this thread's run
        // loop. A held stream only ends when the test cancels it (or the request times out).
        if let first = r.chunks.first { client?.urlProtocol(self, didLoad: first) }
        let rest = Array(r.chunks.dropFirst())
        var index = 0
        let interval = max(0.001, r.chunkDelay)
        let start = Date().addingTimeInterval(r.holdAfterFirst + r.chunkDelay)
        let timer = Timer(fire: start, interval: interval, repeats: true) { [weak self] t in
            guard let self, !self.stopped.withLock({ $0 }) else { t.invalidate(); return }
            if index < rest.count {
                self.client?.urlProtocol(self, didLoad: rest[index])
                index += 1
            } else {
                t.invalidate()
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
        RunLoop.current.add(timer, forMode: .common)
        self.timer = timer
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
        timer?.invalidate()
        timer = nil
        if let host = request.url?.host { Self.hosts.withLock { $0[host] }?.stopped() }
    }

    private static func body(of request: URLRequest) -> Data {
        if let b = request.httpBody { return b }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}

extension Data {
    func chunked(_ size: Int) -> [Data] {
        stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)] }
    }
}

// MARK: - Session helpers

let testKey = "sk-ant-test-SECRET-0123456789abcdef"
let keys = StaticKeyResolver(["apikey.anthropic": testKey, "apikey.openAI": testKey, "apikey.gemini": testKey, "apikey.openAICompatible": testKey])

func fixture(_ name: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "sse", subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

func fixtureBytes(_ name: String) throws -> [UInt8] { Array(try fixture(name).utf8) }

func sentFrame(_ id: UInt64 = 12, size: CGSize = CGSize(width: 640, height: 400), data: Data = Data([0x89, 0x50, 0x4E, 0x47])) -> SentFrame {
    let geometry = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
    let info = FrameInfo(id: FrameID(id), capturedAt: .now(), geometry: geometry, pictureSize: CGSize(width: 2880, height: 1800), changeScore: 0)
    return SentFrame(encoded: EncodedFrame(frameID: FrameID(id), encoding: .png, pixelSize: size, data: data, encodedAt: .now()), info: info)
}

func config(_ model: String = "test-model", role: ModelRole = .actor, account: String = "apikey.anthropic", space: CoordinateSpace = .pixels) -> SessionConfig {
    SessionConfig(systemPrompt: "SYSTEM PROMPT", modelID: model, apiKey: APIKeyReference(keychainAccount: account), role: role, coordinateSpace: space)
}

/// Reads events until the turn ends.
struct EventReader {
    var iterator: AsyncStream<ModelEvent>.AsyncIterator

    init(_ session: any ModelSession) { iterator = session.events.makeAsyncIterator() }

    mutating func turn() async -> [ModelEvent] {
        var out: [ModelEvent] = []
        while let e = await iterator.next() {
            out.append(e)
            if case .turnFinished = e { return out }
        }
        return out
    }

    mutating func next() async -> ModelEvent? { await iterator.next() }
}

extension [ModelEvent] {
    var actionText: String { compactMap { if case .actionText(let t) = $0 { t } else { nil } }.joined() }
    var thoughts: String { compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined() }
    var errors: [ModelError] { compactMap { if case .error(let e) = $0 { e } else { nil } } }
    var finish: (TokenUsage, StopReason)? {
        for e in self { if case .turnFinished(let u, let r) = e { return (u, r) } }
        return nil
    }
}
