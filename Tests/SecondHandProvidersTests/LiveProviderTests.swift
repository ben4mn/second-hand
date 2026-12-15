import CoreGraphics
import Foundation
import ImageIO
import SecondHandCore
import SecondHandProtocol
import Testing
import UniformTypeIdentifiers
@testable import SecondHandProviders

// Live smoke tests: one tiny real call per provider. They run only when the
// matching environment variable is set and are skipped (with a message) otherwise.
// Keys come from the environment of the test run only; nothing is stored.
//
//   ANTHROPIC_API_KEY            Anthropic Messages API
//   OPENAI_API_KEY               OpenAI Responses API
//   GEMINI_API_KEY               Gemini through its OpenAI-compatible endpoint
//   SH_OPENAI_COMPAT_BASE_URL    any OpenAI-compatible server (with SH_OPENAI_COMPAT_MODEL,
//                                optional SH_OPENAI_COMPAT_API_KEY)
//   SH_LIVE_ANTHROPIC_MODEL / SH_LIVE_OPENAI_MODEL / SH_LIVE_GEMINI_MODEL override the model.

private let env = ProcessInfo.processInfo.environment

private func has(_ name: String) -> Bool { !(env[name] ?? "").isEmpty }

/// A 640x400 PNG: light window, dark title text area, and one blue "OK" button at
/// (440...560, 300...350).
func syntheticButtonPNG() throws -> Data {
    let w = 640, h = 400
    let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.96, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    // Title bar (CG origin is bottom-left).
    ctx.setFillColor(CGColor(red: 0.85, green: 0.85, blue: 0.87, alpha: 1))
    ctx.fill(CGRect(x: 0, y: h - 40, width: w, height: 40))
    // Button.
    ctx.setFillColor(CGColor(red: 0.1, green: 0.45, blue: 0.95, alpha: 1))
    let button = CGRect(x: 440, y: h - 350, width: 120, height: 50)
    ctx.addPath(CGPath(roundedRect: button, cornerWidth: 10, cornerHeight: 10, transform: nil))
    ctx.fillPath()
    // "OK" drawn as strokes so no font is needed.
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.setLineWidth(5)
    ctx.strokeEllipse(in: CGRect(x: 470, y: h - 340, width: 26, height: 30))
    ctx.move(to: CGPoint(x: 512, y: h - 340)); ctx.addLine(to: CGPoint(x: 512, y: h - 310))
    ctx.move(to: CGPoint(x: 530, y: h - 310)); ctx.addLine(to: CGPoint(x: 514, y: h - 326)); ctx.addLine(to: CGPoint(x: 532, y: h - 340))
    ctx.strokePath()
    let image = try #require(ctx.makeImage())
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, image, nil)
    #expect(CGImageDestinationFinalize(dest))
    return data as Data
}

@Test func syntheticImageIsAPNG() throws {
    let png = try syntheticButtonPNG()
    #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    let src = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(image.width == 640 && image.height == 400)
}

/// Sends the button picture and asks for a click; returns the parsed commands.
/// Sends the button picture and asks for a click; returns the parsed commands and
/// the measured time to first token and to the first complete input command.
private func liveCall(_ session: any ModelSession, model: String, account: String, space: CoordinateSpace = .pixels,
                      startSession: Bool = true) async throws -> (commands: [ParsedCommand], firstTokenMs: Double?, firstCommandMs: Double?) {
    let png = try syntheticButtonPNG()
    let frame = SentFrame(encoded: EncodedFrame(frameID: FrameID(1), encoding: .png, pixelSize: CGSize(width: 640, height: 400), data: png, encodedAt: .now()),
                          info: FrameInfo(id: FrameID(1), capturedAt: .now(),
                                          geometry: DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 640, height: 400), scale: 1),
                                          pictureSize: CGSize(width: 640, height: 400), changeScore: 0))
    if startSession {
        let system = try ActionLanguagePrompt.render(coordinateSpace: space)
        try await session.start(SessionConfig(systemPrompt: system, modelID: model, apiKey: APIKeyReference(keychainAccount: account), role: .actor,
                                              coordinateSpace: space))
    }
    var parser = ActionStreamParser()
    parser.bind(frame: FrameID(1))
    var commands: [ParsedCommand] = []
    var text = ""
    var firstToken: MonotonicInstant?, firstCommand: MonotonicInstant?
    var usage: TokenUsage?
    var iterator = session.events.makeAsyncIterator()
    let sent = MonotonicInstant.now()
    try await session.send(TurnInput(userText: "Click the blue OK button, then write done.", frames: [frame]))
    reading: while let e = await iterator.next() {
        switch e {
        case .actionText(let t):
            if firstToken == nil { firstToken = .now() }
            text += t
            let parsed = parser.feed(t)
            if firstCommand == nil, parsed.contains(where: { $0.command.isInput }) { firstCommand = .now() }
            commands += parsed
        case .textDelta:
            if firstToken == nil { firstToken = .now() }
        case .error(let err):
            Issue.record("provider error: \(err.message)")
        case .turnFinished(let u, _):
            usage = u
            break reading
        default:
            break
        }
    }
    let rest = parser.finish()
    if firstCommand == nil, rest.contains(where: { $0.command.isInput }) { firstCommand = .now() }
    commands += rest
    let ft = firstToken.map { $0.seconds(since: sent) * 1000 }
    let fc = firstCommand.map { $0.seconds(since: sent) * 1000 }
    print("live \(model): first token \(ft.map { String(format: "%.0f", $0) } ?? "-") ms, first command \(fc.map { String(format: "%.0f", $0) } ?? "-") ms, "
          + "text \(text.debugDescription), usage \(String(describing: usage))")
    return (commands, ft, fc)
}

