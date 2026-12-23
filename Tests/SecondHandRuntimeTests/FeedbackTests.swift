import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandVoice
import Testing
@testable import SecondHandRuntime

// MARK: - HUD: the task at once, and what the agent says

@Test func hudShowsTheTaskAsSoonAsRunIsPressed() {
    let t0 = Date(timeIntervalSince1970: 2000)
    var h = HUDState(task: "rename the photos", startedAt: t0)
    #expect(h.mode == .preparing && h.isActive && h.isVisible)
    #expect(h.title == "Getting ready")
    #expect(h.task == "rename the photos")
    #expect(h.subtitle == "rename the photos", "the task shows before the session reports .started")
    h.apply(.preparing, now: t0.addingTimeInterval(2))
    #expect(h.startedAt == t0, "the clock runs from Run, not from when the session got going")
    #expect(h.task == "rename the photos")
    h.apply(.started(task: "rename the photos"))
    #expect(h.mode == .running)
    h.apply(.command(ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "click 1,1",
                                   command: .click(at: ActionPoint(1, 1), button: .left, count: 1))))
    #expect(h.subtitle == "Clicking")
    h.apply(.finished(.stopped))
    #expect(h.subtitle == "rename the photos", "a finished pill names the task again")
    #expect(HUDState().subtitle == "Starting…")
}

@Test func hudShowsTheLatestSayLineWhileTheRunIsActive() {
    var h = HUDState(task: "t")
    #expect(h.sayLine == nil)
    h.apply(.say("  "))
    #expect(h.sayLine == nil, "a blank say shows nothing")
    h.apply(.say("Opening TextEdit first."))
    h.apply(.say("  Now typing the list.\n"))
    #expect(h.sayLine == "Now typing the list.", "the latest line, trimmed")
    h.apply(.finished(.done(summary: "typed", verified: true)))
    #expect(h.sayLine == nil, "the result replaces it when the run ends")
}

