import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Synchronization
import Testing
@testable import SecondHandRuntime

// A session that stays open after `done` (`AgentSettings.staysOpenAfterDone`): one use is
// one conversation (docs/agent-loop.md, "A session that stays open").

private func openSettings(idleMs: Int = 60_000) -> AgentSettings {
    var s = testAgentSettings()
    s.staysOpenAfterDone = true
    s.nextRequestIdleMs = idleMs
    return s
}

/// The conversation's events and the end, in order, without the rest.
private func conversation(_ events: [SessionEvent]) -> [String] {
    events.compactMap { e in
        switch e {
        case .started(let t): "started:\(t)"
        case .requestFinished(let s, _): "requestFinished:\(s)"
        case .waitingForNextRequest: "waiting"
        case .requestStarted(let n, let t, let source): "requestStarted:\(n):\(t):\(source.rawValue)"
        case .paused: "paused"
        case .resumed: "resumed"
        case .teardown: "teardown"
        case .finished(let o): "finished:\(o.summary)"
        default: nil
        }
    }
}

private func waitings(_ rec: EventRecorder) async -> Int { await rec.events.filter { $0 == .waitingForNextRequest }.count }

private func voice(_ source: FakeVoiceSource) -> VoiceController { VoiceController(source: source) }

@Suite(.serialized)
struct ConversationSessionTests {
    @Test(.timeLimit(.minutes(3)))
    func theSessionStaysOpenAfterDoneAndTakesATypedRequest() async throws {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")], [.action("done \"typed\"\n")]])
        let session = makeSession(env, agent: openSettings())
        #expect(session.staysOpen)
        let rec = EventRecorder(session)
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        #expect(await !env.actor.isClosed, "the model session and its history stay")
        #expect(await !env.log.calls.contains("stopCapture"), "capture stays on")
        #expect(await session.agentState == .waitingForUser(.nextRequest))
        #expect(await session.submitRequest("now type hello"))
        env.frames.push(FakeFrameSource.makeFrame(2)) // the screen after the request arrived
        #expect(await eventually { await waitings(rec) == 2 })
        await session.endConversation()
        #expect(await outcome == .done(summary: "typed", verified: nil))
        let sent = await env.actor.sentInputs
        #expect(sent.count == 2)
        #expect(sent[1].userText == "now type hello")
        #expect(sent[1].notes == [.nextRequest])
        #expect(sent[1].frames.first?.encoded.frameID == FrameID(2), "a picture taken after the request arrived")
        #expect(await env.actor.isClosed, "closed at the end")
        #expect(conversation(await rec.events) == ["started:open notes", "requestFinished:opened", "waiting",
                                                   "requestStarted:2:now type hello:userInterface", "requestFinished:typed", "waiting",
                                                   "teardown", "finished:Done: typed (not verified)"])
        let calls = await env.log.calls
        #expect(calls.filter { $0 == "stopCapture" }.count == 1, "one teardown, at the end")
        #expect(await session.submitRequest("too late") == false)
    }

    @Test(.timeLimit(.minutes(3)))
    func withoutTheOptionDoneEndsTheSessionAsBefore() async {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")]])
        let session = makeSession(env)
        #expect(!session.staysOpen)
        let rec = EventRecorder(session)
        #expect(await session.submitRequest("later") == false)
        #expect(await session.run(task: "open notes") == .done(summary: "opened", verified: nil))
        #expect(await rec.waitUntilFinished())
        #expect(conversation(await rec.events) == ["started:open notes", "teardown", "finished:Done: opened (not verified)"])
        #expect(await session.voiceMode() == .over)
    }

    @Test(.timeLimit(.minutes(3)))
    func theIdleLimitEndsTheSessionAndRestartingItMovesTheDeadline() async throws {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")]])
        let session = makeSession(env, agent: openSettings(idleMs: 300))
        let rec = EventRecorder(session)
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        let start = ContinuousClock.now
        for _ in 0..<8 { // the pointer rests on the result for 0.8 s
            await session.restartIdleClock()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(await session.agentState == .waitingForUser(.nextRequest), "still waiting after more than the limit")
        #expect(await outcome == .done(summary: "opened", verified: nil))
        #expect(ContinuousClock.now - start >= .milliseconds(1000), "the limit counted from the last restart")
    }

    @Test(.timeLimit(.minutes(3)))
    func aStopWhileWaitingEndsTheSessionAsDoneAndAStopDuringARequestStops() async throws {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")]])
        let session = makeSession(env, agent: openSettings())
        let rec = EventRecorder(session)
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        await session.stop()
        #expect(await outcome == .done(summary: "opened", verified: nil))

        let busy = FakeEnvironment(turns: [[.action("done \"opened\"\n")], [.action("click 1,1\n"), .action("done\n", after: .seconds(30))]])
        let second = makeSession(busy, agent: openSettings())
        let rec2 = EventRecorder(second)
        #expect(await second.submitRequest("click it"))
        async let stopped = second.run(task: "open notes")
        #expect(await rec2.waitFor { if case .command(let c) = $0, case .click = c.command { true } else { false } } != nil,
                "the second request runs")
        await second.stop()
        #expect(await stopped == .stopped)
    }

    @Test(.timeLimit(.minutes(3)))
    func theTimeoutAppliesToEachRequestAndNotToTheWait() async throws {
        let env = FakeEnvironment(turns: [[.action("done \"one\"\n")], [.action("click 1,1\n"), .action("done\n", after: .seconds(30))],
                                          [.action("done \"three\"\n")]])
        let session = makeSession(env, agent: openSettings())
        let rec = EventRecorder(session)
        async let outcome = session.run(task: "first", timeout: .milliseconds(500))
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        try await Task.sleep(for: .milliseconds(900)) // longer than the timeout, while waiting
        #expect(await session.agentState == .waitingForUser(.nextRequest), "the wait is not timed")
        #expect(await session.submitRequest("second"))
        #expect(await session.submitRequest("third"))
        #expect(await outcome == .timedOut, "the second request had its own 500 ms")
        #expect(await env.actor.sentInputs.count == 2, "the third never ran")
    }

    @Test(.timeLimit(.minutes(3)))
    func requestsGivenBeforeTheRunStartRunInOrderAndEndConversationEndsAfterThem() async {
        let env = FakeEnvironment(turns: [[.action("done \"one\"\n")], [.action("done \"two\"\n")], [.action("done \"three\"\n")]])
        let session = makeSession(env, agent: openSettings())
        let rec = EventRecorder(session)
        #expect(await session.submitRequest("second", source: .programmatic))
        #expect(await session.submitRequest("third", source: .programmatic))
        await session.endConversation()
        #expect(await session.submitRequest("fourth") == false, "nothing after the end")
        #expect(await session.run(task: "first") == .done(summary: "three", verified: nil))
        #expect(await env.actor.sentInputs.map(\.userText) == ["first", "second", "third"])
        #expect(await rec.waitUntilFinished())
        #expect(conversation(await rec.events) == ["started:first", "requestFinished:one", "requestStarted:2:second:programmatic",
                                                   "requestFinished:two", "requestStarted:3:third:programmatic", "requestFinished:three",
                                                   "teardown", "finished:Done: three (not verified)"])
    }

    // MARK: - Voice

    @Test(.timeLimit(.minutes(3)))
    func aSpokenNextRequestGoesToTheSameModelAndTheEndWordsEndTheSession() async throws {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")], [.action("done \"typed\"\n")]])
        let session = makeSession(env, agent: openSettings())
        let rec = EventRecorder(session)
        let source = FakeVoiceSource()
        let c = voice(source)
        await c.attach(session)
        await c.startListening()
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        #expect(await session.voiceMode() == .conversation(.waitingForUser(.nextRequest)))
        await source.say("now type hello")
        #expect(await eventually { await waitings(rec) == 2 })
        await source.say("That's all.")
        #expect(await outcome == .done(summary: "typed", verified: nil))
        let second = try #require(await env.actor.sentInputs.dropFirst().first)
        #expect(second.userText == "now type hello")
        #expect(second.notes == [.nextRequest], "not the talk-over note")
        #expect(await !rec.events.contains(.state(.waitingForUser(.speech))), "speech while waiting is not a barge-in")
        #expect(conversation(await rec.events) == ["started:open notes", "requestFinished:opened", "waiting",
                                                   "requestStarted:2:now type hello:voice", "requestFinished:typed", "waiting",
                                                   "teardown", "finished:Done: typed (not verified)"])
        let all = await rec.events
        #expect(all.filter(\.isFinished).count == 1 && all.last?.isFinished == true, ".finished once, last")
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)))
    func sayingStopWhileWaitingEndsTheSessionAsDone() async {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")]])
        let session = makeSession(env, agent: openSettings())
        let rec = EventRecorder(session)
        let source = FakeVoiceSource()
        let c = voice(source)
        await c.attach(session)
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        await source.say("Stop.", isStopCommand: true)
        #expect(await outcome == .done(summary: "opened", verified: nil))
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)), arguments: [true, false])
    func speakingAfterATakeoverResumesOnlyWithTheOption(open: Bool) async throws {
        let hands = HoldingHands()
        let env = FakeEnvironment(turns: [[.action("click 10,10\n"), .action("done \"first\"\n", after: .seconds(20))],
                                          [.action("done \"mail\"\n")]], executor: hands)
        let session = makeSession(env, agent: open ? openSettings() : testAgentSettings())
        let rec = EventRecorder(session)
        let source = FakeVoiceSource()
        let c = voice(source)
        await c.attach(session)
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { if case .receipt = $0 { true } else { false } } != nil)
        await hands.userTakesOver(.mouse)
        #expect(await rec.waitFor { $0 == .paused(.userTookOver(.mouse)) } != nil)
        await source.say("open mail instead")
        if open {
            #expect(await rec.waitFor { $0 == .resumed } != nil)
            #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
            await session.endConversation()
            #expect(await outcome == .done(summary: "mail", verified: nil))
            let second = try #require(await env.actor.sentInputs.dropFirst().first)
            #expect(second.userText == "open mail instead")
        } else {
            try await Task.sleep(for: .milliseconds(300))
            #expect(await !rec.events.contains(.resumed), "without the option an utterance while paused does nothing")
            await session.stop()
            #expect(await outcome == .stopped)
        }
        await c.close()
    }

    @Test(.timeLimit(.minutes(3)))
    func theTimingLogNumbersEachRequestAndHasNoText() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-conv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = openSettings()
        s.timingLogDirectory = folder
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")], [.action("done \"typed\"\n")]])
        let session = makeSession(env, agent: s)
        #expect(await session.submitRequest("type the secret word"))
        await session.endConversation()
        _ = await session.run(task: "open notes")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).first)
        let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
        #expect(text.split(separator: "\n").count == 2, "one line per turn")
        #expect(text.contains("\"request\":1") && text.contains("\"request\":2"))
        for word in ["open notes", "secret", "opened", "typed"] { #expect(!text.contains(word), "no text: \(word)") }
    }
}

