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
