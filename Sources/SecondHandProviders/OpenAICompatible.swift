import Foundation
import SecondHandCore
import SecondHandProtocol

/// Settings for any `/chat/completions` server: OpenRouter, Gemini's OpenAI
/// compatibility endpoint, Ollama, LM Studio, vLLM.
public struct OpenAICompatibleOptions: Hashable, Sendable {
    /// Base URL including the version path, e.g. `https://openrouter.ai/api/v1` or
    /// `http://localhost:11434/v1`. A URL that already ends in `chat/completions` is used as is.
    public var baseURL: URL
    /// Local servers often need no key.
    public var requiresKey: Bool
    /// Send `stream_options.include_usage` (token counts in the last chunk).
    public var includeUsage: Bool
    /// `image_url.detail`, or nil to omit.
    public var imageDetail: String?
    /// `reasoning_effort`, or nil to omit.
    public var reasoningEffort: String?
    /// Extra headers (for example OpenRouter's `X-Title`). Never put keys here.
    public var extraHeaders: [String: String]

    public init(baseURL: URL, requiresKey: Bool = true, includeUsage: Bool = true, imageDetail: String? = nil,
                reasoningEffort: String? = nil, extraHeaders: [String: String] = [:]) {
        self.baseURL = baseURL
        self.requiresKey = requiresKey
        self.includeUsage = includeUsage
        self.imageDetail = imageDetail
        self.reasoningEffort = reasoningEffort
        self.extraHeaders = extraHeaders
    }

    /// Gemini's OpenAI compatibility endpoint.
    public static let gemini = OpenAICompatibleOptions(baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/")!)

    /// The chat completions endpoint for `baseURL`.
    public var endpoint: URL {
        let path = baseURL.path
        if path.hasSuffix("chat/completions") || path.hasSuffix("chat/completions/") { return baseURL }
        return baseURL.appending(path: "chat/completions")
    }
}

/// Any OpenAI-compatible `/chat/completions` server with `stream: true` and images as
/// `image_url` data URIs. Caching is whatever the server does with a byte-stable prefix.
public final class OpenAICompatibleSession: TurnRetracting {
    public let capabilities: ProviderCapabilities
    let core: SessionCore

    public init(options: OpenAICompatibleOptions, capabilities: ProviderCapabilities = OpenAICompatibleSession.defaultCapabilities,
                keys: any APIKeyResolver = KeychainKeyResolver(), environment: ProviderEnvironment = ProviderEnvironment(),
                sessionOptions: SessionOptions = SessionOptions(), connections: ProviderConnections? = nil) {
        self.capabilities = capabilities
        core = SessionCore(wire: OpenAICompatibleWire(options: options, sessionOptions: sessionOptions), keys: keys,
                           environment: environment, options: sessionOptions, connections: connections)
    }

    public static let defaultCapabilities = ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1280, supportsPromptCaching: false)

    public var events: AsyncStream<ModelEvent> { core.events }
    public func start(_ config: SessionConfig) async throws { try await core.start(config) }
    public func send(_ input: TurnInput) async throws { try await core.send(input) }
    public func interrupt() async { await core.interrupt() }
    public func retractTurn() async { await core.retractTurn() }
    public func close() async { await core.close() }
}

struct OpenAICompatibleWire: WireAdapter {
    let options: OpenAICompatibleOptions
    let sessionOptions: SessionOptions

    var requiresKey: Bool { options.requiresKey }
    var prewarmURL: URL? { options.baseURL }

    func makeRequest(_ ctx: RequestContext) throws -> URLRequest {
        var r = URLRequest(url: options.endpoint)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("text/event-stream", forHTTPHeaderField: "accept")
        for (k, v) in options.extraHeaders.sorted(by: { $0.key < $1.key }) { r.setValue(v, forHTTPHeaderField: k) }
        if let key = ctx.key { r.setValue("Bearer \(key)", forHTTPHeaderField: "authorization") }
        r.httpBody = try ctx.encode(body(ctx))
        return r
    }