// MARK: - Routing

@Test func voiceRoutingWhileWaitingForTheNextRequest() {
    let on = VoiceOptions()
    let waiting = VoiceMode.conversation(.waitingForUser(.nextRequest))
    #expect(VoiceRouting.actions(for: .speechStarted, mode: waiting, liveAudio: false, options: on) == [.listenForRequest], "not a barge-in")
    let request = Utterance(text: "now open mail")
    #expect(VoiceRouting.actions(for: .utteranceEnded(request), mode: waiting, liveAudio: false, options: on) == [.finishSpeech(request)])
    let nothing = Utterance(text: "")
    #expect(VoiceRouting.actions(for: .utteranceEnded(nothing), mode: waiting, liveAudio: false, options: on) == [.finishSpeech(nothing)],
            "the loop starts its idle limit again")
    for end in [Utterance(text: "stop", isStopCommand: true), Utterance(text: "That's all."), Utterance(text: "all done")] {
        #expect(VoiceRouting.actions(for: .utteranceEnded(end), mode: waiting, liveAudio: false, options: on) == [.endConversation], "\(end.text)")
    }
    let video = Utterance(text: "stop the video")
    #expect(VoiceRouting.actions(for: .utteranceEnded(video), mode: waiting, liveAudio: false, options: on) == [.finishSpeech(video)])
    #expect(VoiceRouting.actions(for: .stableDraft("now open"), mode: waiting, liveAudio: false, options: on) == [.earlyWords("now open", stable: true)],
            "the next request may start while it is spoken")
    #expect(VoiceRouting.actions(for: .draft(VoiceDraft(volatile: "now open Slack and")), mode: waiting, liveAudio: false, options: on)
            == [.earlyWords("now open Slack and", stable: false)])
    #expect(VoiceRouting.actions(for: .stableDraft("now open"), mode: waiting, liveAudio: true, options: on).isEmpty, "a live session hears it itself")
    var off = on
    off.planAhead = false
    #expect(VoiceRouting.actions(for: .stableDraft("now open"), mode: waiting, liveAudio: false, options: off).isEmpty, "the setting off")
    #expect(VoiceRouting.actions(for: .draft(VoiceDraft(volatile: "now open")), mode: waiting, liveAudio: false, options: off).isEmpty)
}

