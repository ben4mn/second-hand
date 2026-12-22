import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandAgent
@testable import SecondHandRuntime

// The loop's focus rules, wired in the app and the CLI: a live run never starts without a
// focus source, the focus receipt reads in plain words, and a send asks with its reason.

/// The test environment, but marked live (the real screen and input) and without a
/// source of element identities: a live run must refuse to start.
private struct LiveWithoutFocusSource: SessionEnvironment {
    let inner: FakeEnvironment
    func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        var c = try await inner.makeComponents(for: setup)
        c.live = true
        c.context = nil
        return c
    }
}

// MARK: - 1. Fail closed on the focus source

@Test(.timeLimit(.minutes(1)))
func aLiveRunWithoutAFocusSourceDoesNotStartInTheApp() async {
    let env = FakeEnvironment(turns: [[.action("type \"hello\"\n"), .action("done\n")]])
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: LiveWithoutFocusSource(inner: env),
                          options: SessionOptions(agent: testAgentSettings()))
    let outcome = await session.run(task: "type hello", runAnyway: true)
    #expect(outcome == .failed(Session.noFocusSource))
    let typed = await env.recording?.commands ?? []
    #expect(typed.isEmpty, "nothing was typed")
    #expect(Session.noFocusSource == "Second Hand cannot read which element has keyboard focus, so it does not start: it would not know where its typing goes.")
}

@Test(.timeLimit(.minutes(1)))
func aLiveRunWithoutAFocusSourceDoesNotStartInTheCLI() async {
    let log = Lines(), out = Lines()
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { out.add($0) })
    var args = RunArguments(task: "type hello", setup: "fast")
    args.runAnyway = true
    let code = await r.run(args, environment: LiveWithoutFocusSource(inner: FakeEnvironment(turns: [[.action("done\n")]])))
    #expect(code != 0)
    #expect((log.all + out.all).contains { $0.contains(Session.noFocusSource) }, "\(out.all)")
}

@Test(.timeLimit(.minutes(1)))
func aScriptedRunWithoutAFocusSourceStillRuns() async {
    let session = makeSession(FakeEnvironment(turns: [[.action("done \"ok\"\n")]]))
    #expect(await session.run(task: "x") == .done(summary: "ok", verified: nil), "tests and scripts are not live")
}

// MARK: - 3. "Focus moved, so I looked again."

@Test func theLoopsFocusReceiptIsTheOneThePillReads() {
    #expect(AgentLoop.focusMoved == LoopWording.focusMovedReason)
    #expect(LoopWording.lookAgain(.failed(reason: AgentLoop.focusMoved)) == .focusMoved)
    #expect(LoopWording.lookAgain(.failed(reason: LoopWording.notRun + LoopWording.droppedBecause + AgentLoop.lookedAgain)) == .focusMoved)
    #expect(LookAgainReason.focusMoved.line == AgentLoop.focusMoved)
}

// MARK: - 4. A send asks with its reason, in a browser and in an app family

@Test func aSendInABrowserOrAMessagingFamilyAsksWithItsReason() {
    let policy = DefaultSafetyPolicy()
    let enter = ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "key return", command: .key([KeyChord([], .named(.return))]))
    let browser = policy.review(enter, context: ActionContext(frontmostBundleID: "com.google.Chrome"),
                                focus: FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", placeholder: "Write a message"))
    let family = policy.review(enter, context: ActionContext(frontmostBundleID: "com.hnc.DiscordPTB"),
                               focus: FocusFacts(bundleID: "com.hnc.DiscordPTB", role: "AXTextArea"))
    for (verdict, app) in [(browser, "Chrome"), (family, "Discord")] {
        guard case .confirm(let reason) = verdict else {
            Issue.record("\(app): \(verdict)")
            continue
        }
        #expect(reason == "This would send what is typed in \(app).")
        // The pill shows the reason as it is.
        var h = HUDState(task: "t")
        h.apply(.promptRequest(PromptRequest(id: PromptID(), prompt: .confirm(reason))))
        #expect(h.mode == .waiting(.confirm(reason)))
    }
}

// MARK: - open-app in the pill

