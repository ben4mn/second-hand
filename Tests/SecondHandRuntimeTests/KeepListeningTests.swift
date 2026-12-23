import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// The app's side of a session that stays open after a task (`AppSettings.keepsSessionOpen`):
// the setting, the pill between requests (`HUDState`), its clock (`NextRequestClock`), recent
// runs (`RunRecorder`) and the microphone rule. docs/app.md, "The session after a task".

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: - The setting

@Test func theSessionStaysOpenByDefaultWithATwoMinuteSilenceLimit() {
    let s = AppSettings()
    #expect(s.keepsSessionOpen)
    #expect(s.silenceLimitSeconds == 120)
    #expect(AppSettings.silenceChoices == [30, 60, 120, 300])
}

@Test func settingsSavedBeforeTheOptionLoadWithItsDefaults() throws {
    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"presetID":"anthropic-fast","settingsVersion":2}"#.utf8))
    #expect(old.keepsSessionOpen && old.silenceLimitSeconds == 120)
    var off = AppSettings()
    off.keepsSessionOpen = false
    off.silenceLimitSeconds = 30
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(off))
    #expect(!back.keepsSessionOpen && back.silenceLimitSeconds == 30, "kept across a save")
    // A limit the picker does not offer (an edited file) loads as the default.
    let odd = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"settingsVersion":2,"silenceLimitSeconds":7}"#.utf8))
    #expect(odd.silenceLimitSeconds == 120)
    let wrongType = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"settingsVersion":2,"keepsSessionOpen":"yes"}"#.utf8))
    #expect(wrongType.keepsSessionOpen, "a bad field decodes as its default")
}

@Test func theSettingSetsBothFlagsAndALoopLimitPastTheAppsOwn() {
    var on = AppSettings()
    on.silenceLimitSeconds = 300
    let a = on.agentSettings(for: TestCatalog.fastSetup)
    #expect(a.staysOpenAfterDone, "the loop keeps the session")
    #expect(on.liveConfiguration(catalog: TestCatalog.catalog).staysOpenAfterDone, "and the actor's prompt says so")
    // The app's clock ends the session; the loop's own limit is a backstop that comes later.
    #expect(a.nextRequestIdleMs == NextRequestClock.loopIdleMs(listeningSeconds: 300))
    #expect(a.nextRequestIdleMs > 300 * 1000)
    #expect(NextRequestClock.loopIdleMs(listeningSeconds: 30) > Int(RunResult.hideAfterSeconds * 1000))

    var off = AppSettings()
    off.keepsSessionOpen = false
    #expect(!off.agentSettings(for: TestCatalog.fastSetup).staysOpenAfterDone, "off: done ends the run, as before")
    #expect(!off.liveConfiguration(catalog: TestCatalog.catalog).staysOpenAfterDone)
    #expect(off.agentSettings(for: TestCatalog.fastSetup).nextRequestIdleMs == AgentSettings().nextRequestIdleMs)
}

@Test func theSettingsCopyIsPlainAndNamesEveryWayItEnds() {
    #expect(SessionSettingCopy.title == "Keep the session open after a task")
    let c = SessionSettingCopy.caption
    #expect(c.contains("say or type"))
    #expect(c.contains("Listening") && c.contains("microphone is on"))
    #expect(c.contains("stop") && c.contains("close the result"))
    #expect(SessionSettingCopy.silenceTitle == "End after silence of")
    #expect(AppSettings.silenceChoices.map(SessionSettingCopy.choice) == ["30 seconds", "1 minute", "2 minutes", "5 minutes"])
}

// MARK: - The pill between requests

private func runningHUD(_ task: String = "open notes") -> HUDState {
    var h = HUDState(task: task, startedAt: t0)
    h.apply(.started(task: task), now: t0)
    h.apply(.state(.acting), now: t0)
    return h
}

@Test func aFinishedRequestShowsItsResultAndTheSessionGoesOn() {
    var h = runningHUD()
    h.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0.addingTimeInterval(6))
    #expect(h.result?.headline == "Done, not checked")
    #expect(h.result?.detail == "Opened Notes.")
    #expect(!h.isActive, "the agent does not act while it waits")
    #expect(h.isVisible)
    #expect(h.elapsed(now: t0.addingTimeInterval(60)) == 6, "the request's time stays")
    #expect(!h.waitsForNextRequest, "until the session says it waits")
    h.apply(.waitingForNextRequest, now: t0.addingTimeInterval(6))
    #expect(h.waitsForNextRequest)
    #expect(h.title == "Done, not checked", "the result's headline, as a finished task's")
}

