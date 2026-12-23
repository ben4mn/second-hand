import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import SecondHandVoice
import Synchronization
import Testing
@testable import SecondHandRuntime

// Voice in the runtime: the routing rules (pure), the controller with a fake target,
// and the controller driving real sessions built from fakes.

private let chunk = AudioChunk(pcm: Data([1, 0, 2, 0]), sampleRate: 16_000)
private let on = VoiceOptions()

// MARK: - Routing rules

@Test func idleUtterancesStartATask() {
    let said = VoiceEvent.utteranceEnded(Utterance(text: "open notes"))
    #expect(VoiceRouting.actions(for: said, mode: .idle, liveAudio: false, options: on) == [.startTask("open notes")])
    var off = on
    off.runWhenUserStopsTalking = false
    #expect(VoiceRouting.actions(for: said, mode: .idle, liveAudio: false, options: off).isEmpty, "the text waits in the command bar")
    #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "")), mode: .idle, liveAudio: false, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "Cancel.", isStopCommand: true)), mode: .idle, liveAudio: false, options: on)
            == [.cancelDraft])
    #expect(VoiceRouting.actions(for: .speechStarted, mode: .idle, liveAudio: false, options: on).isEmpty)
}

@Test func theWordsSoFarGoToTheSessionOnlyWhileIdle() {
    let stable = VoiceEvent.stableDraft("open notes and type")
    #expect(VoiceRouting.actions(for: stable, mode: .idle, liveAudio: false, options: on) == [.earlyWords("open notes and type", stable: true)])
    let draft = VoiceEvent.draft(VoiceDraft(finalized: "open notes", volatile: "and type"))
    #expect(VoiceRouting.actions(for: draft, mode: .idle, liveAudio: false, options: on) == [.earlyWords("open notes and type", stable: false)])
    #expect(VoiceRouting.actions(for: .draft(VoiceDraft()), mode: .idle, liveAudio: false, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: stable, mode: .running(.acting), liveAudio: false, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: draft, mode: .running(.acting), liveAudio: false, options: on).isEmpty)
    var off = on
    off.planAhead = false
    #expect(VoiceRouting.actions(for: stable, mode: .idle, liveAudio: false, options: off).isEmpty, "the setting off: as before it existed")
    #expect(VoiceRouting.actions(for: draft, mode: .idle, liveAudio: false, options: off).isEmpty)
    var waitsForRun = on
    waitsForRun.runWhenUserStopsTalking = false
    #expect(VoiceRouting.actions(for: stable, mode: .idle, liveAudio: false, options: waitsForRun) == [.planAhead("open notes and type")],
            "a request that waits for Run opens nothing early; a planner still plans")
    #expect(VoiceRouting.actions(for: draft, mode: .idle, liveAudio: false, options: waitsForRun).isEmpty)
}

@Test(arguments: [AgentState.thinking, .acting])
func speechBargesInOnAWorkingAgent(state: AgentState) {
    #expect(VoiceRouting.actions(for: .speechStarted, mode: .running(state), liveAudio: false, options: on) == [.bargeIn])
    let u = Utterance(text: "use the blue one")
    #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .running(state), liveAudio: false, options: on) == [.finishSpeech(u)])
    let noise = Utterance(text: "")
    #expect(VoiceRouting.actions(for: .utteranceEnded(noise), mode: .running(state), liveAudio: false, options: on) == [.finishSpeech(noise)],
            "noise lets the agent resume")
}

@Test func runningUtterancesFollowTheAgentsState() {
    let u = Utterance(text: "Desktop")
    let stop = Utterance(text: "stop", isStopCommand: true)
    #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .running(.waitingForUser(.speech)), liveAudio: false, options: on) == [.finishSpeech(u)])
    #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .running(.waitingForUser(.question("Which folder?"))), liveAudio: false, options: on)
            == [.answer("Desktop")], "speech answers a question")
    #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .running(.waitingForUser(.confirmation("Send?"))), liveAudio: false, options: on).isEmpty,
            "a confirmation is never given by voice")
    #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .running(.paused(.userInterrupt(.mouse))), liveAudio: false, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: .speechStarted, mode: .running(.waitingForUser(.question("?"))), liveAudio: false, options: on).isEmpty)
    for state in [AgentState.thinking, .acting, .waitingForUser(.confirmation("Send?")), .paused(.error("x")), .idle] {
        #expect(VoiceRouting.actions(for: .utteranceEnded(stop), mode: .running(state), liveAudio: false, options: on) == [.stopTask], "\(state)")
    }
}