@Test func openAppReadsAsAStepAndItsFailuresInPlainWords() {
    // The loop's own words, read back.
    #expect(LoopWording.openAppFailure(AgentLoop.noSuchApp("Notez")) == "No app named Notez is installed.")
    #expect(LoopWording.openAppFailure(AgentLoop.couldNotOpen("Notes")) == "Notes could not be opened.")
    #expect(LoopWording.openAppFailure(AgentLoop.didNotComeToFront("Notes")) == "Notes did not come to the front.")
    #expect(LoopWording.openAppFailure(AgentLoop.protectedApp("com.apple.keychainaccess"))
        == "com.apple.keychainaccess is protected; Second Hand does not operate it.")
    #expect(LoopWording.openAppFailure("not run: something else") == nil)
    #expect(AgentLoop.opened("Notes") == "Opened Notes." && AgentLoop.alreadyInFront("Notes") == "Notes was already in front.")

    let open = ParsedCommand(seq: 0, frame: nil, sourceLine: Command.openApp("Notes").line, command: .openApp("Notes"))
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.command(open))
    #expect(h.subtitle == "Opening Notes")
    h.apply(.receipt(Receipt(seq: 4, outcome: .ok, startedAt: .now(), finishedAt: .now())))
    h.apply(.stepDone(AgentLoop.opened("Notes")))
    #expect(h.subtitle == "Opened Notes." && h.warning == nil, "success is a normal step line")
    #expect(HUDState.shows(.stepDone(AgentLoop.alreadyInFront("Notes"))))
    #expect(!HUDState.shows(.receipt(Receipt(seq: 4, outcome: .ok, startedAt: .now(), finishedAt: .now()))),
            "an ok receipt says nothing: the step line does")

    for (outcome, line) in [(ReceiptOutcome.failed(reason: AgentLoop.didNotComeToFront("Notes")), "Notes did not come to the front."),
                            (.failed(reason: AgentLoop.noSuchApp("Notez")), "No app named Notez is installed."),
                            (.failed(reason: AgentLoop.couldNotOpen("Notes")), "Notes could not be opened."),
                            (.failed(reason: AgentLoop.refusedApp("Notes", .notInApplicationsFolder)),
                             "Notes is not in an Applications folder, so it was not opened."),
                            (.failed(reason: AgentLoop.refusedApp("Notes", .quarantined)),
                             "Notes was downloaded and has not been opened by the person yet, so it was not opened."),
                            (.blocked(reason: AgentLoop.protectedApp("com.apple.Terminal")),
                             "com.apple.Terminal is protected; Second Hand does not operate it."),
                            (.blocked(reason: AgentLoop.protectedApp("Second Hand")), "Second Hand is protected; Second Hand does not operate it.")] {
        let r = Receipt(seq: 4, outcome: outcome, startedAt: .now(), finishedAt: .now())
        #expect(HUDState.shows(.receipt(r)), "\(line) reaches the pill")
        var failed = HUDState(task: "t")
        failed.apply(.started(task: "t"))
        failed.apply(.command(open))
        failed.apply(.receipt(r))
        #expect(failed.warning == line)
    }
    // The same words on another command's receipt are not open-app's to say.
    var click = HUDState(task: "t")
    click.apply(.command(ParsedCommand(seq: 5, frame: FrameID(1), sourceLine: "click 1,1", command: .click(at: ActionPoint(1, 1), button: .left, count: 1))))
    click.apply(.receipt(Receipt(seq: 5, outcome: .blocked(reason: AgentLoop.protectedApp("com.apple.Terminal")), startedAt: .now(), finishedAt: .now())))
    #expect(click.warning == nil)
    var interrupted = HUDState(task: "t")
    interrupted.apply(.command(open))
    interrupted.apply(.receipt(Receipt(seq: 4, outcome: .interrupted, startedAt: .now(), finishedAt: .now())))
    #expect(interrupted.warning == nil && interrupted.subtitle == "Opening Notes", "the takeover pause says it")
    #expect(CLIRunner.line(for: .stepDone("Opened Notes.")) == "  Opened Notes.")
    #expect(CLIRunner.line(for: .command(open)) == "  > open-app \"Notes\"")
}

/// Installed apps for `open-app`, and which one is in front.
private actor FakeLauncher: ActionContextProvider, TargetIdentifying, AppLauncher {
    let installed: [LaunchableApp]
    var front: String?
    var opens = 0
    let opensOK: Bool
    init(_ installed: [LaunchableApp], front: String? = nil, opensOK: Bool = true) {
        self.installed = installed
        self.front = front
        self.opensOK = opensOK
    }
    func context(at screenPoint: CGPoint?) async -> ActionContext { ActionContext(frontmostBundleID: front) }
    func identity(at point: CGPoint?) async -> TargetIdentity? { nil }
    func related(_ a: TargetToken, _ b: TargetToken) async -> Bool? { nil }
    func apps(named name: String) async -> [LaunchableApp] {
        installed.filter { $0.name.lowercased() == name.lowercased() || $0.bundleID == name }
    }
    func open(_ app: LaunchableApp) async -> Bool {
        opens += 1
        if opensOK { front = app.bundleID }
        return opensOK
    }
    func isInFront(_ app: LaunchableApp) async -> Bool { front == app.bundleID }
}