@Test func aStaleStateAfterTheResultDoesNotTakeThePillBackToRunning() {
    // The loop's states and its updates come on two streams: an `acting` sent before the
    // `done` can arrive after `requestFinished`.
    var h = runningHUD()
    h.apply(.requestFinished(summary: "Opened Notes.", verified: true), now: t0)
    h.apply(.state(.acting))
    h.apply(.state(.waitingForUser(.question("Which one?"))))
    h.apply(.state(.waitingForUser(.nextRequest)))
    h.apply(.waitingForNextRequest)
    #expect(h.waitsForNextRequest)
    #expect(h.result?.headline == "Done")
}

@Test func theNextRequestGoesBackToTheRunningLookWithItsOwnClock() {
    var h = runningHUD()
    h.apply(.say("Opening Notes"))
    h.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0.addingTimeInterval(6))
    h.apply(.waitingForNextRequest)
    let t1 = t0.addingTimeInterval(40)
    // The state change can come before or after the request's own event.
    h.apply(.state(.thinking), now: t1)
    #expect(h.waitsForNextRequest, "only requestStarted leaves the wait")
    h.apply(.requestStarted(number: 2, text: "now type hello", source: .voice), now: t1)
    #expect(!h.waitsForNextRequest)
    #expect(h.mode == .running && h.isActive)
    #expect(h.task == "now type hello")
    #expect(h.requestNumber == 2)
    #expect(h.elapsed(now: t1.addingTimeInterval(3)) == 3, "the clock starts again")
    #expect(h.sayLine == nil && h.currentCommand == nil, "nothing of the last request is left")
    #expect(h.result == nil)
    #expect(h.title == "Thinking")
}

@Test func aSessionThatEndsWhileWaitingHidesAtOnceAndOneThatEndsInARequestStays() {
    var waiting = runningHUD()
    waiting.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0)
    waiting.apply(.waitingForNextRequest)
    waiting.apply(.finished(.done(summary: "Opened Notes.", verified: nil)), now: t0.addingTimeInterval(30))
    #expect(waiting.endedWhileWaiting)
    #expect(waiting.hidesAtOnce, "its result was on screen already")
    #expect(!waiting.waitsForNextRequest)

    // A request that fails ends the session as today: the failure stays.
    var failed = runningHUD()
    failed.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0)
    failed.apply(.waitingForNextRequest)
    failed.apply(.requestStarted(number: 2, text: "send it", source: .userInterface), now: t0)
    failed.apply(.finished(.failed("HTTP 529: overloaded_error: Overloaded")), now: t0)
    #expect(!failed.endedWhileWaiting && !failed.hidesAtOnce)
    #expect(failed.result?.staysUntilClosed == true)

    // A session that ended after its last request with no wait (nothing was asked) shows
    // that request's result as a finished task does.
    var closing = runningHUD()
    closing.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0)
    closing.apply(.finished(.done(summary: "Opened Notes.", verified: nil)), now: t0)
    #expect(!closing.hidesAtOnce)
    #expect(closing.result?.headline == "Done, not checked")

    var stopped = runningHUD()
    stopped.apply(.finished(.stopped), now: t0)
    #expect(!stopped.hidesAtOnce, "a stopped task shows as today")
}

@Test func thePillListeningAfterAResultSaysWhatToDo() {
    var h = runningHUD()
    h.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0)
    h.apply(.waitingForNextRequest)
    let on = h.nextRequestLook(listening: true, endsIn: nil, hotkey: .default, hotkeyAvailable: true)
    #expect(on == NextRequestLook(title: "Listening", subtitle: "Done, not checked", hint: "Say what's next, or say stop.", endsSoon: false))
    let soon = h.nextRequestLook(listening: true, endsIn: 8, hotkey: .default, hotkeyAvailable: true)
    #expect(soon?.hint == "Ends in 8 s" && soon?.endsSoon == true)
    let off = h.nextRequestLook(listening: false, endsIn: nil, hotkey: .default, hotkeyAvailable: true)
    #expect(off == NextRequestLook(title: "Done, not checked", subtitle: "open notes", hint: "Press ⌥Space to type what's next.", endsSoon: false))
    let noShortcut = h.nextRequestLook(listening: false, endsIn: nil, hotkey: .default, hotkeyAvailable: false)
    #expect(noShortcut?.hint == "Choose New Task in the menu bar to type what's next.")
    #expect(runningHUD().nextRequestLook(listening: true, endsIn: nil, hotkey: .default, hotkeyAvailable: true) == nil, "only while it waits")
}