@Test func hudDropsOnlyEventsItIgnores() {
    let ignored: [SessionEvent] = [
        .readiness(SetupGrader.grade(TestCatalog.fastSetup, catalog: TestCatalog.catalog), .go),
        .thought("hmm"), .plan("p"), .watcher("w"), .latency([]), .teardown(issues: []),
        .receipt(Receipt(seq: 1, outcome: .ok, startedAt: .now(), finishedAt: .now())),
        .voice(.stableDraft("open")),
    ]
    for e in ignored { #expect(!HUDState.shows(e), "\(e.tag) is dropped before it reaches the main actor") }
    // Dropping them is safe: applying them changes nothing.
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.say("hi"))
    let before = h
    for e in ignored { h.apply(e) }
    #expect(h == before)

    let shown: [SessionEvent] = [
        .preparing, .started(task: "t"), .state(.thinking), .turnStarted(1), .say("s"), .prompt(.confirm("ok?")),
        .paused(.requested), .resumed, .warning("w"), .voice(.level(0.4)), .finished(.stopped),
    ]
    for e in shown { #expect(HUDState.shows(e), "\(e.tag) reaches the HUD") }
}

// MARK: - Results

@Test func resultsReadInFullAndFailuresStay() {
    let done = RunResult(.done(summary: "Renamed 3 photos", verified: true))
    #expect(done.kind == .done && done.headline == "Done" && done.detail == "Renamed 3 photos")
    #expect(!done.staysUntilClosed)
    #expect(done.fullText == "Done: Renamed 3 photos")

    let unverified = RunResult(.done(summary: "", verified: nil))
    #expect(unverified.headline == "Done, not checked" && unverified.detail == nil)
    #expect(unverified.fullText == "Done, not checked: The agent says it finished. The check of the result did not run.")

    let long = String(repeating: "provider said no. ", count: 20)
    let failed = RunResult(.failed(long))
    #expect(failed.kind == .failed && failed.headline == "Failed")
    #expect(failed.detail == long.trimmingCharacters(in: .whitespacesAndNewlines), "the whole message, not one truncated line")
    #expect(failed.staysUntilClosed)
    #expect(failed.fullText.hasPrefix("Failed: provider said no."))
    #expect(failed.oneLine.count <= 100 && failed.oneLine.hasSuffix("…"))

    #expect(RunResult(.stopped).kind == .stopped && !RunResult(.stopped).staysUntilClosed)
    #expect(RunResult(.stopped).headline == "Stopped")
    let afterError = RunResult(.stopped, pausedError: "Rate limited by the provider")
    #expect(afterError.kind == .failed && afterError.staysUntilClosed, "a stop caused by an error stays")
    #expect(afterError.headline == "Stopped after an error" && afterError.detail == "Too many requests to the model provider. Wait a minute, then try again.")
    #expect(afterError.technical == "Rate limited by the provider", "the provider's words stay for Copy")
    #expect(RunResult(.timedOut).staysUntilClosed)
    #expect(RunResult(.blockedByReadiness("cannot see")).headline == "Did not start")
}

@Test func hudTurnsAnErrorPauseThenStopIntoAFailure() {
    var h = HUDState(task: "t")
    h.apply(.started(task: "t"))
    h.apply(.paused(.error("The model timed out")))
    #expect(h.title == "Paused on an error")
    h.apply(.finished(.stopped))
    #expect(h.result?.kind == .failed)
    #expect(h.title == "Stopped after an error")
    #expect(h.symbol == "exclamationmark.triangle")

    var resumed = HUDState(task: "t")
    resumed.apply(.paused(.error("blip")))
    resumed.apply(.resumed)
    resumed.apply(.finished(.stopped))
    #expect(resumed.result?.kind == .stopped, "an error the run got past does not count")
    #expect(resumed.symbol == "stop.circle")
}

@Test func resultCountdownPausesWhileThePointerIsOver() {
    let t0 = Date(timeIntervalSince1970: 0)
    var c = ResultCountdown(seconds: 15, graceAfterHover: 3, start: t0)
    func tick(_ s: TimeInterval, hovering: Bool) -> Bool { c.tick(now: t0.addingTimeInterval(s), hovering: hovering) }
    #expect(!tick(10, hovering: false))
    #expect(!tick(11, hovering: true), "the pointer came over the pill")
    #expect(!tick(60, hovering: true), "no hiding while it stays there")
    #expect(!tick(61, hovering: false), "it left with 4 s still to go")
    #expect(!tick(64.9, hovering: false))
    #expect(tick(65, hovering: false))

    var late = ResultCountdown(seconds: 15, graceAfterHover: 3, start: t0)
    func lateTick(_ s: TimeInterval, hovering: Bool) -> Bool { late.tick(now: t0.addingTimeInterval(s), hovering: hovering) }
    #expect(!lateTick(14.5, hovering: true), "over the pill just before it would hide")
    #expect(!lateTick(20, hovering: false), "it left: the grace applies")
    #expect(!lateTick(22.9, hovering: false))
    #expect(lateTick(23, hovering: false))

    var plain = ResultCountdown(seconds: 15, start: t0)
    let early = plain.tick(now: t0.addingTimeInterval(14.9), hovering: false)
    let onTime = plain.tick(now: t0.addingTimeInterval(15), hovering: false)
    #expect(!early)
    #expect(onTime, "success hides after 15 s")
}

// MARK: - Permissions before Run

@Test func preflightNamesWhatARunIsMissing() {
    #expect(RunPreflight.required == [.screenRecording, .accessibility, .inputMonitoring])
    #expect(RunPreflight.missing { _ in true }.isEmpty)
    #expect(RunPreflight.message([]) == nil)
    let noScreen = RunPreflight.missing { $0 != .screenRecording }
    #expect(noScreen == [.screenRecording])
    #expect(RunPreflight.message(noScreen) == "Second Hand needs Screen Recording before it can run a task.")
    #expect(RunPreflight.message([.screenRecording, .inputMonitoring])
        == "Second Hand needs Screen Recording and Input Monitoring before it can run a task.")
    #expect(RunPreflight.message(RunPermission.allCases)
        == "Second Hand needs Screen Recording, Accessibility and Input Monitoring before it can run a task.")
    #expect(RunPreflight.statusLine(missing: [], setupName: "Anthropic Fast") == "Ready · Anthropic Fast")
    #expect(RunPreflight.statusLine(missing: [.accessibility], setupName: "x") == "1 permission needed…")
}

// MARK: - Shortcut

@Test func aShortcutThatCouldNotBeRegisteredIsNamed() {
    let spec = HotkeySpec.default
    #expect(HotkeyNotice.settingsMessage(spec)
        == "⌥Space is not working: another app or macOS already uses it. Choose a different shortcut.")
    #expect(HotkeyNotice.menuLine(spec) == "Shortcut ⌥Space is not available")
}

// MARK: - Where the screen goes

