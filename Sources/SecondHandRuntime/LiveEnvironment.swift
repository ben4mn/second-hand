import AppKit
import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCapture
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandProviders
import SecondHandSafety

/// Settings for the real components.
public struct LiveConfiguration: Sendable {
    public var catalog: ModelCatalog
    public var keys: any APIKeyResolver
    /// The OpenAI-compatible server (Ollama, OpenRouter, ...). Nil: the local default.
    public var compatibleBaseURL: URL?
    /// How the agent's pointer glides by default.
    public var cursorSpeed: MoveSpeed
    /// Apps the agent never operates, on top of the built-in list.
    public var blockedBundleIDs: Set<String>
    /// Audit destination: a directory (daily files) or a single `.jsonl` file. Nil: the default directory.
    public var auditLocation: URL?
    public var showOverlay: Bool
    public var capture: CaptureConfiguration
    /// What a missing key's message tells the person to do: the app has Settings only;
    /// the CLI also names the environment variable.
    public var missingKeyAdvice: MissingKeyAdvice = .app
    /// The element list may ask a Chromium-based app to build its web content's tree
    /// (`AXManualAccessibility`, once per app per run; docs/hands.md). Off: it only reads.
    public var askAppsForAccessibility = true
    /// The actor's prompt tells the model `done` may follow keys and clicks on listed elements
    /// in the same reply. Set it with `AgentSettings.doneUnseen`, which makes the loop take it.
    public var doneUnseen = false
    /// The actor's prompt tells the model the session stays open after `done` for the user's
    /// next request. Set it with `AgentSettings.staysOpenAfterDone`, which makes the loop do it.
    public var staysOpenAfterDone = false
    /// The actor's prompt tells the model not to write `confirm` for what the request asked for
    /// in plain words. Set it with `AgentSettings.requestCanApprove`, which lets the request's
    /// words approve such a command. On by default.
    public var requestCanApprove = true

    /// The capture settings of the live app and the CLI. The ring keeps every frame's luma
    /// thumbnail (about 10 KB) for 30 s at the stream's full rate (60 a second): the frame a
    /// command was written for must still be there when the command arrives, however long the
    /// model thought, or the stale check can only say whether anything changed anywhere.
    public static let defaultCapture = CaptureConfiguration(ringCapacity: 1800)

    public init(catalog: ModelCatalog, keys: any APIKeyResolver = KeychainKeyResolver(), compatibleBaseURL: URL? = nil,
                cursorSpeed: MoveSpeed = .fast, blockedBundleIDs: Set<String> = [], auditLocation: URL? = nil,
                showOverlay: Bool = true, capture: CaptureConfiguration = LiveConfiguration.defaultCapture) {
        self.catalog = catalog
        self.keys = keys
        self.compatibleBaseURL = compatibleBaseURL
        self.cursorSpeed = cursorSpeed
        self.blockedBundleIDs = blockedBundleIDs
        self.auditLocation = auditLocation
        self.showOverlay = showOverlay
        self.capture = capture
    }

    public var endpoints: ProviderEndpoints {
        ProviderEndpoints(openAICompatible: .custom(compatibleBaseURL ?? RuntimeCatalog.localBaseURL))
    }

    /// The server the OpenAI-compatible sessions talk to: its key is the only one of that
    /// provider they may get.
    public var compatibleServer: ServerBinding? { ServerBinding(compatibleBaseURL ?? RuntimeCatalog.localBaseURL) }

    /// A factory for one task: its sessions share one HTTP client per provider host and
    /// read each provider's key once. The OpenAI-compatible key is read only under the
    /// account of `compatibleServer`, and never for plain http elsewhere than this Mac
    /// (`ServerBoundKeys`), whatever `keys` holds.
    public var sessionFactory: ProviderSessionFactory {
        ProviderSessionFactory(catalog: catalog, keys: OnceKeyResolver(ServerBoundKeys(server: compatibleServer, base: keys)),
                               endpoints: endpoints).sharingConnections()
    }

    public var safetyPolicy: DefaultSafetyPolicy {
        DefaultSafetyPolicy(blockedBundleIDs: DefaultSafetyPolicy.defaultBlockedBundleIDs.union(blockedBundleIDs))
    }
}

extension CaptureConfiguration {
    /// Up to this cap the stream is sized as it always was, by the tile budget.
    public static let tileBudgetCap = 1280