@Test func thePillBetweenRequestsLeavesOutTheUncheckedNote() {
    // The headline says "Done, not checked" already; the pill shows after every request.
    var h = runningHUD()
    h.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0)
    h.apply(.waitingForNextRequest)
    #expect(h.resultNote == nil, "with the microphone on or off: the line is not on the pill")
    #expect(h.result?.headline == "Done, not checked" && h.result?.detail == "Opened Notes.", "the headline and the summary stay")
    #expect(h.result?.note == RunResult.uncheckedNote, "the result keeps it, for Copy")

    // A session that has ended shows its result as today, the note included.
    var plain = runningHUD()
    plain.apply(.finished(.done(summary: "Opened Notes.", verified: nil)), now: t0)
    #expect(plain.resultNote == RunResult.uncheckedNote, "the setting off: a finished task")
    var closing = runningHUD()
    closing.apply(.requestFinished(summary: "Opened Notes.", verified: nil), now: t0)
    closing.apply(.finished(.done(summary: "Opened Notes.", verified: nil)), now: t0)
    #expect(closing.resultNote == RunResult.uncheckedNote, "the last request's result, with no wait after it")
    var failed = h
    failed.apply(.requestStarted(number: 2, text: "send it", source: .userInterface), now: t0)
    failed.apply(.finished(.failed("No window to send from.")), now: t0)
    #expect(failed.result?.headline == "Failed")
    #expect(failed.resultNote == failed.result?.note, "a failure reads as today")
}

// MARK: - The clock

@Test func theClockCountsTheListeningLimitWithTheMicrophoneOnAndTheResultTimeWithItOff() {
    let on = NextRequestClock(listeningLimit: 120, listening: true, now: t0)
    #expect(on.limit == 120)
    #expect(on.remaining(now: t0.addingTimeInterval(30)) == 90)
    #expect(!on.isOver(now: t0.addingTimeInterval(119.9)))
    #expect(on.isOver(now: t0.addingTimeInterval(120)))
    let off = NextRequestClock(listeningLimit: 120, listening: false, now: t0)
    #expect(off.limit == RunResult.hideAfterSeconds)
    #expect(off.isOver(now: t0.addingTimeInterval(15)))
}

@Test func theLastTenSecondsAreCountedOutWhileListening() {
    let c = NextRequestClock(listeningLimit: 30, listening: true, now: t0)
    #expect(c.endsIn(now: t0.addingTimeInterval(19)) == nil)
    #expect(c.endsIn(now: t0.addingTimeInterval(20)) == 10)
    #expect(c.endsIn(now: t0.addingTimeInterval(21.5)) == 9, "whole seconds, rounded up")
    #expect(c.endsIn(now: t0.addingTimeInterval(29.9)) == 1)
    #expect(c.isOver(now: t0.addingTimeInterval(30)), "the end comes when the count reaches 0")
    let off = NextRequestClock(listeningLimit: 30, listening: false, now: t0)
    #expect(off.endsIn(now: t0.addingTimeInterval(10)) == nil, "no count with the microphone off")
}