@Test func theScreenLineNamesEveryPlaceOutsideThisMac() {
    let local = "http://localhost:11434/v1"
    let anthropic = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"),
                               watcher: ModelChoice(provider: .anthropic, modelID: "b"))
    #expect(ScreenDestination.line(for: anthropic, compatibleBaseURL: local) == "Screen is sent to Anthropic while a task runs")

    let ollama = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "holo"))
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: local) == "Screen stays on this Mac")
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: "http://127.0.0.1:1234/v1") == "Screen stays on this Mac")
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: "http://[::1]:11434/v1") == "Screen stays on this Mac")
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: "not a url") == "Screen stays on this Mac",
            "an unreadable URL falls back to the local default, as the session does")
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: "https://openrouter.ai/api/v1")
        == "Screen is sent to openrouter.ai while a task runs")
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: "http://gpu-box.local:11434/v1")
        == "Screen is sent to a server on your network while a task runs", "another machine on the network is not this Mac")
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: "https://192.168.1.20/v1")
        == "Screen is sent to a server on your network while a task runs")

    // Every role counts: the watcher sees frames, and safety gets the task and target labels.
    let mixed = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "holo"),
                           watcher: ModelChoice(provider: .gemini, modelID: "g"),
                           safety: ModelChoice(provider: .anthropic, modelID: "h"))
    #expect(ScreenDestination.destinations(for: mixed, compatibleBaseURL: local) == ["Gemini", "Anthropic"])
    #expect(ScreenDestination.line(for: mixed, compatibleBaseURL: "https://openrouter.ai/api/v1")
        == "Screen is sent to openrouter.ai, Gemini and Anthropic while a task runs")
}

@Test func onlyRealLoopbackAddressesCountAsThisMac() {
    let ollama = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "holo"))
    func line(_ url: String) -> String { ScreenDestination.line(for: ollama, compatibleBaseURL: url) }
    for url in ["http://localhost:1/v1", "http://LOCALHOST:1/v1", "http://127.0.0.1:1/v1", "http://127.255.3.9:1/v1",
                "http://[::1]:1/v1", "http://[0:0:0:0:0:0:0:1]:1/v1"] {
        #expect(line(url) == "Screen stays on this Mac", "\(url)")
    }
    #expect(line("http://127.example.com/v1") == "Screen is sent to 127.example.com while a task runs", "a name, not an address")
    #expect(line("http://127.0.0.1.example.com/v1") == "Screen is sent to 127.0.0.1.example.com while a task runs")
    #expect(line("http://128.0.0.1/v1") == "Screen is sent to 128.0.0.1 while a task runs")
    #expect(line("http://127.1/v1") == "Screen is sent to 127.1 while a task runs", "only a full dotted IPv4 literal")
    #expect(line("http://localhost.example.com/v1") == "Screen is sent to localhost.example.com while a task runs")
    #expect(line("http://[::2]/v1") == "Screen is sent to ::2 while a task runs")
    #expect(ServerKind.of(host: "127.0.0.1") == .thisMac && ServerKind.of(host: "127.0.0.256") == .elsewhere)
}

@Test func startingWhileTheUserTalksSendsTheScreenBeforeATaskRuns() {
    let local = "http://localhost:11434/v1"
    let cloud = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"), planner: ModelChoice(provider: .anthropic, modelID: "p"))
    #expect(ScreenDestination.line(for: cloud, compatibleBaseURL: local, planWhileTalking: true)
        == "Screen is sent to Anthropic while a task runs and while you talk")
    #expect(ScreenDestination.line(for: cloud, compatibleBaseURL: local, planWhileTalking: false)
        == "Screen is sent to Anthropic while a task runs")
    let noPlanner = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"))
    #expect(ScreenDestination.line(for: noPlanner, compatibleBaseURL: local, planWhileTalking: true)
        == "Screen is sent to Anthropic while a task runs and while you talk", "the actor's first turn goes out on a pause")
    #expect(ScreenDestination.line(for: noPlanner, compatibleBaseURL: local, planWhileTalking: true, actorCanRetract: false)
        == "Screen is sent to Anthropic while a task runs", "an actor session that cannot take a turn back gets no early call")
    #expect(ScreenDestination.line(for: cloud, compatibleBaseURL: local, planWhileTalking: true, actorCanRetract: false)
        == "Screen is sent to Anthropic while a task runs and while you talk", "the planner still plans ahead")
    #expect(ScreenDestination.line(for: noPlanner, compatibleBaseURL: local, planWhileTalking: false)
        == "Screen is sent to Anthropic while a task runs")
    let ollama = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "h"), planner: ModelChoice(provider: .openAICompatible, modelID: "p"))
    #expect(ScreenDestination.line(for: ollama, compatibleBaseURL: local, planWhileTalking: true) == "Screen stays on this Mac")

    let s = AppSettings(presetID: "fast")
    #expect(SetupSnapshot(settings: s, catalog: TestCatalog.catalog).screenLine.hasSuffix("and while you talk"),
            "Start while I'm still talking is on by default, with or without a planner")
    var off = s
    off.voice.planWhileTalking = false
    #expect(SetupSnapshot.isAffected(from: s, to: off), "the line depends on Start while I'm still talking")
    var waitsForRun = s
    waitsForRun.voice.runWhenUserStopsTalking = false
    #expect(SetupSnapshot.isAffected(from: s, to: waitsForRun), "and on Run when I stop talking")
    var closes = s
    closes.keepsSessionOpen = false
    #expect(SetupSnapshot.isAffected(from: s, to: closes), "and on Keep the session open")
    var neither = waitsForRun
    neither.keepsSessionOpen = false
    #expect(SetupSnapshot(settings: neither, catalog: TestCatalog.catalog).screenLine.hasSuffix("while a task runs"),
            "without a planner, nothing goes out early when no request can start while it is spoken")
    #expect(SetupSnapshot(settings: off, catalog: TestCatalog.catalog).screenLine.hasSuffix("while a task runs"))
}

