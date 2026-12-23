import Foundation
import SecondHandCore
import SecondHandProtocol

/// Anthropic Messages API settings.
public struct AnthropicOptions: Hashable, Sendable {
    public var baseURL: URL
    /// `anthropic-version` header.
    public var apiVersion: String
    /// `output_config.effort` (`low`, `medium`, `high`, ...). nil: the model's default.
    /// Low keeps time-to-first-command short.
    public var effort: String?
    /// `thinking.type` (for example `adaptive`, `disabled`, `between_tools`). nil: omit.
    public var thinking: String?
    /// Cache lifetime for breakpoints: nil (5 minutes) or `1h`.
    public var cacheTTL: String?
    /// Extra `anthropic-beta` values.
    public var betas: [String]

    public init(baseURL: URL = URL(string: "https://api.anthropic.com")!, apiVersion: String = "2026-10-21",
                effort: String? = "low", thinking: String? = nil, cacheTTL: String? = nil, betas: [String] = []) {
        self.baseURL = baseURL
        self.apiVersion = apiVersion
        self.effort = effort
        self.thinking = thinking
        self.cacheTTL = cacheTTL
        self.betas = betas
    }
}

/// Claude over the Messages API with streaming SSE, base64 images and prompt caching.
///
/// Caching: one breakpoint on the system prompt (the action-language spec) and one more.
/// With a text history (the default: the current picture only) it goes on the last earlier
/// reply, the end of what the next request repeats; when earlier pictures stay
/// (`maxHistoryImages` above 0) it goes on the last block of the newest user message (the
/// block before its element list, if it has one: the list is gone next turn). Either way
/// each turn reads the earlier turns from the cache. Requests are serialized with sorted
/// keys so the prefix stays byte-stable.
public final class AnthropicSession: TurnRetracting {
    public let capabilities: ProviderCapabilities
    let core: SessionCore

    public init(options: AnthropicOptions = AnthropicOptions(), capabilities: ProviderCapabilities = AnthropicSession.defaultCapabilities,
                keys: any APIKeyResolver = KeychainKeyResolver(), environment: ProviderEnvironment = ProviderEnvironment(),
                sessionOptions: SessionOptions = SessionOptions(), connections: ProviderConnections? = nil) {
        self.capabilities = capabilities
        core = SessionCore(wire: AnthropicWire(options: options, sessionOptions: sessionOptions), keys: keys,
                           environment: environment, options: sessionOptions, connections: connections)
    }

    /// The API shrinks a picture above 1568 pixels on the long side or about 1.15 megapixels
    /// (about 1,600 tokens): pictures stay within both, so the model's coordinates refer to
    /// the picture that was sent.
    public static let defaultCapabilities = ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1568, supportsPromptCaching: true,
                                                                 maxImagePixels: 1_150_000)

    public var events: AsyncStream<ModelEvent> { core.events }
    public func start(_ config: SessionConfig) async throws { try await core.start(config) }
    public func send(_ input: TurnInput) async throws { try await core.send(input) }
    public func interrupt() async { await core.interrupt() }
    public func retractTurn() async { await core.retractTurn() }
    public func close() async { await core.close() }
}

struct AnthropicWire: WireAdapter {
    let options: AnthropicOptions
    let sessionOptions: SessionOptions

    var requiresKey: Bool { true }
    var prewarmURL: URL? { options.baseURL }