@Test func thePointerAndTheCommandBarHoldTheClock() {
    var c = NextRequestClock(listeningLimit: 60, listening: true, now: t0)
    c.update(.init(listening: true, pointerOver: true), now: t0.addingTimeInterval(20))
    #expect(c.isHeld)
    #expect(!c.isOver(now: t0.addingTimeInterval(100)), "nothing counts while the pointer rests on the pill")
    #expect(c.endsIn(now: t0.addingTimeInterval(50)) == nil)
    c.update(.init(listening: true), now: t0.addingTimeInterval(50))
    #expect(c.remaining(now: t0.addingTimeInterval(60)) == 30, "it goes on from where it was")

    // At the end, the pointer leaving gives a few seconds, as a result's countdown does.
    var late = NextRequestClock(listeningLimit: 60, listening: true, now: t0)
    late.update(.init(listening: true, commandBarOpen: true), now: t0.addingTimeInterval(59.5))
    late.update(.init(listening: true), now: t0.addingTimeInterval(80))
    #expect(late.remaining(now: t0.addingTimeInterval(80)) == 3)
    #expect(!late.isOver(now: t0.addingTimeInterval(82)))
}

@Test func speechHoldsTheClockAndNothingSaidStartsItAgain() {
    var c = NextRequestClock(listeningLimit: 60, listening: true, now: t0)
    c.update(.init(listening: true, speaking: true), now: t0.addingTimeInterval(25))
    #expect(!c.isOver(now: t0.addingTimeInterval(60)), "the count stops while the user speaks")
    #expect(c.endsIn(now: t0.addingTimeInterval(58)) == nil)
    c.update(.init(listening: true), now: t0.addingTimeInterval(40))
    #expect(c.remaining(now: t0.addingTimeInterval(40)) == 60, "an utterance with nothing to act on: the full limit again, as the loop does")
}

@Test func everyHoldHasAnEnd() {
    var talking = NextRequestClock(listeningLimit: 60, listening: true, now: t0)
    talking.update(.init(listening: true, speaking: true), now: t0)
    talking.update(.init(listening: true, speaking: true), now: t0.addingTimeInterval(NextRequestClock.speechHoldLimit))
    #expect(!talking.isHeld, "speech that never ends holds at most as long as the loop waits for it")
    #expect(talking.remaining(now: t0.addingTimeInterval(NextRequestClock.speechHoldLimit)) == 60)
    #expect(talking.isOver(now: t0.addingTimeInterval(NextRequestClock.speechHoldLimit + 60)))

    // Holds and new starts never add up to more than twice the limit from the start of the wait.
    var resting = NextRequestClock(listeningLimit: 60, listening: true, now: t0)
    resting.update(.init(listening: true, pointerOver: true), now: t0.addingTimeInterval(10))
    #expect(resting.isHeld)
    #expect(resting.endsIn(now: t0.addingTimeInterval(109)) == nil)
    #expect(resting.endsIn(now: t0.addingTimeInterval(110)) == 10, "the last seconds are counted out even while held")
    #expect(resting.isOver(now: t0.addingTimeInterval(120)), "a pointer left on the pill does not keep the session open")
    #expect(resting.remaining(now: t0.addingTimeInterval(115)) == 5)

    var noisy = NextRequestClock(listeningLimit: 30, listening: true, now: t0)
    var s: TimeInterval = 0
    while !noisy.isOver(now: t0.addingTimeInterval(s)) && s < 600 {
        s += 1
        // An utterance with nothing to act on every 20 s (a noisy room): each starts the limit again.
        noisy.update(.init(listening: true, speaking: Int(s) % 20 < 2), now: t0.addingTimeInterval(s))
    }
    #expect(s <= 60, "it still ends, at twice the limit")
    #expect(NextRequestClock(listeningLimit: 30, listening: true, now: t0).longestWait == 60)
}

@Test func turningTheMicrophoneOnOrOffStartsTheNewLimit() {
    var c = NextRequestClock(listeningLimit: 120, listening: false, now: t0)
    c.update(.init(listening: true), now: t0.addingTimeInterval(10))
    #expect(c.listening && c.limit == 120)
    #expect(c.remaining(now: t0.addingTimeInterval(10)) == 120)
    c.update(.init(listening: false), now: t0.addingTimeInterval(50))
    #expect(c.remaining(now: t0.addingTimeInterval(50)) == RunResult.hideAfterSeconds)
}