    /// Sized for the pictures the roles in use ask for. When no role's cap is above
    /// `tileBudgetCap`, unchanged: the tile budget sizes the stream as before. Above it, the
    /// stream's long side is the largest cap, never more pixels than the display has points
    /// (`atMostOnePixelPerPoint`), and within that role's `maxImagePixels`.
    public func sized(for roles: [ProviderCapabilities]) -> CaptureConfiguration {
        guard let largest = roles.map(\.maxImageLongSide).max(), largest > Self.tileBudgetCap else { return self }
        var c = self
        let area = roles.filter { $0.maxImageLongSide == largest }.compactMap(\.maxImagePixels).min()
        let tile = c.tileBudget.tileSize
        c.tileBudget = TileBudget(tileSize: tile, maxTiles: area.map { max(1, $0 / (tile * tile)) } ?? Int(Int32.max), maxLongSide: largest)
        c.atMostOnePixelPerPoint = true
        return c
    }
}

/// The picture the loop sends a role on a display: the stream's size, then the role's cap.
public enum LivePicture {
    public static func size(points: CGSize, scale: CGFloat, capture: CaptureConfiguration, role: ProviderCapabilities) -> PixelSize {
        let stream = TileBudgetSizer.outputSize(points: points, scale: scale, budget: capture.tileBudget,
                                                atMostOnePixelPerPoint: capture.atMostOnePixelPerPoint)
        let aspect = Double(stream.longSide) / Double(max(1, min(stream.width, stream.height)))
        return FrameEncoder.targetSize(for: stream, maxLongSide: role.pictureLongSide(aspect: aspect))
    }

    /// The main display's size in points and its pixels per point. Reads display facts only.
    public static func mainDisplay() -> (points: CGSize, scale: CGFloat) {
        let id = CGMainDisplayID()
        let bounds = CGDisplayBounds(id)
        let scale = CGDisplayCopyDisplayMode(id).map { CGFloat($0.pixelWidth) / max(1, CGFloat($0.width)) } ?? 1
        return (bounds.size, scale)
    }
}

/// The real thing: ScreenCaptureKit frames, CGEvent input with the user-wins event
/// tap, the click-through overlay, Accessibility context, provider clients and the
/// audit log.
public struct LiveEnvironment: SessionEnvironment {
    public var configuration: LiveConfiguration

    public init(configuration: LiveConfiguration) {
        self.configuration = configuration
    }

    public func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        let cfg = configuration
        let factory = cfg.sessionFactory
        try Self.checkKeys(setup, factory: factory, advice: cfg.missingKeyAdvice)
        let sessions = try Self.roleSessions(for: setup, factory: factory, doneUnseen: cfg.doneUnseen, staysOpen: cfg.staysOpenAfterDone,
                                             requestCanApprove: cfg.requestCanApprove)

        let policy = cfg.safetyPolicy
        let gate = ExecutionGate(policy: policy)
        // The agent's lookup for a command doubles as Hands' last check when it is fresh.
        let lookups = ContextHandoff(provider: AXContextProvider())
        // The agent's lookups, and element identities for its last-moment check.
        // The session's app lookups keep the shared installed names fresh (the speech shape reads them).
        let context = LiveContext(context: lookups.agentProvider, targets: AXTargetLookup(),
                                  apps: AppOpener(cache: InstalledAppCache(onRefresh: InstalledAppNames.shared.listener())))
        var inputConfig = InputExecutor.Configuration()
        inputConfig.defaultSpeed = cfg.cursorSpeed

        // The overlay's windows (main thread) are built while Hands checks its permissions
        // and opens the event tap. Nothing is shown until something is drawn.
        async let overlayMade = Self.makeOverlay(cfg.showOverlay)
        let executor: InputExecutor
        do {
            executor = try await InputExecutor.live(gate: { command, ctx in
                if case .block(let reason) = gate.check(command, context: ctx) { return .block(reason: reason) }
                return .allow
            }, contextProvider: lookups.provider, contextHandoff: lookups, configuration: inputConfig)
        } catch {
            _ = await overlayMade
            throw RuntimeError("Input is not available: \(error.description)")
        }
        let overlay = await overlayMade

        // The stream delivers the largest picture a role in use asks for (`sized(for:)`).
        let roleCaps = ModelRole.allCases.filter { $0 != .planner || setup.planner != nil }.map { factory.capabilities(for: setup.choice(for: $0)) }
        let capture = CaptureFrameSource(configuration: cfg.capture.sized(for: roleCaps))
        let audit: any AuditSink & Closable = Self.auditSink(cfg.auditLocation)

