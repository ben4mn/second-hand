import CoreGraphics
import CoreText
import Foundation
import ImageIO
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import UniformTypeIdentifiers

/// Readiness probes drawn offscreen: a plain window with labeled buttons, one target
/// per probe. Nothing touches the real screen, so the check is safe to run any time.
public struct SyntheticProbeSource: ReadinessProbeSource {
    /// Logical screen size in points (and picture size before downscaling).
    public static let screen = CGSize(width: 1280, height: 800)
    public static let labels = ["Save", "Cancel", "Open", "Share", "Delete", "Print", "Export", "Help", "Settings", "Next", "Back", "Done"]

    public var count: Int
    public var maxLongSide: Int
    public var seed: UInt64

    public init(count: Int = 10, maxLongSide: Int = 1280, seed: UInt64 = 7) {
        self.count = count
        self.maxLongSide = maxLongSide
        self.seed = seed
    }

    public func probes() async throws -> [ReadinessProbe] {
        var rng = SplitMix(seed: seed)
        var out: [ReadinessProbe] = []
        for i in 0..<count {
            let layout = Self.layout(rng: &rng)
            let target = layout[Int(rng.next() % UInt64(layout.count))]
            let frame = try Self.render(layout, id: FrameID(UInt64(i + 1)), maxLongSide: maxLongSide)
            out.append(.rect(frame, instruction: "Click the \"\(target.label)\" button. Write only the click command.", target: target.rect))
        }
        return out
    }

    public struct Button: Hashable, Sendable {
        public var label: String
        /// Global screen points, top-left origin.
        public var rect: CGRect
    }

    /// Six buttons in a 3x2 grid inside a window, with jittered positions.
    static func layout(rng: inout SplitMix) -> [Button] {
        var labels = Self.labels
        for i in stride(from: labels.count - 1, to: 0, by: -1) {
            labels.swapAt(i, Int(rng.next() % UInt64(i + 1)))
        }
        let window = CGRect(x: 160 + Double(rng.next() % 120), y: 120 + Double(rng.next() % 80), width: 900, height: 520)
        var out: [Button] = []
        for r in 0..<2 {
            for c in 0..<3 {
                let w = 120 + Double(rng.next() % 60)
                let x = window.minX + 60 + Double(c) * 280 + Double(rng.next() % 60)
                let y = window.minY + 120 + Double(r) * 200 + Double(rng.next() % 60)
                out.append(Button(label: labels[r * 3 + c], rect: CGRect(x: x, y: y, width: w, height: 36)))
            }
        }
        return out
    }

    static func render(_ buttons: [Button], id: FrameID, maxLongSide: Int) throws -> SentFrame {
        let size = screen
        let scale = min(1, Double(maxLongSide) / max(size.width, size.height))
        let pw = Int((size.width * scale).rounded()), ph = Int((size.height * scale).rounded())
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw RuntimeError("Could not draw the check picture") }
        ctx.scaleBy(x: scale, y: scale)
        // Flip to top-left origin so rects match screen points.
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)

        ctx.setFillColor(CGColor(red: 0.36, green: 0.45, blue: 0.62, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        let window = buttons.reduce(CGRect.null) { $0.union($1.rect) }.insetBy(dx: -60, dy: -90)
        ctx.setFillColor(CGColor(gray: 0.97, alpha: 1))
        ctx.addPath(CGPath(roundedRect: window, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(CGColor(gray: 0.88, alpha: 1))
        ctx.fill(CGRect(x: window.minX, y: window.minY, width: window.width, height: 32))
        drawText("Document", in: CGRect(x: window.minX, y: window.minY, width: window.width, height: 32), size: 13, ctx: ctx, color: CGColor(gray: 0.3, alpha: 1))

        for b in buttons {
            ctx.setFillColor(CGColor(red: 0.16, green: 0.45, blue: 0.95, alpha: 1))
            ctx.addPath(CGPath(roundedRect: b.rect, cornerWidth: 8, cornerHeight: 8, transform: nil))
            ctx.fillPath()
            drawText(b.label, in: b.rect, size: 15, ctx: ctx, color: CGColor(gray: 1, alpha: 1))
        }

        guard let image = ctx.makeImage() else { throw RuntimeError("Could not draw the check picture") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw RuntimeError("Could not encode the check picture")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw RuntimeError("Could not encode the check picture") }

        let now = MonotonicInstant.now()
        let geometry = DisplayGeometry(displayID: 0, frame: CGRect(origin: .zero, size: size), scale: 1)
        let info = FrameInfo(id: id, capturedAt: now, geometry: geometry, pictureSize: size, changeScore: 0)
        let encoded = EncodedFrame(frameID: id, encoding: .jpeg(quality: 0.8), pixelSize: CGSize(width: pw, height: ph),
                                   data: data as Data, encodedAt: now)
        return SentFrame(encoded: encoded, info: info)
    }

    private static func drawText(_ text: String, in rect: CGRect, size: CGFloat, ctx: CGContext, color: CGColor) {
        let font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        ctx.saveGState()
        // The context is y-down; flip locally so glyphs draw upright on the baseline.
        let x = rect.midX - bounds.width / 2 - bounds.minX
        let baseline = rect.midY + (bounds.maxY + bounds.minY) / 2
        ctx.textMatrix = .identity
        ctx.translateBy(x: x, y: baseline)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// A small deterministic RNG (SplitMix64).
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// "Check this setup": starts the actor model, runs the synthetic probes through
/// `ReadinessCheckRunner`, and grades the setup from the measurements.
public struct SetupChecker: Sendable {
    public var catalog: ModelCatalog
    public var factory: ProviderSessionFactory
    public var probeCount: Int

    public init(catalog: ModelCatalog, factory: ProviderSessionFactory, probeCount: Int = 10) {
        self.catalog = catalog
        self.factory = factory
        self.probeCount = probeCount
    }

    public struct Report: Hashable, Sendable {
        public var result: ReadinessCheckResult
        public var readiness: SetupReadiness
    }

    public func run(_ setup: ModelSetup) async throws -> Report {
        try LiveEnvironment.checkKeys(ModelSetup(actor: setup.actor), factory: factory)
        let session = try factory.makeSession(for: setup.actor)
        let prompt = try AgentPrompts.system(for: .actor, coordinateSpace: factory.capabilities(for: setup.actor).preferredCoordinates)
        let config = factory.config(for: setup.actor, role: .actor, systemPrompt: prompt)
        var report = try await run(setup, actor: session, config: config)
        // The measurement belongs to the server it ran on (the app and the CLI alike).
        if setup.actor.provider == .openAICompatible {
            report.result.server = factory.endpoints.openAICompatible.flatMap { ServerBinding($0.baseURL) }?.description
        }
        return report
    }

    /// Runs against a given (unstarted) actor session. Closes it afterwards.
    public func run(_ setup: ModelSetup, actor session: any ModelSession, config: SessionConfig) async throws -> Report {
        do {
            try await session.start(config)
        } catch {
            await session.close()
            throw RuntimeError("Could not start \(setup.actor): \(Session.message(error))")
        }
        let probes = try await SyntheticProbeSource(count: probeCount, maxLongSide: session.capabilities.maxImageLongSide).probes()
        let result = await ReadinessCheckRunner().run(setup: setup, actor: session, probes: probes)
        await session.close()
        return Report(result: result, readiness: AgentReadiness.evaluate(setup, catalog: catalog, measured: result))
    }
}