@Test func theLoopsOwnLimitNeverEndsTheSessionWhileThePillShowsTimeLeft() {
    // The app restarts the loop's clock when the wait starts and every `heartbeat` seconds;
    // the loop's limit is `loopIdleMs`. Drive the app's clock through holds, speech and
    // microphone changes, and check at every step that the loop's own end lies after the end
    // the pill shows (now plus what is left), and that every wait ends.
    var rng = SystemRandomNumberGenerator()
    var loopFirst: [String] = []
    var endless = 0
    for limit in AppSettings.silenceChoices {
        for _ in 0..<12 {
            var now = t0
            var c = NextRequestClock(listeningLimit: TimeInterval(limit), listening: Bool.random(using: &rng), now: now)
            let loopLimit = TimeInterval(NextRequestClock.loopIdleMs(listeningSeconds: limit)) / 1000
            var loopRestartedAt = now
            var facts = NextRequestClock.Facts(listening: c.listening)
            while !c.isOver(now: now) {
                now = now.addingTimeInterval(0.25)
                if Int.random(in: 0..<40, using: &rng) == 0 { facts.pointerOver.toggle() }
                if Int.random(in: 0..<60, using: &rng) == 0 { facts.commandBarOpen.toggle() }
                if Int.random(in: 0..<50, using: &rng) == 0 { facts.speaking.toggle() }
                if Int.random(in: 0..<200, using: &rng) == 0 { facts.listening.toggle() }
                c.update(facts, now: now)
                if now.timeIntervalSince(loopRestartedAt) >= NextRequestClock.heartbeat { loopRestartedAt = now }
                let loopEnd = loopRestartedAt.addingTimeInterval(loopLimit)
                // While the clock counts, the pill's end must come first; while it is held, the
                // heartbeat keeps the loop's limit ahead (checked by the restart above).
                if !c.isHeld, loopEnd <= now.addingTimeInterval(c.remaining(now: now)) {
                    loopFirst.append("limit \(limit) s at \(now.timeIntervalSince(t0)) s")
                }
                if now.timeIntervalSince(t0) > c.longestWait + 0.25 { endless += 1; break }
            }
        }
    }
    #expect(loopFirst.isEmpty, "the loop would have ended the session itself: \(loopFirst.prefix(3))")
    #expect(endless == 0, "a wait that lasted longer than its longest")
}

// MARK: - Recent runs and the microphone

@Test func eachRequestGoesIntoRecentRunsOnce() {
    var recent = RecentRuns()
    var recorder = RunRecorder()
    var h = HUDState(task: "open notes", startedAt: t0)
    func fold(_ e: SessionEvent, at s: TimeInterval) {
        h.apply(e, now: t0.addingTimeInterval(s))
        if let entry = recorder.entry(after: e, hud: h, now: t0.addingTimeInterval(s)) {
            recent.record(task: entry.task, result: entry.result, duration: entry.duration, finishedAt: entry.finishedAt)
        }
    }
    fold(.started(task: "open notes"), at: 0)
    fold(.requestFinished(summary: "Opened Notes.", verified: nil), at: 5)
    fold(.waitingForNextRequest, at: 5)
    fold(.requestStarted(number: 2, text: "type hello", source: .voice), at: 20)
    fold(.requestFinished(summary: "Typed hello.", verified: true), at: 23)
    fold(.waitingForNextRequest, at: 23)
    fold(.finished(.done(summary: "Typed hello.", verified: true)), at: 60)
    #expect(recent.runs.map(\.task) == ["type hello", "open notes"])
    #expect(recent.runs.map(\.result.headline) == ["Done", "Done, not checked"])
    #expect(recent.runs.map(\.duration) == [3, 5])

    // A request that fails is recorded at the end, as a task is today.
    var other = RunRecorder()
    var g = HUDState(task: "open notes", startedAt: t0)
    var entries: [String] = []
    for e: SessionEvent in [.started(task: "open notes"), .requestFinished(summary: "Opened Notes.", verified: nil), .waitingForNextRequest,
                            .requestStarted(number: 2, text: "send it", source: .userInterface), .finished(.failed("No connection"))] {
        g.apply(e, now: t0)
        if let entry = other.entry(after: e, hud: g, now: t0) { entries.append("\(entry.task): \(entry.result.headline)") }
    }
    #expect(entries == ["open notes: Done, not checked", "send it: Failed"])

    // Without the option, the end of the run is the only entry, as before.
    var plain = RunRecorder()
    var p = runningHUD("open notes")
    p.apply(.finished(.done(summary: "Opened Notes.", verified: true)), now: t0)
    #expect(plain.entry(after: .finished(.done(summary: "Opened Notes.", verified: true)), hud: p, now: t0)?.task == "open notes")
}

