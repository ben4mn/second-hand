import Foundation
import SecondHandCore
import SecondHandProtocol

/// OpenAI Responses API settings.
public struct OpenAIResponsesOptions: Hashable, Sendable {
    /// Includes the version, e.g. `https://api.openai.com/v1`.
    public var baseURL: URL
    /// `reasoning.effort`. nil: omit (model default).
    public var reasoningEffort: String?
    /// `detail` for images: `high`, `low`, `auto`, or nil to omit.
    public var imageDetail: String?
    /// Add explicit `prompt_cache_breakpoint`s (system block and newest user block) and
    /// `prompt_cache_options.mode = explicit`. Off: automatic prefix caching, helped by a
    /// stable `prompt_cache_key` and a byte-stable prefix.
    public var explicitCacheBreakpoints: Bool
    /// Overrides the derived `prompt_cache_key`.
    public var promptCacheKey: String?

    public init(baseURL: URL = URL(string: "https://api.openai.com/v1")!, reasoningEffort: String? = nil, imageDetail: String? = "high",
                explicitCacheBreakpoints: Bool = false, promptCacheKey: String? = nil) {
        self.baseURL = baseURL
        self.reasoningEffort = reasoningEffort
        self.imageDetail = imageDetail
        self.explicitCacheBreakpoints = explicitCacheBreakpoints
        self.promptCacheKey = promptCacheKey
    }
}

/// OpenAI models over the Responses API with streaming, image input and prompt caching.
/// Requests are sent with `store: false`; history travels with every request.
public final class OpenAIResponsesSession: TurnRetracting {
    public let capabilities: ProviderCapabilities
    let core: SessionCore

    public init(options: OpenAIResponsesOptions = OpenAIResponsesOptions(), capabilities: ProviderCapabilities = OpenAIResponsesSession.defaultCapabilities,
                keys: any APIKeyResolver = KeychainKeyResolver(), environment: ProviderEnvironment = ProviderEnvironment(),
                sessionOptions: SessionOptions = SessionOptions(), connections: ProviderConnections? = nil) {
        self.capabilities = capabilities
        core = SessionCore(wire: OpenAIResponsesWire(options: options, sessionOptions: sessionOptions), keys: keys,
                           environment: environment, options: sessionOptions, connections: connections)
    }

    public static let defaultCapabilities = ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1280, supportsPromptCaching: true)

    public var events: AsyncStream<ModelEvent> { core.events }
    public func start(_ config: SessionConfig) async throws { try await core.start(config) }
    public func send(_ input: TurnInput) async throws { try await core.send(input) }
    public func interrupt() async { await core.interrupt() }
    public func retractTurn() async { await core.retractTurn() }
    public func close() async { await core.close() }
}

struct OpenAIResponsesWire: WireAdapter {
    let options: OpenAIResponsesOptions
    let sessionOptions: SessionOptions

    var requiresKey: Bool { true }
    var prewarmURL: URL? { options.baseURL }