/// The screen line says "and while you talk" exactly when a picture can go out while the user
/// speaks: the setting on, and a planner (a pause plans the first request), or an actor session
/// that can take a turn back with a request that can start while spoken (the first, with "Run
/// when I stop talking"; the next, with "Keep the session open").
@Test func theScreenLineIsTrueInEveryCombination() {
    let local = "http://localhost:11434/v1"
    let planner = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"), planner: ModelChoice(provider: .anthropic, modelID: "p"))
    let alone = ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "a"))
    for setup in [planner, alone] {
        for on in [false, true] {
            for retracts in [false, true] {
                for runs in [false, true] {
                    for stays in [false, true] {
                        let line = ScreenDestination.line(for: setup, compatibleBaseURL: local, planWhileTalking: on, actorCanRetract: retracts,
                                                          runWhenUserStopsTalking: runs, keepsSessionOpen: stays)
                        let hasPlanner = setup.planner != nil
                        let actorEarly = retracts && (runs || stays)
                        let early = on && (hasPlanner || actorEarly)
                        let want = early ? "Screen is sent to Anthropic while a task runs and while you talk" : "Screen is sent to Anthropic while a task runs"
                        #expect(line == want, "planner \(hasPlanner) on \(on) retracts \(retracts) runs \(runs) stays \(stays)")
                    }
                }
            }
        }
    }
}

// MARK: - Why voice is off

@Test func voiceSaysWhyItIsOff() {
    #expect(VoiceNotice.caption(.needsNewerSystem) == "Voice needs macOS 26 or later. You can type the task instead.")
    #expect(VoiceNotice.caption(.unsupportedLocale("ga_IE")) == "On-device speech does not support ga_IE yet. You can type the task instead.")
    #expect(VoiceNotice.caption(.microphoneDenied)?.hasPrefix("Microphone access is off.") == true)
    #expect(VoiceNotice.caption(.unavailable("No microphone found")) == "Voice is off: No microphone found")
    for ok: VoiceAvailability? in [.ready, .needsDownload, .preparing(progress: 0.5), nil] {
        #expect(VoiceNotice.caption(ok) == nil, "nothing to explain when voice can run or is still being checked")
    }
}

// MARK: - Which display the panels go on

@Test func panelsGoOnTheDisplayThatIsCaptured() {
    #expect(CapturedDisplay.id(configured: 7) == 7)
    #expect(CapturedDisplay.id(configured: nil) == CGMainDisplayID(), "capture defaults to the main display")
    #expect(CapturedDisplay.id(for: LiveConfiguration(catalog: TestCatalog.catalog)) == CGMainDisplayID(),
            "the app's configuration captures the main display")

    struct Screen: Equatable { var id: CGDirectDisplayID?; var name: String }
    let screens = [Screen(id: 2, name: "built-in"), Screen(id: 5, name: "external"), Screen(id: nil, name: "odd")]
    #expect(CapturedDisplay.pick(screens, target: 5, id: \.id)?.name == "external", "not the one with keyboard focus")
    #expect(CapturedDisplay.pick(screens, target: 9, id: \.id)?.name == "built-in", "unknown display: the first screen")
    #expect(CapturedDisplay.pick([Screen](), target: 1, id: \.id) == nil)

    let visible = CGRect(x: 1000, y: 0, width: 2000, height: 1000)
    #expect(PanelPlacement.commandBar(in: visible, size: CGSize(width: 700, height: 100)) == CGPoint(x: 1650, y: 620))
    #expect(PanelPlacement.hud(in: visible, size: CGSize(width: 520, height: 60)) == CGPoint(x: 1740, y: 930))
}