@Test func liveAudioSessionsHearTheMicrophoneAndTranscriptsAreCaptionsOnly() {
    #expect(VoiceRouting.actions(for: .audio(chunk), mode: .running(.acting), liveAudio: true, options: on) == [.pushAudio])
    #expect(VoiceRouting.actions(for: .audio(chunk), mode: .running(.acting), liveAudio: false, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: .audio(chunk), mode: .idle, liveAudio: true, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: .speechStarted, mode: .running(.acting), liveAudio: true, options: on).isEmpty, "the live model hears it itself")
    #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "open mail")), mode: .running(.acting), liveAudio: true, options: on).isEmpty)
    #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "stop", isStopCommand: true)), mode: .running(.acting), liveAudio: true, options: on)
            == [.stopTask], "stop stays a local command")
}

@Test func otherEventsDoNothing() {
    for e in [VoiceEvent.level(0.5), .listening(true), .availability(.ready), .error("e")] {
        for mode in [VoiceMode.idle, .running(.acting)] {
            #expect(VoiceRouting.actions(for: e, mode: mode, liveAudio: false, options: on).isEmpty)
        }
    }
}

// MARK: - Controller with a fake target

/// Records what the controller asks of it.
actor FakeVoiceTarget: VoiceTarget {
    var mode: VoiceMode
    let live: Bool
    private(set) var calls: [String] = []
    private(set) var noted: [VoiceEvent] = []
    private(set) var pushed: [AudioChunk] = []

    init(mode: VoiceMode, live: Bool = false) {
        self.mode = mode
        self.live = live
    }

    func setMode(_ m: VoiceMode) { mode = m }
    func voiceMode() -> VoiceMode { mode }
    func takesLiveAudio() -> Bool { live }
    func pushAudio(_ chunk: AudioChunk) { pushed.append(chunk) }
    func userStartedSpeaking() { calls.append("started") }
    func userFinishedSpeaking(_ utterance: Utterance) { calls.append("finished:\(utterance.text)") }
    func prepare(draft: String) { calls.append("prepare:\(draft)") }
    /// Off by default: the protocol's own `hear` (a stable draft plans ahead).
    var recordsHearing = false
    func setRecordsHearing(_ on: Bool) { recordsHearing = on }
    func hear(draft: String, stable: Bool) async {
        if recordsHearing { calls.append("hear:\(stable ? "stable" : "words"):\(draft)") } else if stable { prepare(draft: draft) }
    }
    func answer(_ text: String) { calls.append("answer:\(text)") }
    var question: PromptID?
    func setQuestion(_ id: PromptID?) { question = id }
    func pendingQuestionID() -> PromptID? { question }
    func answer(id: PromptID, text: String, source: AnswerSource) -> AnswerResult {
        calls.append("answer:\(id == question ? "pending" : "other"):\(source.rawValue):\(text)")
        return id == question ? .accepted : .notPending
    }
    func stop() { calls.append("stop") }
    func discard() { calls.append("discard") }
    func noteVoice(_ event: VoiceEvent) { noted.append(event) }
}

/// What the hooks were asked to do.
final class HookLog: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ s: String) { items.withLock { $0.append(s) } }
    var all: [String] { items.withLock { $0 } }
}

private func controller(_ source: FakeVoiceSource, options: VoiceOptions = VoiceOptions(), log: HookLog = HookLog(),
                        warm: (any VoiceTarget)? = nil) -> VoiceController {
    VoiceController(source: source, options: options, hooks: VoiceHooks(
        commit: { log.add("commit:\($0)") },
        warm: { log.add("warm"); return warm },
        cancelDraft: { log.add("cancel") }))
}