private struct WithLauncher: SessionEnvironment {
    let inner: FakeEnvironment
    let launcher: FakeLauncher
    func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        var c = try await inner.makeComponents(for: setup)
        c.context = launcher
        return c
    }
}

/// Runs `open-app "Notes"` then `done`, and returns what the session said.
private func runOpenApp(_ launcher: FakeLauncher, name: String = "Notes") async -> (events: [SessionEvent], hud: HUDState) {
    let env = FakeEnvironment(turns: [[.action(Command.openApp(name).line + "\n")], [.action("done \"ok\"\n")]])
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: WithLauncher(inner: env, launcher: launcher),
                          options: SessionOptions(agent: testAgentSettings()))
    let rec = EventRecorder(session)
    _ = await session.run(task: "open notes")
    _ = await rec.waitUntilFinished()
    let events = await rec.events
    var h = HUDState(task: "open notes")
    for e in events where e.tag != "finished" && HUDState.shows(e) { h.apply(e) }
    return (events, h)
}

private let notes = LaunchableApp(name: "Notes", bundleID: "com.apple.Notes", path: "/System/Applications/Notes.app")

@Test(.timeLimit(.minutes(1)))
func openAppInARunShowsItsStepAndTheLoopsOwnNote() async {
    let started = await runOpenApp(FakeLauncher([notes]))
    let commands = started.events.compactMap { e -> Command? in if case .command(let c) = e { c.command } else { nil } }
    #expect(commands == [.openApp("Notes")], "the step is reported like any other command")
    #expect(started.events.contains(.stepDone("Opened Notes.")))

    let front = await runOpenApp(FakeLauncher([notes], front: "com.apple.Notes"))
    #expect(front.events.contains(.stepDone("Notes was already in front.")))
    #expect(!front.events.contains(.stepDone("Opened Notes.")))

    let missing = await runOpenApp(FakeLauncher([notes]), name: "Notez")
    #expect(!missing.events.contains { $0.tag == "stepDone" })
    let warnings = missing.events.compactMap { e -> String? in if case .receipt(let r) = e { LoopWording.openAppFailure(r) } else { nil } }
    #expect(warnings == ["No app named Notez is installed."])

    let stuck = await runOpenApp(FakeLauncher([notes], opensOK: false))
    let stuckWarnings = stuck.events.compactMap { e -> String? in if case .receipt(let r) = e { LoopWording.openAppFailure(r) } else { nil } }
    #expect(stuckWarnings == ["Notes could not be opened."])
}

private struct LiveWithoutLauncher: SessionEnvironment {
    let inner: FakeEnvironment
    func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        var c = try await inner.makeComponents(for: setup)
        c.live = true
        c.context = FocusOnly()
        return c
    }
}

/// A focus source that opens no apps.
private struct FocusOnly: ActionContextProvider, TargetIdentifying {
    func context(at screenPoint: CGPoint?) async -> ActionContext { ActionContext() }
    func identity(at point: CGPoint?) async -> TargetIdentity? { nil }
    func related(_ a: TargetToken, _ b: TargetToken) async -> Bool? { nil }
}

@Test(.timeLimit(.minutes(1)))
func aLiveRunWithoutALauncherDoesNotStart() async {
    let env = FakeEnvironment(turns: [[.action("done\n")]])
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: LiveWithoutLauncher(inner: env),
                          options: SessionOptions(agent: testAgentSettings()))
    #expect(await session.run(task: "x", runAnyway: true) == .failed(Session.noLauncher))
}

// MARK: - Blocked apps in Settings match the policy

@Test func theBlockedAppsFooterSaysWhatThePolicyAlwaysProtects() {
    // A custom list adds to the protected apps; it never takes Terminal off.
    let policy = LiveConfiguration(catalog: TestCatalog.catalog, blockedBundleIDs: ["com.example.bank"]).safetyPolicy
    for id in ["com.apple.keychainaccess", "com.1password.1password", "com.apple.ScriptEditor2", "com.apple.Automator",
               "com.apple.installer", "com.apple.loginwindow", "com.apple.Terminal", "com.googlecode.iterm2", "com.example.bank",
               "COM.APPLE.TERMINAL"] {
        #expect(policy.isProtected(id), "\(id)")
    }
    for words in ["Password managers", "Keychain Access", "Script Editor", "Automator", "the installer", "the login window",
                  "every terminal", "privacy panes of System Settings", "opens"] {
        #expect(BlockedAppsCopy.footer.contains(words), "\(words)")
    }
    #expect(BlockedAppsCopy.adding("COM.EXAMPLE.BANK", to: ["com.example.bank"]) == ["com.example.bank"], "the policy ignores case")
    #expect(BlockedAppsCopy.adding(" com.example.mail ", to: ["com.example.bank"]) == ["com.example.bank", "com.example.mail"])
}
