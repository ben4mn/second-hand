import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandTesting
import Synchronization
import Testing
@testable import SecondHandRuntime

// Quick requests outside the loop: the CLI's flag and trace, the app's hidden setting, and
// the session's events (docs/agent-loop.md, "Quick requests").

@Test func noQuickSendsEveryRequestToTheModel() throws {
    guard case .run(let plain) = try CLIParser.parse(["run", "open Slack", "--setup", "s"]) else { Issue.record("expected run"); return }
    guard case .run(let off) = try CLIParser.parse(["run", "open Slack", "--setup", "s", "--no-quick"]) else { Issue.record("expected run"); return }
    #expect(plain.quickRequests)
    #expect(CLIRunner.agentSettings(plain).quickRequests, "on by default")
    #expect(!off.quickRequests)
    #expect(!CLIRunner.agentSettings(off).quickRequests)
    #expect(CLIParser.usage.contains("[--no-quick]"))
    #expect(CLIParser.usage.contains("--no-quick sends every request to the model."))
}

@Test func theTraceMarksTheStepAsNeedingNoModelCall() {
    #expect(CLIRunner.line(for: .quickRequest(turn: 1)) == "turn 1 (quick request, no model call)")
    #expect(CLIRunner.line(for: .turnStarted(1)) == "turn 1")
    #expect(SessionEvent.quickRequest(turn: 1).tag == "quickRequest")
}

@Test func theHiddenSettingIsOnByDefaultAndReachesTheLoop() throws {
    let d = AppSettings()
    #expect(d.quickRequests)
    #expect(d.agentSettings(for: TestCatalog.fastSetup).quickRequests)
    var off = AppSettings()
    off.quickRequests = false
    #expect(!off.agentSettings(for: TestCatalog.fastSetup).quickRequests)
    let saved = try JSONEncoder().encode(off)
    #expect(try JSONDecoder().decode(AppSettings.self, from: saved).quickRequests == false, "it is saved")
    let older = try JSONDecoder().decode(AppSettings.self, from: Data("{\"presetID\":\"fast\"}".utf8))
    #expect(older.quickRequests, "settings saved before it existed load with it on")
}

@Suite(.serialized)
struct QuickRequestSessionTests {
    @Test(.timeLimit(.minutes(3)))
    func aQuickRequestRunsInTheSessionWithNoModelCall() async {
        let env = FakeEnvironment(turns: [])
        var s = testAgentSettings()
        s.quickRequests = true
        let session = makeSession(env, agent: s)
        let rec = EventRecorder(session)
        #expect(await session.run(task: "press return") == .done(summary: "Pressed Return.", verified: nil))
        #expect(await rec.waitUntilFinished())
        let events = await rec.events
        #expect(events.contains(.quickRequest(turn: 1)))
        #expect(!events.contains(.turnStarted(1)), "no model turn")
        #expect(await env.actor.sentInputs.isEmpty, "no model call")
        #expect(await env.recording?.commands.map(\.command) == [.key([KeyChord([], .named(.return))])])
    }

    @Test(.timeLimit(.minutes(3)))
    func withTheOptionOffTheSameRequestGoesToTheModel() async {
        let env = FakeEnvironment(turns: [[.action("key return\n")], [.action("done \"pressed\"\n")]])
        var s = testAgentSettings()
        s.quickRequests = false
        let session = makeSession(env, agent: s)
        #expect(await session.run(task: "press return") == .done(summary: "pressed", verified: nil))
        #expect(await env.actor.sentInputs.count == 2)
    }
}

/// The first spoken request of a session: the voice hook gets the utterance with its timing,
/// so the session's first timing line can carry it.
@Test(.timeLimit(.minutes(1)))
func aSpokenTaskReachesTheHookWithItsUtterance() async {
    let source = FakeVoiceSource()
    let got = Calls()
    let c = VoiceController(source: source, hooks: VoiceHooks(
        commit: { text in got.add("commit:\(text)") },
        commitSpoken: { text, u in got.add("spoken:\(text):\(u.lastWordsAt?.nanoseconds ?? 0):\(u.endPauseMs ?? 0)") }))
    await c.startListening()
    let words = MonotonicInstant(nanoseconds: 123_000_000)
    await source.emit(.speechStarted)
    await source.emit(.utteranceEnded(Utterance(text: "open notes", lastWordsAt: words, endPauseMs: 800)))
    let sent = await source.emittedCount
    #expect(await eventually { await c.handledCount >= sent })
    #expect(got.all == ["spoken:open notes:123000000:800"])
    await c.close()
}

/// What the hooks were asked to do.
private final class Calls: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ s: String) { items.withLock { $0.append(s) } }
    var all: [String] { items.withLock { $0 } }
}
