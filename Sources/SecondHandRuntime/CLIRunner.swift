import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders

/// The CLI's work, separate from `main` so tests can drive it with a fake environment.
public struct CLIRunner: Sendable {
    public var catalog: ModelCatalog
    public var environment: [String: String]
    /// Progress lines (stderr in the real CLI).
    public var log: @Sendable (String) -> Void
    /// Result lines (stdout in the real CLI).
    public var print: @Sendable (String) -> Void

    public init(catalog: ModelCatalog, environment: [String: String] = ProcessInfo.processInfo.environment,
                log: @escaping @Sendable (String) -> Void, print: @escaping @Sendable (String) -> Void) {
        self.catalog = catalog
        self.environment = environment
        self.log = log
        self.print = print
    }

    /// The real components for `args` (keys from the environment, then the Keychain).
    public func liveConfiguration(baseURL: String?, audit: String?, showOverlay: Bool) -> LiveConfiguration {
        LiveConfiguration(catalog: catalog, keys: ChainedKeyResolver.environmentThenKeychain(environment: environment),
                          compatibleBaseURL: compatibleBaseURL(baseURL), auditLocation: audit.map(Self.fileURL),
                          showOverlay: showOverlay)
    }

    func compatibleBaseURL(_ flag: String?) -> URL? {
        (flag ?? environment["SH_OPENAI_COMPAT_BASE_URL"]).flatMap(URL.init(string:))
    }

    static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    public static func agentSettings(_ args: RunArguments) -> AgentSettings {
        var s = AgentSettings()
        if let n = args.maxTurns { s.maxTurns = n }
        if args.classic { s.mode = .classic }
        return s
    }

    // MARK: run

    /// Runs a task and returns the process exit code.
    /// `register` receives the session before it starts (the CLI stops it on Ctrl-C).
    public func run(_ args: RunArguments, environment env: any SessionEnvironment,
                    register: @Sendable (Session) -> Void = { _ in }) async -> Int32 {
        let resolved: (setup: ModelSetup, name: String)
        do {
            resolved = try SetupResolver.resolve(args.setup, catalog: catalog)
        } catch {
            log("secondhand: \(Session.message(error))")
            return CLIParser.usageExitCode
        }
        let session = Session(setup: resolved.setup, catalog: catalog, environment: env,
                              options: SessionOptions(agent: Self.agentSettings(args), pausePolicy: .end))
        register(session)
        let quiet = args.quiet
        let log = self.log
        let onConfirm = args.onConfirm
        let follower = Task {
            for await e in session.events {
                switch e {
                case .prompt(.confirm(let reason)):
                    log("confirm: \(reason) -> \(onConfirm.rawValue)")
                    await session.confirm(onConfirm == .approve)
                case .prompt(.question(let q)):
                    log("question: \(q) -> no answer (non-interactive)")
                    await session.answer("Nobody can answer right now (non-interactive run). Continue without it if you can, or end with done and explain.")
                default:
                    if !quiet, let line = Self.line(for: e) { log(line) }
                }
            }
        }
        let timeout = args.timeoutSeconds.map { Duration.milliseconds(Int64($0 * 1000)) }
        let outcome = await session.run(task: args.task, runAnyway: args.runAnyway, timeout: timeout)
        await follower.value

        if let path = args.latencyJSON, let latency = await session.latency {
            let meta = ["task": args.task, "setup": resolved.name, "actor": resolved.setup.actor.description,
                        "mode": args.classic ? "classic" : "streaming", "outcome": outcome.summary,
                        "exitCode": String(outcome.exitCode)]
            do {
                let url = Self.fileURL(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try latency.exportJSON(metadata: meta).write(to: url)
            } catch {
                log("secondhand: could not write latency JSON: \(error.localizedDescription)")
            }
        }
        print(outcome.summary)
        return outcome.exitCode
    }

    /// A progress line for an event, or nil to skip it.
    public static func line(for e: SessionEvent) -> String? {
        switch e {
        case .readiness(let r, let d):
            let w = r.warnings.first.map { ": \($0.message)" } ?? ""
            switch d {
            case .go: return "setup grade \(r.grade.rawValue)\(w)"
            case .goWithWarning(let m): return "setup grade \(r.grade.rawValue), warning: \(m)"
            case .blocked(let m): return "setup grade \(r.grade.rawValue), blocked: \(m) (use --run-anyway to override)"
            }
        case .preparing: return "preparing capture, input and models"
        case .started(let t): return "task: \(t)"
        case .turnStarted(let n): return "turn \(n)"
        case .command(let c): return "  > \(c.sourceLine)"
        case .receipt(let r): return r.outcome == .ok ? nil : "  < \(r.description)"
        case .say(let s): return "say: \(s)"
        case .plan(let p): return "plan: \(p)"
        case .watcher(let w): return "watcher: \(w)"
        case .warning(let w): return "warning: \(w)"
        case .paused(let p): return "paused: \(p)"
        case .teardown(let issues): return issues.isEmpty ? "teardown ok" : "teardown issues: \(issues.joined(separator: "; "))"
        case .state, .thought, .latency, .prompt, .resumed, .finished: return nil
        }
    }

    // MARK: check-setup

    /// Prints the grade. With `measure`, runs the synthetic probes against the actor.
    /// Exit 0 for A–C, 4 for F, 1 if the check could not run, 64 for a bad setup.
    public func checkSetup(_ args: CheckArguments) async -> Int32 {
        let resolved: (setup: ModelSetup, name: String)
        do {
            resolved = try SetupResolver.resolve(args.setup, catalog: catalog)
        } catch {
            log("secondhand: \(Session.message(error))")
            return CLIParser.usageExitCode
        }
        var readiness = AgentReadiness.evaluate(resolved.setup, catalog: catalog)
        var measured: ReadinessCheckResult?
        if args.measure {
            let cfg = liveConfiguration(baseURL: args.baseURL, audit: nil, showOverlay: false)
            do {
                let report = try await SetupChecker(catalog: catalog, factory: cfg.sessionFactory).run(resolved.setup)
                readiness = report.readiness
                measured = report.result
            } catch {
                log("secondhand: readiness check failed: \(Session.message(error))")
                return 1
            }
        }
        for line in Self.describe(readiness, setup: resolved.setup, name: resolved.name, measured: measured, catalog: catalog) {
            print(line)
        }
        return readiness.grade == .F ? 4 : 0
    }

    public static func describe(_ r: SetupReadiness, setup: ModelSetup, name: String, measured: ReadinessCheckResult?, catalog: ModelCatalog) -> [String] {
        var out = ["setup: \(name)", "grade: \(r.grade.rawValue) (\(r.basis.rawValue))"]
        for role in ModelRole.allCases {
            let c = setup.choice(for: role)
            let fallback = role != .actor && setup.explicitChoice(for: role) == nil ? " (falls back to actor)" : ""
            out.append("  \(role.rawValue): \(c)\(fallback)")
        }
        if let m = measured {
            out.append(String(format: "measured: first token p50 %.0f ms, frame to first command p50 %.0f ms, %d/%d clicks on target",
                              m.actorFirstTokenP50Ms, m.frameToFirstCommandP50Ms, m.groundingHits, m.groundingTargets))
            if !m.basicFailures.isEmpty { out.append("failures: \(m.basicFailures.joined(separator: ", "))") }
        }
        for w in r.warnings { out.append("\(w.severity.rawValue): \(w.message)") }
        if let id = r.recommendedPresetID { out.append("recommended preset: \(id)") }
        return out
    }
}