@Test func voiceRoutingInAConversationOtherwiseFollowsTheRunningRules() {
    let on = VoiceOptions()
    let u = Utterance(text: "open mail instead")
    for state in [AgentState.thinking, .acting, .waitingForUser(.speech), .waitingForUser(.question("Which?")), .waitingForUser(.confirmation("Send?")),
                  .paused(.error("boom")), .paused(.targetChanged("x")), .idle] {
        for event in [VoiceEvent.speechStarted, .utteranceEnded(u), .utteranceEnded(Utterance(text: "stop", isStopCommand: true))] {
            #expect(VoiceRouting.actions(for: event, mode: .conversation(state), liveAudio: false, options: on)
                        == VoiceRouting.actions(for: event, mode: .running(state), liveAudio: false, options: on), "\(state) \(event)")
        }
    }
    // Voice never approves a confirmation, in any mode.
    #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "yes")), mode: .conversation(.waitingForUser(.confirmation("Send?"))),
                                 liveAudio: false, options: on).isEmpty)
}

@Test func speakingAfterATakeoverResumesInAConversation() {
    let on = VoiceOptions()
    let u = Utterance(text: "  open mail instead ")
    for kind in [UserInterrupt.Kind.mouse, .keyboard] {
        #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .conversation(.paused(.userInterrupt(kind))), liveAudio: false, options: on)
                    == [.resumeWith("open mail instead")])
        #expect(VoiceRouting.actions(for: .utteranceEnded(u), mode: .running(.paused(.userInterrupt(kind))), liveAudio: false, options: on).isEmpty,
                "without the option: ignored, as before")
        #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "")), mode: .conversation(.paused(.userInterrupt(kind))),
                                     liveAudio: false, options: on).isEmpty)
        #expect(VoiceRouting.actions(for: .utteranceEnded(Utterance(text: "stop", isStopCommand: true)),
                                     mode: .conversation(.paused(.userInterrupt(kind))), liveAudio: false, options: on) == [.stopTask])
    }
}
