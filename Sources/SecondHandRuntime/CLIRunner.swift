import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandProviders
import SecondHandVoice
import Synchronization

/// The CLI's work, separate from `main` so tests can drive it with a fake environment.
public struct CLIRunner: Sendable {
    public var catalog: ModelCatalog
    public var environment: [String: String]
    /// Progress lines (stderr in the real CLI).
    public var log: @Sendable (String) -> Void
    /// Result lines (stdout in the real CLI).
    public var print: @Sendable (String) -> Void
    /// True when someone is at a terminal to answer prompts.
    public var interactive: Bool
    /// Asks the person at the terminal; returns their line (nil at end of input).
    public var readAnswer: @Sendable (String) async -> String?
    /// Saved keys (the Keychain; tests use a fake). Read through `SavedKeyReader`: only a
    /// key saved for the server in use, never the one old key no server is tied to.
    public var store: any SecretStore

    public init(catalog: ModelCatalog, environment: [String: String] = ProcessInfo.processInfo.environment,
                interactive: Bool = false, readAnswer: @escaping @Sendable (String) async -> String? = { _ in nil },
                store: any SecretStore = KeychainStore(),
                log: @escaping @Sendable (String) -> Void, print: @escaping @Sendable (String) -> Void) {
        self.catalog = catalog
        self.environment = environment
        self.interactive = interactive
        self.readAnswer = readAnswer
        self.store = store
        self.log = log
        self.print = print
    }

    /// The server `SH_OPENAI_COMPAT_API_KEY` belongs to: the one named with `--base-url`
    /// or `SH_OPENAI_COMPAT_BASE_URL` by the same person who set the key, else the default
    /// address. Never a setup file's or a preset's own address.
    func environmentKeyServer(baseURL: String?) -> ServerBinding? {
        guard case .success(let a) = ServerAddress.resolve(flag: baseURL, environment: environment["SH_OPENAI_COMPAT_BASE_URL"]) else { return nil }
        return a.binding
    }

    /// Keys from the environment (the OpenAI-compatible one only for its own server), then
    /// the saved ones. The CLI never moves or reads the old unbound key.
    func keys(baseURL: String?) -> any APIKeyResolver {
        ChainedKeyResolver([EnvironmentKeyResolver(environment: environment, compatibleServer: environmentKeyServer(baseURL: baseURL)),
                            SavedKeyReader(store: store, index: SavedKeyIndex.load(store), recordedServer: nil)])
    }

    /// The real components for `args` (keys from the environment, then the Keychain).
    /// `setup`: the `--setup` value, whose preset may carry its own server address.
    /// `doneUnseen`: the actor's prompt has that `done` rule (`--done-unseen`). `staysOpen`: it
    /// says the session stays open after `done` (`--then`). `requestCanApprove`: it says not to
    /// confirm what the task asked for (off with `--ask-always`).
    public func liveConfiguration(baseURL: String?, audit: String?, showOverlay: Bool, setup: String? = nil,
                                  doneUnseen: Bool = false, staysOpen: Bool = false, requestCanApprove: Bool = true) -> LiveConfiguration {
        var c = LiveConfiguration(catalog: catalog, keys: keys(baseURL: baseURL),
                                  compatibleBaseURL: try? compatibleServer(flag: baseURL, setup: setup).get().url, auditLocation: audit.map(Self.fileURL),
                                  showOverlay: showOverlay)
        c.missingKeyAdvice = .cli
        c.doneUnseen = doneUnseen
        c.staysOpenAfterDone = staysOpen
        c.requestCanApprove = requestCanApprove
        return c
    }