/// Emits `events` and waits until the controller has handled everything the source sent.
private func deliver(_ events: [VoiceEvent], to source: FakeVoiceSource, _ c: VoiceController) async {
    for e in events { await source.emit(e) }
    let sent = await source.emittedCount
    _ = await eventually { await c.handledCount >= sent }
}

@Test(.timeLimit(.minutes(1)))
func idleCommitGoesToTheHook() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let c = controller(source, log: log)
    await c.startListening()
    #expect(await source.isListening)
    await deliver([.speechStarted, .draft(VoiceDraft(volatile: "open notes")), .utteranceEnded(Utterance(text: "open notes"))], to: source, c)
    #expect(log.all == ["warm", "commit:open notes"], "words that open an app ask for a session to start in (here none)")
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func planningAheadWarmsOneSessionAndReusesIt() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let warm = FakeVoiceTarget(mode: .idle)
    let c = controller(source, log: log, warm: warm)
    await c.startListening()
    await deliver([.speechStarted, .stableDraft("open notes"), .stableDraft("open notes and type milk")], to: source, c)
    #expect(log.all == ["warm"], "one warm session")
    #expect(await warm.calls == ["prepare:open notes", "prepare:open notes and type milk"])
    await deliver([.utteranceEnded(Utterance(text: "Cancel", isStopCommand: true))], to: source, c)
    #expect(await warm.calls.last == "discard", "cancel drops the warm session")
    #expect(log.all == ["warm", "cancel"])
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func theWordsSoFarWarmASessionOnlyForAnAppToOpenOrAPause() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let warm = FakeVoiceTarget(mode: .idle)
    await warm.setRecordsHearing(true)
    let c = controller(source, log: log, warm: warm)
    await c.startListening()
    await deliver([.speechStarted, .draft(VoiceDraft(volatile: "search for")), .draft(VoiceDraft(volatile: "search for the"))], to: source, c)
    #expect(log.all.isEmpty, "words that open no app build no session")
    await deliver([.draft(VoiceDraft(volatile: "open Sl")), .draft(VoiceDraft(volatile: "open Slack and search"))], to: source, c)
    #expect(log.all == ["warm"], "one session, as soon as the words begin with a verb that opens an app")
    #expect(await warm.calls == ["hear:words:open Sl", "hear:words:open Slack and search"])
    await deliver([.stableDraft("open Slack and search for Clay"), .utteranceEnded(Utterance(text: "open Slack and search for Clay"))], to: source, c)
    #expect(await warm.calls.last == "hear:stable:open Slack and search for Clay")
    #expect(log.all == ["warm", "commit:open Slack and search for Clay"])
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func aPauseWarmsASessionWhateverTheWords() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let warm = FakeVoiceTarget(mode: .idle)
    await warm.setRecordsHearing(true)
    let c = controller(source, log: log, warm: warm)
    await c.startListening()
    await deliver([.speechStarted, .draft(VoiceDraft(volatile: "search for the report")), .stableDraft("search for the report")], to: source, c)
    #expect(log.all == ["warm"])
    #expect(await warm.calls == ["hear:stable:search for the report"])
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func planWhileTalkingOffNeverWarmsOrPlans() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let warm = FakeVoiceTarget(mode: .idle)
    let c = controller(source, options: VoiceSettings(planWhileTalking: false).options, log: log, warm: warm)
    await c.startListening()
    await deliver([.speechStarted, .draft(VoiceDraft(volatile: "open the notes and")), .draft(VoiceDraft(volatile: "open the notes and sort")),
                   .stableDraft("open the notes"), .utteranceEnded(Utterance(text: "open the notes"))], to: source, c)
    #expect(log.all == ["commit:open the notes"], "no warm session: no capture, no early app, no model or planner call")
    #expect(await warm.calls.isEmpty)
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func aRunningTargetGetsBargeInAndCaptions() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let c = controller(source, log: log)
    let target = FakeVoiceTarget(mode: .running(.acting))
    await c.attach(target)
    await c.startListening()
    await deliver([.speechStarted, .level(0.4), .draft(VoiceDraft(volatile: "use blue")), .utteranceEnded(Utterance(text: "use blue"))], to: source, c)
    #expect(await target.calls == ["started", "finished:use blue"])
    #expect(await target.noted.contains(.level(0.4)))
    #expect(await target.noted.contains(.draft(VoiceDraft(volatile: "use blue"))))
    #expect(log.all.isEmpty, "no new task while one runs")
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func aLiveAudioTargetTurnsRawAudioOnAndGetsTheChunks() async {
    let source = FakeVoiceSource()
    let c = controller(source)
    let target = FakeVoiceTarget(mode: .running(.acting), live: true)
    await c.startListening()
    #expect(await source.rawAudio == false)
    await c.attach(target)
    #expect(await source.rawAudio == true)
    await deliver([.audio(chunk), .speechStarted, .utteranceEnded(Utterance(text: "open mail"))], to: source, c)
    #expect(await target.pushed == [chunk])
    #expect(await target.calls.isEmpty, "captions only: no barge-in, no text")
    #expect(await !target.noted.contains(.audio(chunk)), "audio is never shown")
    await c.attach(nil)
    #expect(await source.rawAudio == false)
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func aFinishedTargetIsDropped() async {
    let source = FakeVoiceSource()
    let log = HookLog()
    let c = controller(source, log: log)
    let target = FakeVoiceTarget(mode: .over)
    await c.attach(target)
    await c.startListening()
    await deliver([.utteranceEnded(Utterance(text: "open notes"))], to: source, c)
    #expect(log.all == ["commit:open notes"], "treated as idle")
    #expect(await target.calls.isEmpty)
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func updatesCarryEverythingButAudio() async {
    let source = FakeVoiceSource()
    let c = controller(source)
    let updates = c.updates
    await c.startListening()
    await deliver([.audio(chunk), .level(0.3), .utteranceEnded(Utterance(text: ""))], to: source, c)
    await c.close()
    var seen: [VoiceEvent] = []
    for await e in updates { seen.append(e) }
    #expect(seen == [.listening(true), .level(0.3), .utteranceEnded(Utterance(text: "")), .listening(false)])
}

@Test(.timeLimit(.minutes(1)))
func unavailableVoiceNeverListens() async {
    let source = FakeVoiceSource(availability: .needsNewerSystem)
    let c = controller(source)
    #expect(await c.checkAvailability() == .needsNewerSystem)
    await c.startListening()
    #expect(await !source.isListening)
    await c.close()
}

// MARK: - Controller driving real sessions

@Test(.timeLimit(.minutes(3)))
func speechBargesInOnARunningSessionAndContinuesTheTask() async throws {
    let env = FakeEnvironment(turns: [[.action("click 10,10\n"), .action("key return\n", after: .seconds(20)), .action("done\n")],
                                      [.action("done \"typed\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let source = FakeVoiceSource()
    let c = controller(source)
    await c.attach(session)
    await c.startListening()
    async let outcome = session.run(task: "click and press return")
    #expect(await rec.waitFor { if case .receipt(let r) = $0 { r.seq == 1 } else { false } } != nil)
    await source.emit(.speechStarted)
    #expect(await rec.waitFor { $0 == .state(.waitingForUser(.speech)) } != nil, "the agent stops and listens")
    await source.emit(.draft(VoiceDraft(volatile: "type hello instead")))
    await source.emit(.utteranceEnded(Utterance(text: "type hello instead")))
    #expect(await outcome == .done(summary: "typed", verified: nil))
    let second = try #require(await env.actor.sentInputs.dropFirst().first)
    #expect(second.userText == "type hello instead")
    #expect(second.notes.contains(.userInterrupted(.voice)))
    #expect(await env.recording?.commands.map(\.command) == [.click(at: ActionPoint(10, 10), button: .left, count: 1)])
    #expect(await rec.events.contains(.voice(.draft(VoiceDraft(volatile: "type hello instead")))), "captions reach the HUD")
    await c.close()
}

@Test(.timeLimit(.minutes(3)))
func sayingStopStopsARunningSession() async {
    let env = FakeEnvironment(turns: [[.action("click 10,10\n"), .action("done\n", after: .seconds(20))]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let source = FakeVoiceSource()
    let c = controller(source)
    await c.attach(session)
    async let outcome = session.run(task: "x")
    #expect(await rec.waitFor { if case .receipt = $0 { true } else { false } } != nil)
    await source.say("Stop.", isStopCommand: true)
    #expect(await outcome == .stopped)
    #expect(await env.log.calls.contains("releaseInput"))
    await c.close()
}

@Test(.timeLimit(.minutes(3)))
func aLiveAudioActorGetsTheMicrophoneAndNoTranscript() async throws {
    let env = FakeEnvironment(turns: [[.action("click 10,10\n"), .action("done \"heard\"\n", after: .milliseconds(800))], [.action("done \"heard\"\n")]],
                              actorCapabilities: ProviderCapabilities(liveAudioIn: true, preferredCoordinates: .pixels, maxImageLongSide: 1440))
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let source = FakeVoiceSource()
    let c = controller(source)
    await c.startListening()
    async let outcome = session.run(task: "listen to me")
    #expect(await rec.waitFor { if case .receipt = $0 { true } else { false } } != nil)
    await c.attach(session)
    #expect(await source.rawAudio, "raw PCM is turned on for the live session")
    await source.emit(.audio(chunk))
    await source.say("open mail instead")
    #expect(await eventually { await env.actor.pushedAudio == [chunk] })
    #expect(await outcome == .done(summary: "heard", verified: nil))
    #expect(await env.actor.sentInputs.allSatisfy { $0.userText != "open mail instead" }, "the transcript is not sent as text")
    #expect(await !rec.events.contains(.state(.waitingForUser(.speech))), "no local barge-in")
    await c.close()
}

@Test(.timeLimit(.minutes(3)))
func aTurnBasedActorGetsNoAudio() async {
    let env = FakeEnvironment(turns: [[.action("click 10,10\n"), .action("done\n", after: .milliseconds(300))], [.action("done\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let source = FakeVoiceSource()
    let c = controller(source)
    await c.attach(session)
    await c.startListening()
    async let outcome = session.run(task: "x")
    #expect(await rec.waitFor { if case .receipt = $0 { true } else { false } } != nil)
    await deliver([.audio(chunk)], to: source, c)
    _ = await outcome
    #expect(await env.actor.pushedAudio.isEmpty)
    #expect(await !source.rawAudio)
    await c.close()
}

@Test(.timeLimit(.minutes(3)))
func aStableDraftPlansAheadInAWarmSessionAndTheCommitReusesIt() async throws {
    let planner = ScriptedModelSession(turns: [[.action("1. Open TextEdit\n2. Type hello", after: .milliseconds(50))]])
    let env = FakeEnvironment(turns: [[.action("done \"typed\"\n")]], roles: [.planner: planner])
    var agent = testAgentSettings()
    agent.planning = .auto
    let session = makeSession(env, setup: ModelSetup(actor: TestCatalog.fast, planner: TestCatalog.fast), agent: agent)
    let rec = EventRecorder(session)
    let outcome = Mutex<SessionOutcome?>(nil)
    let source = FakeVoiceSource()
    let c = VoiceController(source: source, hooks: VoiceHooks(
        commit: { task in outcome.withLock { $0 = nil }; let o = await session.run(task: task); outcome.withLock { $0 = o } },
        warm: { await session.warmUp() ? session : nil }))
    await c.startListening()
    await deliver([.speechStarted, .stableDraft("open TextEdit and type hello")], to: source, c)
    #expect(await eventually { await planner.sentInputs.count == 1 }, "planned while the user still talks")
    // The run uses a plan that is ready when it starts (it never waits for one by default).
    #expect(await eventually { await planner.turnFinishedAt.count == 1 })
    #expect(await eventually { await session.isPlanReady }, "and the loop has it (a moment after the planner's turn ends)")
    #expect(await env.recording?.records.isEmpty == true, "no input before the utterance is committed")
    #expect(env.makeCount == 1)

    await deliver([.utteranceEnded(Utterance(text: "Open TextEdit and type hello."))], to: source, c)
    #expect(outcome.withLock { $0 } == .done(summary: "typed", verified: nil))
    #expect(await planner.sentInputs.count == 1, "the plan was reused")
    #expect(await env.actor.sentInputs.first?.notes.contains(.text("Plan:\n1. Open TextEdit\n2. Type hello")) == true)
    #expect(env.makeCount == 1, "the warm components ran the task")
    #expect(await rec.waitUntilFinished())
    await c.close()
}

// MARK: - Warm sessions

@Test(.timeLimit(.minutes(3)))
func aWarmSessionIsReadyBeforeTheTaskAndDiscardTearsItDown() async {
    let env = FakeEnvironment(turns: [])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    #expect(await session.warmUp())
    #expect(await session.warmUp(), "a second warm-up is a no-op")
    #expect(env.makeCount == 1)
    #expect(await env.log.calls == ["startCapture"])
    #expect(await session.voiceMode() == .idle)
    await session.discard()
    #expect(await session.voiceMode() == .over)
    #expect(await env.log.calls == ["startCapture", "releaseInput", "hideOverlay", "stopCapture", "closeAudit"])
    #expect(await rec.waitUntilFinished())
    #expect(await rec.tags == ["readiness", "preparing", "teardown", "finished"], "no task ran, so no latency")
    #expect(await rec.events.last == .finished(.stopped))
    #expect(await session.run(task: "x") == .failed("A session runs one task; create a new one"))
}

@Test(.timeLimit(.minutes(3)))
func aWarmSessionRunsWithItsComponents() async {
    let env = FakeEnvironment(turns: [[.action("done \"ok\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    #expect(await session.warmUp())
    #expect(await session.run(task: "x") == .done(summary: "ok", verified: nil))
    #expect(env.makeCount == 1)
    #expect(await rec.waitUntilFinished())
    let tags = await rec.tags
    #expect(tags.prefix(3) == ["readiness", "preparing", "started"])
    #expect(tags.filter { $0 == "readiness" }.count == 1)
}

@Test(.timeLimit(.minutes(3)))
func aGradeFSetupNeverWarmsUp() async {
    let env = FakeEnvironment(turns: [])
    let session = makeSession(env, setup: TestCatalog.blindSetup)
    _ = EventRecorder(session)
    #expect(await !session.warmUp())
    #expect(env.makeCount == 0, "nothing touches the screen")
    #expect(await session.run(task: "x") == .blockedByReadiness("Blind cannot see images, so it cannot act on the screen"))
}

// MARK: - What the UI shows

@Test func captionFoldsVoiceEvents() {
    var c = VoiceCaption()
    #expect(!c.isListening && c.caption.isEmpty)
    c.apply(.availability(.preparing(progress: 0.5)))
    #expect(c.availability == .preparing(progress: 0.5))
    c.apply(.listening(true))
    c.apply(.level(0.7))
    #expect(c.isListening && c.level == 0.7)
    c.apply(.speechStarted)
    c.apply(.draft(VoiceDraft(finalized: "Open TextEdit.", volatile: "and type")))
    #expect(c.isSpeaking)
    #expect(c.caption == "Open TextEdit. and type")
    #expect(c.draft.volatile == "and type", "the view dims the volatile tail")
    c.apply(.utteranceEnded(Utterance(text: "Open TextEdit. And type hello.")))
    #expect(!c.isSpeaking)
    #expect(c.caption == "Open TextEdit. And type hello.", "the last utterance stays until the next one starts")
    c.apply(.speechStarted)
    #expect(c.caption.isEmpty)
    c.apply(.listening(false))
    #expect(!c.isListening && c.level == 0 && !c.isSpeaking)
    c.apply(.error("Speech recognition stopped"))
    #expect(c.error == "Speech recognition stopped")
}

@Test func hudShowsListeningAndTheCaption() {
    var h = HUDState()
    h.apply(.preparing)
    h.apply(.started(task: "click the button"))
    h.apply(.state(.acting))
    h.apply(.voice(.listening(true)))
    h.apply(.voice(.speechStarted))
    h.apply(.state(.waitingForUser(.speech)))
    #expect(h.mode == .running)
    #expect(h.title == "Listening")
    #expect(h.symbol == "waveform")
    h.apply(.voice(.draft(VoiceDraft(volatile: "use the blue one"))))
    #expect(h.voice.caption == "use the blue one")
    #expect(h.voice.isListening)
    h.apply(.state(.thinking))
    #expect(h.title == "Thinking")
}

// MARK: - Settings

@Test func voiceSettingsDefaultAndRoundTrip() throws {
    let d = AppSettings()
    #expect(d.voice == VoiceSettings())
    #expect(!d.voice.listenOnOpen, "the microphone stays off until the user turns it on")
    #expect(d.voice.runWhenUserStopsTalking)
    #expect(d.voice.endPauseMs == 800)
    #expect(d.voice.tracker.endSilenceMs == 800)
    #expect(d.voice.tracker.stableMs == 400 && d.voice.tracker.minStableWords == 3)
    #expect(d.voice.planWhileTalking, "on by default")
    #expect(d.voice.options == VoiceOptions(runWhenUserStopsTalking: true, planAhead: true))

    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"presetID":"anthropic-fast"}"#.utf8))
    #expect(old.voice == VoiceSettings(), "older settings load with voice defaults")
    let before = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"voice":{"listenOnOpen":true,"endPauseMs":1200}}"#.utf8))
    #expect(before.voice.planWhileTalking, "voice settings saved before the switch existed keep planning on")
    #expect(before.voice.listenOnOpen && before.voice.endPauseMs == 1200)

    var s = AppSettings()
    s.voice = VoiceSettings(listenOnOpen: true, runWhenUserStopsTalking: false, endPauseMs: 1200)
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
    #expect(back.voice == s.voice)
    #expect(back.voice.tracker.endSilenceMs == 1200)
    #expect(!back.voice.options.runWhenUserStopsTalking)

    var quiet = AppSettings()
    quiet.voice.planWhileTalking = false
    let quietBack = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(quiet))
    #expect(!quietBack.voice.planWhileTalking)
    #expect(!quietBack.voice.options.planAhead, "off: a stable draft does nothing")
    #expect(VoiceSettings.pauseChoices.contains(800))
}

// MARK: - CLI

@Test func parsesTranscribe() throws {
    #expect(try CLIParser.parse(["transcribe", "speech.aiff"]) == .transcribe(TranscribeArguments(file: "speech.aiff")))
    guard case .transcribe(let t) = try CLIParser.parse(["transcribe", "--locale", "en-GB", "a.wav"]) else { Issue.record("expected transcribe"); return }
    #expect(t.file == "a.wav" && t.locale == "en-GB")
}

@Test(arguments: [
    (["transcribe"], "transcribe needs one audio file"),
    (["transcribe", "a.aiff", "b.aiff"], "transcribe needs one audio file"),
    (["transcribe", "a.aiff", "--locale"], "--locale needs a value"),
    (["transcribe", "a.aiff", "--fast"], "Unknown option --fast"),
])
func rejectsBadTranscribeArguments(args: [String], message: String) {
    do {
        _ = try CLIParser.parse(args)
        Issue.record("\(args) should not parse")
    } catch {
        #expect(error.message.contains(message), "\(error.message)")
    }
}

@Test func transcribeLinesShowTimesAndKind() {
    #expect(CLIRunner.transcriptLine(TranscriptResult(text: "open text", isFinal: false, start: 0, end: 1.11), elapsed: 1.18)
            == "+1.18s  [0.00-1.11]  partial  open text")
    #expect(CLIRunner.transcriptLine(TranscriptResult(text: " Open TextEdit. ", isFinal: true, start: 0, end: 2.16), elapsed: 3.2)
            == "+3.20s  [0.00-2.16]  final    Open TextEdit.")
    #expect(CLIParser.usage.contains("secondhand transcribe <audio-file>"))
}

@Test(.timeLimit(.minutes(1)))
func transcribePrintsResultsAndTheTranscript() async {
    let out = Lines()
    let log = Lines()
    let r = CLIRunner(catalog: TestCatalog.catalog, log: { log.add($0) }, print: { out.add($0) })
    let results = AsyncThrowingStream<TranscriptResult, any Error> { c in
        c.yield(TranscriptResult(text: "open", isFinal: false, start: 0, end: 1))
        c.yield(TranscriptResult(text: "Open notes.", isFinal: true, start: 0, end: 1.2))
        c.yield(TranscriptResult(text: "Type milk.", isFinal: true, start: 1.4, end: 2))
        c.finish()
    }
    #expect(await r.transcribe(results) == 0)
    #expect(out.all.count == 4)
    #expect(out.all.last == "transcript: Open notes. Type milk.")
    #expect(out.all[0].contains("partial  open"))

    let failing = AsyncThrowingStream<TranscriptResult, any Error> { $0.finish(throwing: TranscribeFailure("unreadable")) }
    #expect(await r.transcribe(failing) == 1)
    #expect(log.all.last?.contains("unreadable") == true)
    let silent = AsyncThrowingStream<TranscriptResult, any Error> { $0.finish() }
    #expect(await r.transcribe(silent) == 1, "no words heard")
}

struct TranscribeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

// MARK: - Spoken answers carry the question's id

@Test(.timeLimit(.minutes(1)))
func aSpokenAnswerGoesToTheQuestionOnScreenWhenTheUserBeganToSpeak() async {
    let source = FakeVoiceSource()
    let c = controller(source)
    let target = FakeVoiceTarget(mode: .running(.waitingForUser(.question("Which folder?"))))
    let asked = PromptID()
    await target.setQuestion(asked)
    await c.attach(target)
    await c.startListening()
    await deliver([.speechStarted, .utteranceEnded(Utterance(text: "Desktop"))], to: source, c)
    #expect(await target.calls == ["answer:pending:voice:Desktop"], "answered by id, as spoken")

    // A new question replaces the first while the user is still talking: the answer keeps
    // the first one's id, which the session ignores, so the new question is never answered.
    await deliver([.speechStarted], to: source, c)
    await target.setQuestion(PromptID())
    await deliver([.utteranceEnded(Utterance(text: "Documents"))], to: source, c)
    #expect(await target.calls.last == "answer:other:voice:Documents")
    await c.close()
}

@Test(.timeLimit(.minutes(1)))
func voiceNeverAnswersAConfirmationOrAQuestionAskedAfterTheUserBeganToSpeak() async {
    let source = FakeVoiceSource()
    let c = controller(source)
    let target = FakeVoiceTarget(mode: .running(.waitingForUser(.confirmation("Send it?"))))
    await target.setQuestion(PromptID()) // even if one were reported
    await c.attach(target)
    await c.startListening()
    await deliver([.speechStarted, .utteranceEnded(Utterance(text: "yes, allow it"))], to: source, c)
    #expect(await target.calls.isEmpty, "a confirmation is never answered by voice")

    // Speech that began before the question existed does not answer it.
    await target.setMode(.running(.idle))
    await deliver([.speechStarted], to: source, c)
    await target.setMode(.running(.waitingForUser(.question("Which folder?"))))
    await deliver([.utteranceEnded(Utterance(text: "Desktop"))], to: source, c)
    #expect(await target.calls.isEmpty)
    await c.close()
}

@Test(.timeLimit(.minutes(3)))
func aSpokenAnswerAnswersARealSessionsQuestion() async throws {
    let env = FakeEnvironment(turns: [[.action("ask \"Which folder?\"\n")], [.action("done \"opened\"\n")]])
    let session = makeSession(env)
    let rec = EventRecorder(session)
    let source = FakeVoiceSource()
    let c = controller(source)
    await c.attach(session)
    await c.startListening()
    async let outcome = session.run(task: "open the folder")
    let request = try #require(await rec.waitFor { $0.promptRequest != nil }?.promptRequest)
    #expect(await eventually { await session.pendingQuestionID() == request.id })
    await source.emit(.speechStarted)
    await source.emit(.utteranceEnded(Utterance(text: "Desktop")))
    #expect(await outcome == .done(summary: "opened", verified: nil))
    let second = try #require(await env.actor.sentInputs.dropFirst().first)
    #expect(second.notes.contains(.userAnswered("Desktop")))
    await c.close()
}