        var components = SessionComponents(
            frames: capture, executor: executor, overlay: overlay, context: context, safety: policy, audit: audit,
            sessions: sessions,
            lifecycle: ComponentLifecycle(
                startCapture: { try await capture.start() },
                releaseInput: {
                    await executor.releaseAll()
                    await executor.shutdown()
                },
                hideOverlay: { await overlay.clear() },
                stopCapture: { await capture.stop() },
                closeAudit: { await audit.close() }))
        components.live = true // fails closed without a focus source (`Session.noFocusSource`)
        components.appName = Self.runningAppName
        // One per run: each app is asked for its web tree at most once in it.
        components.elements = AXElementSource(askAppsForAccessibility: cfg.askAppsForAccessibility)
        return components
    }

    /// The name of the running app with `bundleID` ("Finder"), nil for none or for Second
    /// Hand itself (a pause never asks the person to click Second Hand).
    @Sendable static func runningAppName(_ bundleID: String) -> String? {
        guard bundleID != Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
    }

    static func makeOverlay(_ show: Bool) async -> any OverlayRenderer {
        show ? await MainActor.run { ScreenOverlay() } : NullOverlay()
    }

    static func auditSink(_ location: URL?) -> any AuditSink & Closable {
        guard let location else { return AuditLog() }
        if location.pathExtension.lowercased() == "jsonl" { return JSONLinesAuditSink(url: location) }
        return AuditLog(directory: location)
    }

    /// One session per role: actor, watcher and safety always (classifier calls never
    /// share the actor's history); the planner only when the setup names one. `doneUnseen`: the
    /// actor's prompt has that `done` rule; `staysOpen`: it says the session stays open after
    /// `done`; `requestCanApprove`: it says not to confirm what the request asked for
    /// (`AgentPrompts.system`).
    public static func roleSessions(for setup: ModelSetup, factory: ProviderSessionFactory, doneUnseen: Bool = false,
                                    staysOpen: Bool = false, requestCanApprove: Bool = true) throws -> [ModelRole: RoleSession] {
        var out: [ModelRole: RoleSession] = [:]
        for role in ModelRole.allCases {
            if role == .planner, setup.planner == nil { continue }
            let choice = setup.choice(for: role)
            let session = try factory.makeSession(for: choice)
            let prompt = try AgentPrompts.system(for: role, coordinateSpace: factory.capabilities(for: choice).preferredCoordinates,
                                                 doneUnseen: doneUnseen, staysOpen: staysOpen, requestCanApprove: requestCanApprove)
            out[role] = RoleSession(session: session, config: factory.config(for: choice, role: role, systemPrompt: prompt))
        }
        return out
    }

    /// Fails early, before touching input or the screen, if a provider has no key, or if
    /// the OpenAI-compatible server is elsewhere and plain http (no key goes there).
    public static func checkKeys(_ setup: ModelSetup, factory: ProviderSessionFactory, advice: MissingKeyAdvice = .app) throws {
        var providers: [ProviderKind] = []
        for c in setup.distinctChoices where !providers.contains(c.provider) { providers.append(c.provider) }
        for p in providers {
            if p == .openAICompatible, let url = factory.endpoints.openAICompatible?.baseURL,
               let b = ServerBinding(url), ServerKeyUse(b) == .notOverHTTP(blocksRun: true) {
                throw RuntimeError(ServerKeyText.httpBlocked)
            }
            if p == .openAICompatible, factory.endpoints.openAICompatible?.requiresKey == false { continue }
            let key = try? factory.keys.apiKey(for: APIKeyReference(keychainAccount: p.keychainAccount))
            if (key ?? "").isEmpty {
                throw RuntimeError(advice.missingKey(p))
            }
        }
    }
}

/// What a missing key's message says to do.
public enum MissingKeyAdvice: Hashable, Sendable {
    /// The app ignores the environment for keys it binds: Settings only.
    case app
    /// The CLI reads the environment too.
    case cli

    public func missingKey(_ p: ProviderKind) -> String {
        switch self {
        case .app: "No API key for \(p.displayName). Add one in Settings."
        case .cli: "No API key for \(p.displayName). Add one in Settings, or set \(p.environmentVariable)."
        }
    }
}

/// Something with a `close()` (audit sinks).
public protocol Closable: Sendable {
    func close() async
}

extension AuditLog: Closable {}