private func expectUsable(_ commands: [ParsedCommand]) {
    #expect(!commands.isEmpty, "at least one valid command")
    let clicks = commands.compactMap { if case .click(let p, _, _) = $0.command { p } else { nil } }
    if let p = clicks.first { print("live click at \(p)") }
}

@Test(.enabled(if: has("ANTHROPIC_API_KEY"), "set ANTHROPIC_API_KEY to run the live Anthropic test"), .timeLimit(.minutes(3)))
func liveAnthropic() async throws {
    // SH_LIVE_ANTHROPIC_MODELS: comma-separated; SH_LIVE_RUNS: calls per model.
    let models = (env["SH_LIVE_ANTHROPIC_MODELS"] ?? env["SH_LIVE_ANTHROPIC_MODEL"] ?? "claude-haiku-5-5").split(separator: ",").map(String.init)
    let runs = max(1, Int(env["SH_LIVE_RUNS"] ?? "1") ?? 1)
    for model in models {
        var ft: [Double] = [], fc: [Double] = []
        for _ in 0..<runs {
            // A fresh session per run: no history, so every run is the same first turn
            // (the system prompt is cached after the first run).
            let s = AnthropicSession(keys: StaticKeyResolver(["apikey.anthropic": env["ANTHROPIC_API_KEY"]!]))
            let r = try await liveCall(s, model: model, account: "apikey.anthropic")
            await s.close()
            expectUsable(r.commands)
            if let x = r.firstTokenMs { ft.append(x) }
            if let x = r.firstCommandMs { fc.append(x) }
        }
        func p50(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.0f", v.sorted()[(v.count - 1) / 2]) }
        print("live summary \(model): n=\(runs) first token p50 \(p50(ft)) ms \(ft.map { Int($0) }), first command p50 \(p50(fc)) ms \(fc.map { Int($0) })")
    }
}

@Test(.enabled(if: has("OPENAI_API_KEY"), "set OPENAI_API_KEY to run the live OpenAI test"), .timeLimit(.minutes(1)))
func liveOpenAI() async throws {
    let model = env["SH_LIVE_OPENAI_MODEL"] ?? "gpt-6-luna"
    let s = OpenAIResponsesSession(keys: StaticKeyResolver(["apikey.openAI": env["OPENAI_API_KEY"]!]))
    expectUsable(try await liveCall(s, model: model, account: "apikey.openAI").commands)
}

@Test(.enabled(if: has("GEMINI_API_KEY"), "set GEMINI_API_KEY to run the live Gemini test"), .timeLimit(.minutes(1)))
func liveGemini() async throws {
    let model = env["SH_LIVE_GEMINI_MODEL"] ?? "gemini-3.5-flash-lite"
    let s = OpenAICompatibleSession(options: .gemini, capabilities: ProviderSessionFactory.defaultCapabilities(.gemini),
                                    keys: StaticKeyResolver(["apikey.gemini": env["GEMINI_API_KEY"]!]))
    expectUsable(try await liveCall(s, model: model, account: "apikey.gemini", space: .norm1000).commands)
}

@Test(.enabled(if: has("SH_OPENAI_COMPAT_BASE_URL") && has("SH_OPENAI_COMPAT_MODEL"),
               "set SH_OPENAI_COMPAT_BASE_URL and SH_OPENAI_COMPAT_MODEL to run the live OpenAI-compatible test"), .timeLimit(.minutes(2)))
func liveOpenAICompatible() async throws {
    let base = try #require(URL(string: env["SH_OPENAI_COMPAT_BASE_URL"]!))
    let key = env["SH_OPENAI_COMPAT_API_KEY"] ?? ""
    let s = OpenAICompatibleSession(options: OpenAICompatibleOptions(baseURL: base, requiresKey: !key.isEmpty),
                                    keys: StaticKeyResolver(key.isEmpty ? [:] : ["apikey.openAICompatible": key]))
    expectUsable(try await liveCall(s, model: env["SH_OPENAI_COMPAT_MODEL"]!, account: "apikey.openAICompatible").commands)
}