    func body(_ ctx: RequestContext) -> [String: Any] {
        let space = ctx.config.coordinateSpace
        var messages: [[String: Any]] = [["role": "system", "content": ctx.config.systemPrompt]]
        for h in ctx.history {
            messages.append(["role": "user", "content": content(TurnRenderer.parts(h.input, includeImages: h.includeImages, current: false, space: space,
                                                                                   resize: ctx.imageResize))])
            messages.append(["role": "assistant", "content": h.output])
        }
        var current = TurnRenderer.parts(ctx.input, includeImages: true, space: space, resize: ctx.imageResize)
        if let r = ctx.turnReminder { current.append(.text(r)) }
        messages.append(["role": "user", "content": content(current)])
        var body: [String: Any] = [
            "model": ctx.config.modelID,
            "stream": true,
            "messages": messages,
            "max_tokens": sessionOptions.maxOutputTokens(ctx.config),
        ]
        if options.includeUsage { body["stream_options"] = ["include_usage": true] }
        if let e = options.reasoningEffort { body["reasoning_effort"] = e }
        return body
    }

    private func content(_ parts: [TurnPart]) -> [[String: Any]] {
        parts.map { p in
            switch p {
            case .text(let t), .elements(let t): return ["type": "text", "text": t]
            case .image(let f):
                var url: [String: Any] = ["url": TurnRenderer.dataURI(f)]
                if let d = options.imageDetail { url["detail"] = d }
                return ["type": "image_url", "image_url": url]
            }
        }
    }

    func makeDecoder() -> any WireDecoder { ChatCompletionsDecoder() }
}

/// Decodes `chat.completion.chunk` events. `data: [DONE]` ends the stream; a chunk
/// with an `error` object fails the turn; lines that are not JSON are skipped.
struct ChatCompletionsDecoder: WireDecoder {
    private(set) var malformed = 0

    mutating func decode(_ e: SSEEvent) -> [WireEvent] {
        let data = e.data.trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" { return [.done] }
        guard let obj = JSON.object(data) else {
            malformed += 1
            return []
        }
        if let err = obj["error"] {
            let dict = err as? [String: Any] ?? [:]
            let code = (dict["code"].map { "\($0)" }) ?? (dict["type"] as? String)
            let message = (dict["message"] as? String) ?? (err as? String) ?? "Unknown error"
            return [.error(Self.error(code: code, message: message))]
        }
        var out: [WireEvent] = []
        if let choice = (obj["choices"] as? [[String: Any]])?.first {
            if let delta = choice["delta"] as? [String: Any] {
                if let r = (delta["reasoning"] as? String) ?? (delta["reasoning_content"] as? String), !r.isEmpty { out.append(.reasoning(r)) }
                if let t = delta["content"] as? String, !t.isEmpty { out.append(.text(t)) }
            }
            if let reason = choice["finish_reason"] as? String {
                out.append(.stop(reason == "length" ? .maxTokens : .completed))
            }
        }
        if let u = obj["usage"] as? [String: Any] {
            let details = u["prompt_tokens_details"] as? [String: Any]
            out.append(.usage(input: JSON.int(u["prompt_tokens"]), output: JSON.int(u["completion_tokens"]),
                              cacheRead: JSON.int(details?["cached_tokens"]), cacheWrite: JSON.int(details?["cache_write_tokens"])))
        }
        return out
    }

    static func error(code: String?, message: String) -> ModelError {
        let c = code ?? ""
        let text = c.isEmpty ? message : "\(c): \(message)"
        switch c {
        case "429", "rate_limit_exceeded": return ModelError(kind: .rateLimited, message: text, retryable: true)
        case "401", "403": return ModelError(kind: .auth, message: text)
        case "400", "404", "413", "422": return ModelError(kind: .invalidRequest, message: text)
        case "500", "502", "503", "504", "529": return ModelError(kind: .provider, message: text, retryable: true)
        default: return ModelError(kind: .provider, message: text)
        }
    }
}