@Test func theMicrophoneIsNeverOnWithNothingOnScreen() {
    for listening in [false, true] {
        for pill in [false, true] {
            for bar in [false, true] {
                let stop = MicrophoneRule.mustStop(listening: listening, pillShown: pill, commandBarOpen: bar)
                #expect(stop == (listening && !pill && !bar))
            }
        }
    }
}

// MARK: - A real session, folded as the app folds it

@Suite(.serialized)
struct KeepListeningSessionTests {
    /// The app's agent settings for a run with the option on, on the tests' fast timings.
    private func appAgentSettings(_ app: AppSettings = AppSettings()) -> AgentSettings {
        var a = testAgentSettings()
        let fromApp = app.agentSettings(for: TestCatalog.fastSetup)
        a.staysOpenAfterDone = fromApp.staysOpenAfterDone
        a.nextRequestIdleMs = fromApp.nextRequestIdleMs
        return a
    }

    @Test(.timeLimit(.minutes(3)))
    func aTypedFollowUpRunsInTheSameSessionAndThePillFollowsIt() async throws {
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")], [.action("done \"typed\"\n")]])
        let session = makeSession(env, agent: appAgentSettings())
        #expect(session.staysOpen)
        let rec = EventRecorder(session)
        async let outcome = session.run(task: "open notes")
        #expect(await rec.waitFor { $0 == .waitingForNextRequest } != nil)
        var h = HUDState(task: "open notes", startedAt: Date())
        var recorder = RunRecorder()
        var recent = RecentRuns()
        func fold(_ events: [SessionEvent]) {
            for e in events {
                h.apply(e)
                if let entry = recorder.entry(after: e, hud: h, now: Date()) {
                    recent.record(task: entry.task, result: entry.result, duration: entry.duration, finishedAt: entry.finishedAt)
                }
            }
        }
        fold(await rec.events)
        #expect(h.waitsForNextRequest)
        #expect(h.nextRequestLook(listening: true, endsIn: nil, hotkey: .default, hotkeyAvailable: true)?.title == "Listening")
        #expect(recent.runs.map(\.task) == ["open notes"])

        let seen = await rec.events.count
        #expect(await session.submitRequest("now type hello", source: .userInterface))
        env.frames.push(FakeFrameSource.makeFrame(2))
        #expect(await eventually { await rec.events.filter { $0 == .waitingForNextRequest }.count == 2 })
        let more = await rec.events
        let started = more[seen...].firstIndex { if case .requestStarted = $0 { true } else { false } }
        #expect(started != nil)
        if let started { fold(Array(more[seen...started])) }
        #expect(h.mode == .running && h.task == "now type hello")
        fold(Array(more[(started.map { $0 + 1 } ?? seen)...]))
        #expect(h.waitsForNextRequest)
        #expect(h.result?.detail == "typed")

        await session.endConversation()
        #expect(await outcome == .done(summary: "typed", verified: nil))
        #expect(await rec.waitUntilFinished())
        let all = await rec.events
        fold(Array(all[more.count...]))
        #expect(h.hidesAtOnce, "the pill goes away at once: the result was on screen")
        #expect(recent.runs.map(\.task) == ["now type hello", "open notes"], "each request once, nothing more at the end")
    }

    @Test(.timeLimit(.minutes(3)))
    func withTheOptionOffTheRunEndsAtDoneAsToday() async {
        var off = AppSettings()
        off.keepsSessionOpen = false
        let env = FakeEnvironment(turns: [[.action("done \"opened\"\n")]])
        let session = makeSession(env, agent: appAgentSettings(off))
        #expect(!session.staysOpen)
        let rec = EventRecorder(session)
        #expect(await session.run(task: "open notes") == .done(summary: "opened", verified: nil))
        #expect(await rec.waitUntilFinished())
        var h = HUDState(task: "open notes", startedAt: Date())
        for e in await rec.events { h.apply(e) }
        #expect(!h.waitsForNextRequest && !h.hidesAtOnce)
        #expect(h.result?.headline == "Done, not checked")
        #expect(!(await rec.events).contains { $0.tag == "requestFinished" || $0.tag == "waitingForNextRequest" })
    }
}