/// Writes audit records as JSON lines to one file (CLI `--audit out.jsonl`), mode 0600.
public actor JSONLinesAuditSink: AuditSink, Closable {
    public let url: URL
    private var handle: FileHandle?
    private let encoder: JSONEncoder
    public private(set) var failures = 0

    public init(url: URL) {
        self.url = url
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    public func record(_ record: AuditRecord) {
        do {
            var line = try encoder.encode(record)
            line.append(0x0A)
            try fileHandle().write(contentsOf: line)
        } catch {
            failures += 1
        }
    }

    private func fileHandle() throws -> FileHandle {
        if let handle { return handle }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        handle = h
        return h
    }

    public func close() {
        try? handle?.close()
        handle = nil
    }
}

/// Hands' view of the person (`InterruptLatch`) for the agent loop, from the real executor.
public struct InputExecutorLatch: InterruptLatch {
    public let executor: InputExecutor
    public init(_ executor: InputExecutor) { self.executor = executor }

    public func promptShown(at: MonotonicInstant) async -> Bool { await executor.promptShown(at: at) }
    public func answered(at: MonotonicInstant, inApp: Bool, countsBefore: Bool) async -> LatchAnswer {
        switch await executor.answered(at: at, inApp: inApp, countsBefore: countsBefore) {
        case .clean: .clean
        case .acted: .acted
        case .tooSoon: .tooSoon
        }
    }
    public func openWindow(at: MonotonicInstant) async { await executor.openWindow(at: at) }
    public func closePrompt() async { await executor.closePrompt() }
    public func windowActed() async -> Bool? { await executor.windowActed }
    public func waitForQuiet() async -> Bool { await executor.waitForUserQuiet() }
    public func restore(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        await executor.restoreHold(command, mapper: mapper)
    }
    public func isHolding() async -> Bool { await executor.isHolding }
    public func isLatched() async -> Bool { executor.arbiter.isLatched }
    public func beginCommand() async -> Bool { executor.arbiter.beginCommand() }
    public func refuseAnswer(at: MonotonicInstant) async { await executor.refuseAnswer(at: at) }
    public func armFocusGuard(_ guard: @escaping @Sendable () async -> Bool) async { await executor.armFocusGuard(`guard`) }
}

/// The agent's context provider in the live app: its lookups (shared with Hands' gate
/// through the handoff) and element identities from the Accessibility API, compared with
/// `CFEqual` (`TargetIdentifying`).
public struct LiveContext: ActionContextProvider, TargetIdentifying, AppLauncher {
    public let context: any ActionContextProvider
    public let targets: AXTargetLookup
    /// Opens apps for `open-app` (`AppLauncher`).
    public let apps: AppOpener

    public init(context: any ActionContextProvider, targets: AXTargetLookup, apps: AppOpener = AppOpener()) {
        self.context = context
        self.targets = targets
        self.apps = apps
    }

    public func apps(named name: String) async -> [LaunchableApp] {
        apps.apps(named: name).map {
            LaunchableApp(name: $0.name, bundleID: $0.bundleID, path: $0.url.path, isRunning: $0.isRunning, isOwn: $0.isOwn,
                          refusal: $0.refusal.flatMap { LaunchRefusal(rawValue: $0.rawValue) }, enclosingBundleIDs: $0.enclosingBundleIDs)
        }
    }

    public func open(_ app: LaunchableApp) async -> Bool {
        guard let installed = installed(app) else { return false }
        return await apps.open(installed)
    }

    public func isInFront(_ app: LaunchableApp) async -> Bool {
        installed(app).map(apps.isInFront) ?? false
    }

    public func activate(_ app: LaunchableApp) async -> Bool {
        installed(app).map(apps.activate) ?? false
    }

    /// The installed apps' names, from the opener's cache (`AppOpener.installedAppNames`).
    public func installedAppNames() async -> [String]? { apps.installedAppNames() }

    private func installed(_ app: LaunchableApp) -> InstalledApp? {
        guard let path = app.path else { return nil }
        return InstalledApp(name: app.name, bundleID: app.bundleID, url: URL(fileURLWithPath: path), isRunning: app.isRunning, isOwn: app.isOwn,
                            enclosingBundleIDs: app.enclosingBundleIDs)
    }

    public func context(at screenPoint: CGPoint?) async -> ActionContext { await context.context(at: screenPoint) }

    public func identity(at point: CGPoint?) async -> TargetIdentity? {
        guard let t = await targets.target(at: point) else { return nil }
        // The window by its Accessibility element, else by its number in the window list (the
        // two never compare equal).
        let window = t.window.map(TargetToken.init) ?? t.windowNumber.map(TargetToken.init)
        return TargetIdentity(pid: t.pid, frontmostPID: t.frontmostPID, element: t.element.map(TargetToken.init),
                              window: window, isOwnProcess: t.isOwnProcess, appName: t.appName,
                              roleDescription: t.roleDescription, title: t.title, bundleID: t.bundleID, role: t.role, subrole: t.subrole,
                              frame: t.frame,
                              placeholder: t.placeholder, windowTitle: t.windowTitle, parent: t.parent.map(TargetToken.init),
                              takesText: t.takesText)
    }

    public func related(_ a: TargetToken, _ b: TargetToken) async -> Bool? {
        guard let x = a.value(as: AXRef.self), let y = b.value(as: AXRef.self) else { return nil }
        return await targets.related(x, y)
    }

    /// For the near-miss check of a click (docs/agent-loop.md, "A click just outside the working
    /// window"): the app's name and whether it has a Dock icon, from the workspace, and its
    /// focused window's frame, from Accessibility. Nil when no app runs with that pid.
    public func appFacts(pid: Int32) async -> AppFacts? {
        guard let f = await targets.app(pid: pid) else { return nil }
        return AppFacts(name: f.name, isRegular: f.isRegular, focusedWindowFrame: f.focusedWindowFrame)
    }
}