@Test func theSubtitleSaysWhetherItIsACommandOrTheTask() {
    var h = HUDState(task: "rename the photos")
    #expect(!h.subtitleIsCommand, "the task: wraps in the regular font")
    h.apply(.command(ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: "click 1,1",
                                   command: .click(at: ActionPoint(1, 1), button: .left, count: 1))))
    #expect(h.subtitleIsCommand, "a command: one monospaced line")
    h.apply(.finished(.stopped))
    #expect(!h.subtitleIsCommand)
}

// MARK: - Plain words in the HUD

private func parsed(_ c: Command, _ line: String = "x") -> ParsedCommand { ParsedCommand(seq: 1, frame: FrameID(1), sourceLine: line, command: c) }

@Test func theHUDSaysWhatTheAgentDoesInPlainWords() {
    #expect(HUDState.describe(parsed(.click(at: ActionPoint(812, 96), button: .left, count: 1), "click 812,96")) == "Clicking")
    #expect(HUDState.describe(parsed(.click(at: nil, button: .left, count: 2))) == "Double-clicking")
    #expect(HUDState.describe(parsed(.click(at: nil, button: .right, count: 1))) == "Right-clicking")
    #expect(HUDState.describe(parsed(.type("hello"))) == "Typing")
    #expect(HUDState.describe(parsed(.typeDelta("he"))) == "Typing")
    #expect(HUDState.describe(parsed(.scroll(dy: 3, dx: 0, at: nil))) == "Scrolling")
    #expect(HUDState.describe(parsed(.drag(from: ActionPoint(1, 1), to: ActionPoint(2, 2)))) == "Dragging")
    #expect(HUDState.describe(parsed(.move(to: ActionPoint(1, 1), speed: nil))) == "Moving the pointer")
    #expect(HUDState.describe(parsed(.waitChange(timeoutMs: nil))) == "Waiting for the screen")
    #expect(HUDState.describe(parsed(.wait(ms: 500))) == "Waiting")
    #expect(HUDState.describe(parsed(.key([])))  == "Pressing keys")
}

@Test func nothingStaleShowsWhileTheAgentWaitsOnTheUser() {
    var h = HUDState(task: "send the report")
    h.apply(.started(task: "send the report"))
    h.apply(.command(parsed(.click(at: ActionPoint(1, 1), button: .left, count: 1))))
    #expect(h.subtitle == "Clicking" && h.subtitleIsCommand)
    for wait: SessionEvent in [.prompt(.confirm("Send?")), .prompt(.question("Which?")), .paused(.userTookOver(.mouse)), .paused(.requested)] {
        var w = h
        w.apply(wait)
        #expect(w.subtitle == "send the report" && !w.subtitleIsCommand, "the task, not the last command")
    }
}

// MARK: - Focus and hiding

@Test func everyPillButtonThatLetsTheAgentGoOnGivesFocusBack() {
    for a: HUDAction in [.allow, .deny, .answer, .pause, .resume, .toggleMicrophone] {
        #expect(a.givesFocusBack, "\(a): the agent types again next, so the pill lets go of the keyboard")
    }
    for a: HUDAction in [.stop, .close, .copy, .tryAgain] { #expect(!a.givesFocusBack) }
}

@Test func onlyResultsThatDoNotStayGetACountdown() {
    let t0 = Date(timeIntervalSince1970: 0)
    #expect(ResultCountdown.forResult(RunResult(.done(summary: "", verified: true)), start: t0) != nil)
    #expect(ResultCountdown.forResult(RunResult(.stopped), start: t0) != nil)
    #expect(ResultCountdown.forResult(RunResult(.failed("x")), start: t0) == nil, "a failure stays until closed")
    #expect(ResultCountdown.forResult(RunResult(.stopped, pausedError: "e"), start: t0) == nil)
    #expect(ResultCountdown.forResult(nil, start: t0) == nil)
}
