import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandTesting
import Synchronization
import Testing
@testable import SecondHandRuntime

// Starting while the user talks, through voice and a real session built from fakes
// (docs/agent-loop.md, "Starting while the user talks"): the warm session of a setup without a
// planner opens the app the words name and sends the first model turn on a stable draft, and the
// speech still going on is never a barge-in.

/// A desk the session's context reads: TextEdit in front; Slack can be opened.
private final class Desk: ActionContextProvider, TargetIdentifying, AppLauncher, @unchecked Sendable {
    private let front = Mutex<Int32>(41)
    private let opened = Mutex<[String]>([])
    let slack = LaunchableApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", path: "/Applications/Slack.app")
    var opens: [String] { opened.withLock { $0 } }
    var frontPID: Int32 { front.withLock { $0 } }

    func context(at screenPoint: CGPoint?) async -> ActionContext { ActionContext(frontmostBundleID: "com.apple.TextEdit") }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        let f = front.withLock { $0 }
        return TargetIdentity(pid: f, frontmostPID: f, element: TargetToken("\(f)-focus"), window: TargetToken("\(f)-window"), appName: "App \(f)",
                              roleDescription: "text area", bundleID: f == 50 ? slack.bundleID : "com.apple.TextEdit", role: "AXTextArea",
                              takesText: true)
    }

    func appFacts(pid: Int32) async -> AppFacts? { AppFacts(name: "App \(pid)", isRegular: true, focusedWindowFrame: CGRect(x: 0, y: 0, width: 800, height: 600)) }
    func apps(named name: String) async -> [LaunchableApp] { name.caseInsensitiveCompare("Slack") == .orderedSame ? [slack] : [] }
    func candidates(named name: String) async -> [LaunchableApp] { await apps(named: name) }
    func reuse(_ found: [LaunchableApp], named name: String) async -> [LaunchableApp] { found }
    func open(_ app: LaunchableApp) async -> Bool {
        opened.withLock { $0.append(app.name) }
        front.withLock { $0 = 50 }
        return true
    }
    func isInFront(_ app: LaunchableApp) async -> Bool { front.withLock { $0 } == 50 }
}

/// Emits `events` and waits until the controller has handled everything the source sent.
private func deliver(_ events: [VoiceEvent], to source: FakeVoiceSource, _ c: VoiceController) async {
    for e in events { await source.emit(e) }
    let sent = await source.emittedCount
    _ = await eventually { await c.handledCount >= sent }
}

/// How the run the voice commit started ended (nil: not yet).
private final class Ran: Sendable {
    private let outcome = Mutex<SessionOutcome?>(nil)
    var value: SessionOutcome? { outcome.withLock { $0 } }
    func set(_ o: SessionOutcome) { outcome.withLock { $0 = o } }
}

/// A controller whose warm session is `session` and whose commit runs it.
private func voice(for session: Session, outcome: Ran) -> (FakeVoiceSource, VoiceController) {
    let source = FakeVoiceSource()
    let c = VoiceController(source: source, hooks: VoiceHooks(
        commit: { task in outcome.set(await session.run(task: task)) },
        warm: { await session.warmUp() ? session : nil }))
    return (source, c)
}

@Test func aMeterCanTakeATurnBackOnlyWhenTheSessionItWrapsCan() {
    let meter = UsageMeter()
    let plain = FailingSession(error: Boom())
    #expect(!MeteredModelSession(plain, role: .actor, meter: meter).canRetract, "a session that cannot")
    let twice = MeteredModelSession(MeteredModelSession(plain, role: .actor, meter: meter), role: .actor, meter: meter)
    #expect(!twice.canRetract, "a meter around a meter around one that cannot")
    let scripted = ScriptedModelSession(turns: [])
    #expect(MeteredModelSession(MeteredModelSession(scripted, role: .actor, meter: meter), role: .actor, meter: meter).canRetract)
}