    func makeRequest(_ ctx: RequestContext) throws -> URLRequest {
        var r = URLRequest(url: options.baseURL.appending(path: "v1/messages"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue("text/event-stream", forHTTPHeaderField: "accept")
        r.setValue(options.apiVersion, forHTTPHeaderField: "anthropic-version")
        if let key = ctx.key { r.setValue(key, forHTTPHeaderField: "x-api-key") }
        if !options.betas.isEmpty { r.setValue(options.betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta") }
        r.httpBody = try ctx.encode(body(ctx))
        return r
    }

    func body(_ ctx: RequestContext) -> [String: Any] {
        let space = ctx.config.coordinateSpace
        var cache: [String: Any] = ["type": "ephemeral"]
        if let ttl = options.cacheTTL { cache["ttl"] = ttl }

        var system: [String: Any] = ["type": "text", "text": ctx.config.systemPrompt]
        if ctx.promptCaching { system["cache_control"] = cache }

        var messages: [[String: Any]] = []
        let markHistoryEnd = ctx.promptCaching && ctx.stateful && ctx.cacheHistoryEnd
        for (i, h) in ctx.history.enumerated() {
            messages.append(["role": "user", "content": blocks(TurnRenderer.parts(h.input, includeImages: h.includeImages, current: false, space: space,
                                                                                  resize: ctx.imageResize))])
            var reply: [String: Any] = ["type": "text", "text": h.output]
            if markHistoryEnd, i == ctx.history.count - 1 { reply["cache_control"] = cache }
            messages.append(["role": "assistant", "content": [reply]])
        }
        let parts = TurnRenderer.parts(ctx.input, includeImages: true, space: space, resize: ctx.imageResize)
        var current = blocks(parts)
        // Never on or after the element list: the next request shows a short line instead.
        if ctx.promptCaching, ctx.stateful, !ctx.cacheHistoryEnd, let i = TurnRenderer.lastRepeatedPart(parts) { current[i]["cache_control"] = cache }
        messages.append(["role": "user", "content": current])

        var body: [String: Any] = [
            "model": ctx.config.modelID,
            "max_tokens": sessionOptions.maxOutputTokens(ctx.config),
            "stream": true,
            "system": [system],
            "messages": messages,
        ]
        if let effort = options.effort { body["output_config"] = ["effort": effort] }
        if let thinking = options.thinking { body["thinking"] = ["type": thinking] }
        return body
    }

    private func blocks(_ parts: [TurnPart]) -> [[String: Any]] {
        parts.map { p in
            switch p {
            case .text(let t), .elements(let t): ["type": "text", "text": t]
            case .image(let f):
                ["type": "image", "source": ["type": "base64", "media_type": f.encoding.mimeType, "data": f.data.base64EncodedString()]]
            }
        }
    }

    func makeDecoder() -> any WireDecoder { AnthropicDecoder() }
}

/// Decodes Messages API stream events: `message_start`, `content_block_*`,
/// `message_delta`, `message_stop`, `ping`, `error`. Unknown events are ignored.
struct AnthropicDecoder: WireDecoder {
    mutating func decode(_ e: SSEEvent) -> [WireEvent] {
        guard let obj = JSON.object(e.data) else { return [] }
        let type = (obj["type"] as? String) ?? e.event
        switch type {
        case "message_start":
            guard let usage = (obj["message"] as? [String: Any])?["usage"] as? [String: Any] else { return [] }
            return [Self.usage(usage)]
        case "content_block_start":
            // A text block may start with text already in it.
            if let block = obj["content_block"] as? [String: Any], block["type"] as? String == "text",
               let t = block["text"] as? String, !t.isEmpty { return [.text(t)] }
            return []
        case "content_block_delta":
            guard let delta = obj["delta"] as? [String: Any] else { return [] }
            switch delta["type"] as? String {
            case "text_delta": return [.text(delta["text"] as? String ?? "")]
            case "thinking_delta": return [.reasoning(delta["thinking"] as? String ?? "")]
            default: return []
            }
        case "message_delta":
            var out: [WireEvent] = []
            if let usage = obj["usage"] as? [String: Any] { out.append(Self.usage(usage)) }
            if let reason = (obj["delta"] as? [String: Any])?["stop_reason"] as? String { out.append(.stop(Self.stopReason(reason))) }
            return out
        case "message_stop":
            return [.done]
        case "error":
            let err = obj["error"] as? [String: Any] ?? [:]
            return [.error(Self.error(type: err["type"] as? String ?? "error", message: err["message"] as? String ?? "Unknown error"))]
        default:
            return []
        }
    }

    static func usage(_ u: [String: Any]) -> WireEvent {
        .usage(input: JSON.int(u["input_tokens"]), output: JSON.int(u["output_tokens"]),
               cacheRead: JSON.int(u["cache_read_input_tokens"]), cacheWrite: JSON.int(u["cache_creation_input_tokens"]))
    }

    static func stopReason(_ r: String) -> StopReason {
        switch r {
        case "max_tokens", "model_context_window_exceeded": .maxTokens
        default: .completed // end_turn, stop_sequence, tool_use, pause_turn, refusal
        }
    }

    static func error(type: String, message: String) -> ModelError {
        let text = "\(type): \(message)"
        switch type {
        case "overloaded_error": return ModelError(kind: .rateLimited, message: text, retryable: true)
        case "rate_limit_error": return ModelError(kind: .rateLimited, message: text, retryable: true)
        case "api_error", "timeout_error": return ModelError(kind: .provider, message: text, retryable: true)
        case "authentication_error", "permission_error": return ModelError(kind: .auth, message: text)
        case "invalid_request_error", "not_found_error", "request_too_large": return ModelError(kind: .invalidRequest, message: text)
        default: return ModelError(kind: .provider, message: text)
        }
    }
}