    func makeRequest(_ ctx: RequestContext) throws -> URLRequest {
        var r = URLRequest(url: options.baseURL.appending(path: "responses"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("text/event-stream", forHTTPHeaderField: "accept")
        if let key = ctx.key { r.setValue("Bearer \(key)", forHTTPHeaderField: "authorization") }
        r.httpBody = try ctx.encode(body(ctx))
        return r
    }

    func body(_ ctx: RequestContext) -> [String: Any] {
        let space = ctx.config.coordinateSpace
        let explicit = ctx.promptCaching && options.explicitCacheBreakpoints
        let breakpoint: [String: Any] = ["mode": "explicit"]

        var system: [String: Any] = ["type": "input_text", "text": ctx.config.systemPrompt]
        if explicit { system["prompt_cache_breakpoint"] = breakpoint }
        var input: [[String: Any]] = [["role": "developer", "content": [system]]]
        // A text history marks its newest earlier user turn (replies are plain strings here);
        // with earlier pictures kept, the newest turn is marked.
        let markHistoryEnd = explicit && ctx.stateful && ctx.cacheHistoryEnd
        for (i, h) in ctx.history.enumerated() {
            var user = content(TurnRenderer.parts(h.input, includeImages: h.includeImages, current: false, space: space, resize: ctx.imageResize))
            if markHistoryEnd, i == ctx.history.count - 1, !user.isEmpty { user[user.count - 1]["prompt_cache_breakpoint"] = breakpoint }
            input.append(["role": "user", "content": user])
            input.append(["role": "assistant", "content": h.output])
        }
        let parts = TurnRenderer.parts(ctx.input, includeImages: true, space: space, resize: ctx.imageResize)
        var current = content(parts)
        // Never on or after the element list: the next request shows a short line instead.
        if explicit, ctx.stateful, !ctx.cacheHistoryEnd, let i = TurnRenderer.lastRepeatedPart(parts) { current[i]["prompt_cache_breakpoint"] = breakpoint }
        input.append(["role": "user", "content": current])

        var body: [String: Any] = [
            "model": ctx.config.modelID,
            "stream": true,
            "store": false,
            "input": input,
            "max_output_tokens": sessionOptions.maxOutputTokens(ctx.config),
        ]
        if ctx.promptCaching {
            body["prompt_cache_key"] = options.promptCacheKey ?? "secondhand-\(ctx.config.role.rawValue)-\(stableHash(ctx.config.systemPrompt))"
            if explicit { body["prompt_cache_options"] = ["mode": "explicit"] }
        }
        if let e = options.reasoningEffort { body["reasoning"] = ["effort": e] }
        return body
    }

    private func content(_ parts: [TurnPart]) -> [[String: Any]] {
        parts.map { p in
            switch p {
            case .text(let t), .elements(let t): return ["type": "input_text", "text": t]
            case .image(let f):
                var item: [String: Any] = ["type": "input_image", "image_url": TurnRenderer.dataURI(f)]
                if let d = options.imageDetail { item["detail"] = d }
                return item
            }
        }
    }

    func makeDecoder() -> any WireDecoder { OpenAIResponsesDecoder() }
}

/// Decodes Responses API stream events. Text comes from `response.output_text.delta`;
/// the turn ends with `response.completed`, `response.incomplete` or `response.failed`.
struct OpenAIResponsesDecoder: WireDecoder {
    mutating func decode(_ e: SSEEvent) -> [WireEvent] {
        guard let obj = JSON.object(e.data) else { return [] }
        let type = (obj["type"] as? String) ?? e.event
        switch type {
        case "response.output_text.delta":
            return [.text(obj["delta"] as? String ?? "")]
        case "response.reasoning_summary_text.delta", "response.refusal.delta":
            return [.reasoning(obj["delta"] as? String ?? "")]
        case "response.completed":
            return Self.usage(obj) + [.stop(.completed), .done]
        case "response.incomplete":
            let reason = ((obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String
            return Self.usage(obj) + [.stop(reason == "max_output_tokens" ? .maxTokens : .completed), .done]
        case "response.failed":
            let err = (obj["response"] as? [String: Any])?["error"] as? [String: Any] ?? [:]
            return [.error(Self.error(code: err["code"] as? String, message: err["message"] as? String))]
        case "error":
            let err = obj["error"] as? [String: Any] ?? obj
            return [.error(Self.error(code: (err["code"] as? String) ?? (err["type"] as? String), message: err["message"] as? String))]
        default:
            return []
        }
    }

    static func usage(_ obj: [String: Any]) -> [WireEvent] {
        guard let u = (obj["response"] as? [String: Any])?["usage"] as? [String: Any] else { return [] }
        let details = u["input_tokens_details"] as? [String: Any]
        return [.usage(input: JSON.int(u["input_tokens"]), output: JSON.int(u["output_tokens"]),
                       cacheRead: JSON.int(details?["cached_tokens"]), cacheWrite: JSON.int(details?["cache_write_tokens"]))]
    }

    static func error(code: String?, message: String?) -> ModelError {
        let c = code ?? "error"
        let text = "\(c): \(message ?? "Unknown error")"
        if c.contains("rate_limit") || c.contains("quota") { return ModelError(kind: .rateLimited, message: text, retryable: !c.contains("quota")) }
        if c.contains("server") || c.contains("overloaded") || c.contains("timeout") { return ModelError(kind: .provider, message: text, retryable: true) }
        if c.contains("invalid") || c.contains("not_found") || c.contains("unsupported") { return ModelError(kind: .invalidRequest, message: text) }
        if c.contains("auth") || c.contains("api_key") || c.contains("permission") { return ModelError(kind: .auth, message: text) }
        return ModelError(kind: .provider, message: text)
    }
}