@Suite(.serialized)
struct EarlyStartSessionTests {
    @Test(.timeLimit(.minutes(3)))
    func aWarmSessionWithoutAPlannerSendsTheFirstTurnOnAPauseAndTakesIt() async throws {
        let env = FakeEnvironment(turns: [[.action("click 10,10\n")], [.action("done \"clicked\"\n")]])
        let session = makeSession(env)
        let rec = EventRecorder(session)
        let outcome = Ran()
        let (source, c) = voice(for: session, outcome: outcome)
        await c.startListening()
        await deliver([.speechStarted, .draft(VoiceDraft(volatile: "click the blue button")), .stableDraft("click the blue button")], to: source, c)
        #expect(await eventually { await env.actor.sentInputs.count == 1 }, "the first turn went out while the user still talks")
        #expect(await eventually { await env.actor.turnFinishedAt.count == 1 })
        #expect(await env.recording?.records.isEmpty == true, "its click is held")
        await deliver([.utteranceEnded(Utterance(text: "Click the blue button."))], to: source, c)
        #expect(outcome.value == .done(summary: "clicked", verified: nil))
        #expect(await env.actor.sentInputs.count == 2, "the early turn was the request's first: no second call for it")
        #expect(await env.actor.retractCount == 0)
        #expect(await env.recording?.commands.map(\.command) == [.click(at: ActionPoint(10, 10), button: .left, count: 1)])
        #expect(await rec.waitUntilFinished())
        #expect(await !rec.events.contains(.state(.waitingForUser(.speech))), "the speech was never a barge-in")
        #expect(env.makeCount == 1)
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)))
    func otherFinalWordsTakeTheEarlyTurnBackOutOfTheModelsHistory() async throws {
        let env = FakeEnvironment(turns: [[.action("click 10,10\n")], [.action("done \"searched\"\n")]])
        let session = makeSession(env)
        let outcome = Ran()
        let (source, c) = voice(for: session, outcome: outcome)
        await c.startListening()
        await deliver([.speechStarted, .stableDraft("click the blue")], to: source, c)
        #expect(await eventually { await env.actor.sentInputs.count == 1 })
        await deliver([.utteranceEnded(Utterance(text: "search for the blue report"))], to: source, c)
        #expect(outcome.value == .done(summary: "searched", verified: nil))
        #expect(await env.actor.retractCount == 1)
        #expect(await env.actor.history.map(\.userText) == ["search for the blue report"])
        #expect(await env.recording?.records.isEmpty == true)
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)))
    func theNamedAppOpensBeforeTheUtteranceEndsAndTheModelIsTold() async throws {
        let desk = Desk()
        let env = FakeEnvironment(turns: [[.action("done \"searched\"\n")]])
        env.context = desk
        var agent = testAgentSettings()
        agent.quickRequests = true
        let session = makeSession(env, agent: agent)
        let rec = EventRecorder(session)
        let outcome = Ran()
        let (source, c) = voice(for: session, outcome: outcome)
        await c.startListening()
        await deliver([.speechStarted, .draft(VoiceDraft(volatile: "open Slack")), .draft(VoiceDraft(volatile: "open Slack and search"))], to: source, c)
        #expect(await eventually { desk.opens == ["Slack"] }, "opened while the user still talks")
        #expect(outcome.value == nil, "the request has not started")
        await deliver([.utteranceEnded(Utterance(text: "Open Slack and search for Clay."))], to: source, c)
        #expect(outcome.value == .done(summary: "searched", verified: nil))
        #expect(desk.opens == ["Slack"], "once")
        let first = try #require(await env.actor.sentInputs.first)
        #expect(first.notes.contains(.text(EarlyStart.openedNote(AgentLoop.opened("Slack")))), "\(first.notes)")
        #expect(await rec.waitUntilFinished())
        #expect(await !rec.events.contains(.state(.waitingForUser(.speech))), "the speech was never a barge-in")
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)))
    func endingAWaitingSessionWithAnEarlyCallOpenTakesItBack() async {
        let env = FakeEnvironment(turns: [[.action("done \"first\"\n")], [.action("click 10,10\n", after: .seconds(20))]])
        var agent = testAgentSettings()
        agent.staysOpenAfterDone = true
        let session = makeSession(env, agent: agent)
        let rec = EventRecorder(session)
        let source = FakeVoiceSource()
        let c = VoiceController(source: source)
        await c.attach(session)
        await c.startListening()
        let run = Task { await session.run(task: "type the date") }
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        await deliver([.speechStarted, .stableDraft("click the blue button")], to: source, c)
        #expect(await eventually { await env.actor.sentInputs.count == 2 }, "the next request's first turn went out early")
        await session.stop() // waiting for the next request: the session ends, as done
        #expect(await run.value == .done(summary: "first", verified: nil))
        #expect(await eventually { await env.actor.retractCount == 1 }, "taken back")
        #expect(await env.actor.history.map(\.userText) == ["type the date"])
        #expect(await env.recording?.records.isEmpty == true)
        #expect(await rec.waitUntilFinished())
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)))
    func closingTheBarMidSentenceTakesTheEarlyTurnBack() async {
        let env = FakeEnvironment(turns: [[.action("click 10,10\n", after: .seconds(20))]])
        let session = makeSession(env)
        let outcome = Ran()
        let (source, c) = voice(for: session, outcome: outcome)
        await c.startListening()
        await deliver([.speechStarted, .stableDraft("click the blue button")], to: source, c)
        #expect(await eventually { await env.actor.sentInputs.count == 1 })
        await session.discard()
        #expect(await env.actor.retractCount == 1)
        #expect(await env.actor.history.isEmpty)
        #expect(await env.recording?.records.isEmpty == true)
        await c.close()
    }
}