    /// The setup sends to a server the person did not name for the key in
    /// `SH_OPENAI_COMPAT_API_KEY` (its own `baseURL`): the key is not sent and the run
    /// stops first, with this message. Nil when there is no such key or it is that server.
    public func environmentKeyRefusal(setup: ModelSetup, baseURL: String?, setupArgument: String?) -> String? {
        let key = environment[ProviderKind.openAICompatible.environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty, setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }),
              case .success(let address) = compatibleServer(flag: baseURL, setup: setupArgument), let server = address.binding,
              server != environmentKeyServer(baseURL: baseURL) else { return nil }
        return "This setup sends to \(server.description). The key in SH_OPENAI_COMPAT_API_KEY was not sent, because you did not name that server. Add --base-url \(address.url.absoluteString) to confirm."
    }

    /// The setup's server needs a key, none is saved or given for it, and the one old key
    /// an earlier app saved for every server exists: what to do, in plain words.
    public func unboundOldKeyMessage(setup: ModelSetup, baseURL: String?, setupArgument: String?) -> String? {
        guard setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }),
              case .success(let address) = compatibleServer(flag: baseURL, setup: setupArgument), let server = address.binding,
              address.keyUse == .required else { return nil }
        let index = SavedKeyIndex.load(store)
        let given = (try? EnvironmentKeyResolver(environment: environment, compatibleServer: environmentKeyServer(baseURL: baseURL))
            .apiKey(for: server.keyReference)) ?? nil
        guard index.hasOldCompatibleKey, !index.servers.contains(server), given == nil else { return nil }
        return "No OpenAI-compatible key is saved for \(server.displayHost). An earlier version of the app saved one that is not tied to a server, and the command line does not use it. Open the app once and choose its server on the API Keys tab, or pass the key in SH_OPENAI_COMPAT_API_KEY with --base-url \(address.url.absoluteString)."
    }

    /// The checks before anything is built: the environment key's server, then the old
    /// unbound key. The message and the exit code, nil to go on.
    func keyPreflight(setup: ModelSetup, baseURL: String?, setupArgument: String?) -> (message: String, code: Int32)? {
        if let m = environmentKeyRefusal(setup: setup, baseURL: baseURL, setupArgument: setupArgument) { return (m, CLIParser.usageExitCode) }
        if let m = unboundOldKeyMessage(setup: setup, baseURL: baseURL, setupArgument: setupArgument) { return (m, 1) }
        return nil
    }

    /// "Sending the OpenAI-compatible key to gateway.example.com.": the line printed on
    /// stderr before a run (or a measured check) that will send that key, from the
    /// environment or the Keychain. Nil when the setup does not use that provider or no
    /// key will be sent. Printed with `--quiet` too.
    public func keyNotice(setup: ModelSetup, baseURL: String?, setupArgument: String?) -> String? {
        guard setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }),
              case .success(let address) = compatibleServer(flag: baseURL, setup: setupArgument),
              let server = address.binding else { return nil }
        let reference = APIKeyReference(keychainAccount: ProviderKind.openAICompatible.keychainAccount)
        let key = (try? ServerBoundKeys(server: server, base: keys(baseURL: baseURL)).apiKey(for: reference)) ?? nil
        return (key ?? "").isEmpty ? nil : ServerKeyText.cliSending(server)
    }

    /// The OpenAI-compatible server, highest first: `--base-url`, `SH_OPENAI_COMPAT_BASE_URL`,
    /// the setup's own address, the local default.
    public func compatibleServer(flag: String?, setup: String?) -> Result<ServerAddress, ServerAddressError> {
        ServerAddress.resolve(flag: flag, environment: environment["SH_OPENAI_COMPAT_BASE_URL"],
                              setup: setup.flatMap { SetupResolver.serverAddress(for: $0, catalog: catalog) })
    }

    static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    public static func agentSettings(_ args: RunArguments) -> AgentSettings {
        var s = AgentSettings()
        if let n = args.maxTurns { s.maxTurns = n }
        if args.classic { s.mode = .classic }
        s.planFirst = args.planFirst
        switch args.verifyDone {
        case .always?: s.verifyDone = true; s.verifyDoneOnlyWhenUnseen = false
        case .unseen?: s.verifyDone = true; s.verifyDoneOnlyWhenUnseen = true
        case .never?: s.verifyDone = false
        case nil: break
        }
        s.elementList = args.elementList
        s.doneUnseen = args.doneUnseen
        s.staysOpenAfterDone = !args.then.isEmpty
        s.quickRequests = args.quickRequests
        s.requestCanApprove = args.requestCanApprove
        return s
    }

    // MARK: elements

    /// The live element source for `secondhand elements`: it only reads, so it never asks an
    /// app to build its web tree.
    public static func readOnlyElementSource() -> any ElementSource { AXElementSource(askAppsForAccessibility: false) }

    /// Takes one snapshot of the front window and prints the app, the count, how many elements
    /// the walk saw and the cut dropped, whether it was cut short, and the time the read took;
    /// with `--list`, the list too (centers in screen points). Reads only; sends nothing
    /// anywhere. Exit 0 with a snapshot, 1 without one.
    public func elements(_ args: ElementsArguments, source: any ElementSource) async -> Int32 {
        guard let snap = await source.snapshot(budgetMs: args.budgetMs, maxElements: args.maxElements) else {
            log("secondhand: no element list: no usable front window, or Accessibility is not allowed (see secondhand permissions)")
            return 1
        }
        print("app: \(snap.appName)")
        print("elements: \(snap.elements.count)")
        print("seen: \(snap.seen)")
        print("dropped: \(snap.dropped)")
        print("truncated: \(snap.truncated ? "yes" : "no")")
        print(String(format: "time: %.1f ms", snap.elapsedMs))
        if args.list {
            let text = ElementListText.render(snap) { ActionPoint(Int($0.x.rounded()), Int($0.y.rounded())) }
            print("")
            print(text ?? "(no elements)")
        }
        return 0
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
        if resolved.setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }),
           case .failure(let e) = compatibleServer(flag: args.baseURL, setup: args.setup) {
            log("secondhand: \(e.message)") // never another server in its place
            return CLIParser.usageExitCode
        }
        if let stop = keyPreflight(setup: resolved.setup, baseURL: args.baseURL, setupArgument: args.setup) {
            log("secondhand: \(stop.message)") // before any request
            return stop.code
        }
        if let notice = keyNotice(setup: resolved.setup, baseURL: args.baseURL, setupArgument: args.setup) { log(notice) }
        let session = Session(setup: resolved.setup, catalog: catalog, environment: env,
                              options: SessionOptions(agent: Self.agentSettings(args), pausePolicy: .end))
        register(session)
        let quiet = args.quiet
        let log = self.log
        let onConfirm = args.confirmAnswer(interactive: interactive)
        let readAnswer = self.readAnswer
        let prompts = PromptLog()
        let follower = Task {
            for await e in session.events {
                switch e {
                case .promptRequest(let request):
                    // Answered by id: an answer can only ever go to the prompt it was asked for.
                    switch request.prompt {
                    case .confirm(let reason):
                        var approved = onConfirm == .approve
                        while true {
                            if onConfirm == .ask {
                                let reply = await readAnswer("Allow? \(reason) [y/N] ")
                                approved = ["y", "yes"].contains(reply?.trimmingCharacters(in: .whitespaces).lowercased() ?? "")
                            }
                            // Typed at the terminal: that is the answering act. A flag: nothing gave it.
                            let result = await session.confirm(id: request.id, approved: approved, source: onConfirm == .ask ? .terminal : .programmatic)
                            // Typed ahead, before the prompt could be read: ask again.
                            guard result == .tooSoon, onConfirm == .ask else { break }
                            log("confirm: answered too soon after the prompt appeared; asking again")
                            try? await Task.sleep(for: .milliseconds(500))
                        }
                        log("confirm: \(reason) -> \(approved ? "approved" : "denied")\(onConfirm == .ask ? "" : " (\(onConfirm.rawValue))")")
                        prompts.add(kind: "confirm", text: reason, answer: approved ? "approved" : "denied")
                    case .question(let q):
                        log("question: \(q) -> no answer (non-interactive)")
                        prompts.add(kind: "question", text: q, answer: nil)
                        await session.answer(id: request.id,
                                             text: "Nobody can answer right now (non-interactive run). Continue without it if you can, or end with done and explain.",
                                             source: .programmatic)
                    }
                default:
                    if !quiet, let line = Self.line(for: e) { log(line) }
                }
            }
        }
        let timeout = args.timeoutSeconds.map { Duration.milliseconds(Int64($0 * 1000)) }
        // `--then`: the next requests wait in order, and the session ends after the last one's
        // `done` (no wait for another).
        for next in args.then { await session.submitRequest(next, source: .programmatic) }
        if !args.then.isEmpty { await session.endConversation() }
        let outcome = await session.run(task: args.task, runAnyway: args.runAnyway, timeout: timeout)
        await follower.value

        if let path = args.latencyJSON, let latency = await session.latency {
            var meta = ["task": args.task, "setup": resolved.name, "actor": resolved.setup.actor.description,
                        "mode": args.classic ? "classic" : "streaming", "outcome": outcome.summary,
                        "exitCode": String(outcome.exitCode)]
            if !args.then.isEmpty { meta["then"] = args.then.joined(separator: "\n") } // recorded as the task is
            do {
                let url = Self.fileURL(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.runReport(latency: latency, metadata: meta, usage: session.usage.snapshot(), prompts: prompts.all).write(to: url)
            } catch {
                log("secondhand: could not write latency JSON: \(error.localizedDescription)")
            }
        }
        print(outcome.summary)
        return outcome.exitCode
    }

    /// The `--latency-json` file: the agent's latency report plus `usage` (tokens per
    /// role), `prompts` (confirmations and questions with their answers) and `turns`.
    static func runReport(latency: AgentLatency, metadata: [String: String], usage: [String: UsageMeter.Totals],
                          prompts: [[String: String]]) throws -> Data {
        var obj = try JSONSerialization.jsonObject(with: latency.exportJSON(metadata: metadata)) as? [String: Any] ?? [:]
        let e = JSONEncoder()
        obj["usage"] = try JSONSerialization.jsonObject(with: e.encode(usage))
        obj["prompts"] = prompts
        obj["turns"] = latency.all().filter { $0.stage == .turnTotal }.count
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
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
        case .requestStarted(let n, let t, _): return "request \(n): \(t)"
        case .requestFinished(let s, let v): return "result: \(SessionOutcome.done(summary: s, verified: v).summary)"
        case .turnStarted(let n): return "turn \(n)"
        case .quickRequest(let n): return "turn \(n) (quick request, no model call)"
        // Where a prompt would have been: `confirm: <reason> -> approved` when one was asked.
        case .approvedByRequest: return "confirm: not asked, the request asked for this"
        case .command(let c): return c.sourceLine.isEmpty ? nil : "  > \(c.sourceLine)" // streamed type fragments have no line
        case .receipt(let r): return r.outcome == .ok ? nil : "  < \(r.modelText)"
        case .stepDone(let s): return "  \(s)"
        case .noCommand(let r): return "  \(ReplyWording.line(r))"
        case .parseIssue(let i): return "  < line \(i.line) \(i.kind.rawValue): \(i.message)" // never the line itself
        case .say(let s): return "say: \(s)"
        case .plan(let p): return "plan: \(p)"
        case .watcher(let w): return "watcher: \(w)"
        case .activity(let a): return a.map { "waiting: \($0.rawValue)" }
        case .warning(let w): return "warning: \(w)"
        case .paused(let p): return "paused: \(p)"
        case .teardown(let issues): return issues.isEmpty ? "teardown ok" : "teardown issues: \(issues.joined(separator: "; "))"
        case .state, .thought, .latency, .prompt, .promptRequest, .resumed, .finished, .voice, .waitingForNextRequest: return nil
        }
    }

    // MARK: transcribe

    /// Prints each recognizer result as it arrives, then the transcript (the final
    /// results joined). Exit 0 if words were heard, 1 if not or on an error.
    public func transcribe(_ results: AsyncThrowingStream<TranscriptResult, any Error>) async -> Int32 {
        let start = ContinuousClock.now
        var finals: [String] = []
        do {
            for try await r in results {
                let elapsed = ContinuousClock.now - start
                print(Self.transcriptLine(r, elapsed: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18))
                let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if r.isFinal, !text.isEmpty { finals.append(text) }
            }
        } catch {
            log("secondhand: transcription failed: \(error)")
            return 1
        }
        guard !finals.isEmpty else {
            log("secondhand: no speech was recognized")
            return 1
        }
        print("transcript: \(finals.joined(separator: " "))")
        return 0
    }

    /// `+1.18s  [0.00-1.11]  partial  open text`: arrival time, audio range, kind, text.
    public static func transcriptLine(_ r: TranscriptResult, elapsed: Double) -> String {
        String(format: "+%.2fs  [%.2f-%.2f]  %@  %@", elapsed, r.start, r.end, r.isFinal ? "final  " : "partial",
               r.text.trimmingCharacters(in: .whitespacesAndNewlines))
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
            if resolved.setup.distinctChoices.contains(where: { $0.provider == .openAICompatible }),
               case .failure(let e) = compatibleServer(flag: args.baseURL, setup: args.setup) {
                log("secondhand: \(e.message)")
                return CLIParser.usageExitCode
            }
            if let stop = keyPreflight(setup: resolved.setup, baseURL: args.baseURL, setupArgument: args.setup) {
                log("secondhand: \(stop.message)")
                return stop.code
            }
            if let notice = keyNotice(setup: resolved.setup, baseURL: args.baseURL, setupArgument: args.setup) { log(notice) }
            let cfg = liveConfiguration(baseURL: args.baseURL, audit: nil, showOverlay: false, setup: args.setup)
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

/// Prompts the run hit, in order (for the run report).
final class PromptLog: Sendable {
    private let items = Mutex<[[String: String]]>([])
    func add(kind: String, text: String, answer: String?) {
        var d = ["kind": kind, "text": text]
        if let answer { d["answer"] = answer }
        items.withLock { $0.append(d) }
    }
    var all: [[String: String]] { items.withLock { $0 } }
}
