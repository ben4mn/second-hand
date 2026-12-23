import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// Quick requests in the loop (docs/agent-loop.md, "Quick requests"): the loop runs them itself,
// with no model call, through the same path as a model-written command.

private let textEditPID: Int32 = 41
private let slackPID: Int32 = 50
private let keychainPID: Int32 = 60
private let laggyPID: Int32 = 70
private let window = CGRect(x: 200, y: 100, width: 800, height: 600)

/// A desk: TextEdit in front with its document focused; Slack, Keychain Access and an app that
/// never comes to the front can be opened.
private final class Desk: TargetIdentifying, AppLauncher, @unchecked Sendable {
    private let front = Mutex<Int32>(textEditPID)
    private let lookups = Mutex<[String]>([])
    private let checks = Mutex<[String]>([])
    private let reused = Mutex<[String]>([])
    let slack = LaunchableApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", path: "/Applications/Slack.app", isRunning: true)
    let keychain = LaunchableApp(name: "Keychain Access", bundleID: "com.apple.keychainaccess",
                                 path: "/System/Applications/Utilities/Keychain Access.app")
    let laggy = LaunchableApp(name: "Laggy", bundleID: "com.example.laggy", path: "/Applications/Laggy.app")
    let own = LaunchableApp(name: "Second Hand", bundleID: "com.example.secondhand", path: "/Applications/Second Hand.app", isOwn: true)

    var frontPID: Int32 { front.withLock { $0 } }
    /// The names `open-app` looked up (not the quick request's own check).
    var openAppLookups: [String] { lookups.withLock { $0 } }
    /// The names a quick request's check looked up, and those an `open-app` took from it.
    var quickChecks: [String] { checks.withLock { $0 } }
    var reusedLookups: [String] { reused.withLock { $0 } }

    private func pid(_ app: LaunchableApp) -> Int32 {
        switch app.bundleID {
        case slack.bundleID: slackPID
        case keychain.bundleID: keychainPID
        case laggy.bundleID: laggyPID
        default: 99
        }
    }

    private func bundle(_ pid: Int32) -> String {
        switch pid {
        case slackPID: "com.tinyspeck.slackmacgap"
        case keychainPID: "com.apple.keychainaccess"
        default: "com.apple.TextEdit"
        }
    }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        let f = front.withLock { $0 }
        return TargetIdentity(pid: f, frontmostPID: f, element: TargetToken("\(f)-focus"), window: TargetToken("\(f)-window"),
                              appName: "App \(f)", roleDescription: "text area", bundleID: bundle(f), role: "AXTextArea", takesText: true)
    }

    func appFacts(pid: Int32) async -> AppFacts? { AppFacts(name: "App \(pid)", isRegular: true, focusedWindowFrame: window) }

    func apps(named name: String) async -> [LaunchableApp] {
        lookups.withLock { $0.append(name) }
        return find(name)
    }

    func candidates(named name: String) async -> [LaunchableApp] {
        checks.withLock { $0.append(name) }
        return find(name)
    }

    func reuse(_ found: [LaunchableApp], named name: String) async -> [LaunchableApp] {
        reused.withLock { $0.append(name) }
        return found
    }

    private func find(_ name: String) -> [LaunchableApp] {
        [slack, keychain, laggy, own].filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func open(_ app: LaunchableApp) async -> Bool {
        if app.bundleID != laggy.bundleID { front.withLock { $0 = pid(app) } }
        return true
    }

    func isInFront(_ app: LaunchableApp) async -> Bool { front.withLock { $0 } == pid(app) }
}

private extension AgentSettings {
    static var quick: AgentSettings {
        var s = AgentSettings.testing
        s.quickRequests = true
        s.openAppWaitMs = 600
        return s
    }

    static var quickOpen: AgentSettings {
        var s = quick
        s.staysOpenAfterDone = true
        return s
    }
}

/// The loop's updates, as short words.
private final class Updates: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ s: String) { items.withLock { $0.append(s) } }
    var all: [String] { items.withLock { $0 } }
}

private func follow(_ loop: AgentLoop) -> (Updates, Task<Void, Never>) {
    let seen = Updates()
    let task = Task {
        for await u in loop.updates {
            switch u {
            case .quickRequest(let n): seen.add("quick:\(n)")
            case .turnStarted(let n): seen.add("turn:\(n)")
            case .requestFinished(let s, let v): seen.add("finished:\(s):\(v.map { "\($0)" } ?? "nil")")
            default: break
            }
        }
    }
    return (seen, task)
}

private func timingLines(_ folder: URL) throws -> [TurnTiming] {
    let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).first)
    let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    return try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
}

@Suite(.serialized)
struct QuickRequestLoopTests {
    // MARK: - No model call

    @Test(.timeLimit(.minutes(1)))
    func openingAnAppNeedsNoModelCallAndIsChecked() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .quick, targets: desk, launcher: desk)
        let (seen, follower) = follow(rig.loop)
        defer { follower.cancel() }
        let outcome = await rig.loop.run(task: "Open Slack, please.")
        #expect(outcome == .done(summary: "Opened Slack.", verified: true), "the loop saw the app in front")
        #expect(await rig.actor.sent.isEmpty, "no model call")
        #expect(desk.frontPID == slackPID)
        #expect(desk.quickChecks == ["slack"], "one lookup: the quick request's check")
        #expect(desk.openAppLookups.isEmpty, "open-app made no second lookup")
        #expect(desk.reusedLookups == ["Slack"], "it took the check's apps, by the name it carries")
        let audit = await rig.audit.records.map(\.command)
        #expect(audit == ["open-app \"Slack\""], "audited like any command")
        #expect(await eventually { seen.all.contains("quick:1") })
        #expect(!seen.all.contains("turn:1"), "no model turn")
    }

    @Test(.timeLimit(.minutes(1)))
    func aKeyRequestNeedsNoModelCallAndIsNotChecked() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .quick, targets: desk, launcher: desk)
        let outcome = await rig.loop.run(task: "press command k")
        #expect(outcome == .done(summary: "Pressed Command-K.", verified: nil))
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.hands.records.map(\.command.command) == [.key([KeyChord(.cmd, .character("k"))])])
        #expect(await rig.hands.records.map(\.command.sourceLine) == ["key cmd+k"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aScrollGoesToTheCenterOfTheFrontWindow() async throws {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .quick, targets: desk, launcher: desk)
        let outcome = await rig.loop.run(task: "scroll down a page")
        #expect(outcome == .done(summary: "Scrolled down a page.", verified: nil))
        #expect(await rig.actor.sent.isEmpty)
        let records = await rig.hands.records
        try #require(records.count == 1)
        guard case .scroll(let dy, let dx, let at?) = records[0].command.command else {
            Issue.record("not a scroll at a point: \(records[0].command.command)")
            return
        }
        let page = QuickScroll(.down, .page)
        #expect(dy == page.dy)
        #expect(dx == 0)
        let point = records[0].mapper.screenPoint(at)
        let dxCenter: Double = abs(point.x - window.midX)
        let dyCenter: Double = abs(point.y - window.midY)
        #expect(dxCenter <= 1)
        #expect(dyCenter <= 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aChainRunsInOrder() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .quick, targets: desk, launcher: desk)
        let outcome = await rig.loop.run(task: "open Slack and then press command k")
        #expect(outcome == .done(summary: "Opened Slack. Pressed Command-K.", verified: nil), "a key is not checked")
        #expect(await rig.actor.sent.isEmpty)
        #expect(desk.frontPID == slackPID)
        #expect(await rig.hands.records.map(\.command.command) == [.key([KeyChord(.cmd, .character("k"))])])
        let audit = await rig.audit.records.map(\.command)
        #expect(audit == ["open-app \"Slack\"", "key cmd+k"])
    }

    // MARK: - Anything else goes to the model

    @Test(.timeLimit(.minutes(1)))
    func otherRequestsGoToTheModelAsBefore() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], settings: .quick, targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "open Slack and message Clay") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        #expect(sent.count == 1)
        #expect(sent.first?.userText == "open Slack and message Clay")
        #expect(sent.first?.receipts.isEmpty == true)
        #expect(desk.openAppLookups.isEmpty, "nothing ran")
    }

    @Test(.timeLimit(.minutes(1)))
    func withTheOptionOffTheModelWritesTheCommandAsBefore() async {
        let desk = Desk()
        var s = AgentSettings.quick
        s.quickRequests = false
        let rig = Rig(turns: [VM.turn(["open-app \"Slack\""]), VM.turn(["done \"Opened Slack\""])], settings: s, targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "open Slack") == .done(summary: "Opened Slack", verified: nil))
        #expect(await rig.actor.sent.count == 2)
    }

    // MARK: - Failures

    @Test(.timeLimit(.minutes(1)))
    func aProtectedAppEndsTheRequestAsFailedWithNoModelCall() async {
        for name in ["Keychain Access", "Second Hand"] {
            let desk = Desk()
            let rig = Rig(turns: [], settings: .quick, targets: desk, launcher: desk)
            let outcome = await rig.loop.run(task: "open \(name)")
            guard case .paused(.error(let reason)) = outcome else {
                Issue.record("\(name): \(outcome)")
                continue
            }
            #expect(reason.contains("is protected"), "\(reason)")
            #expect(await rig.actor.sent.isEmpty, "no model call")
            #expect(desk.frontPID == textEditPID)
            let audited = await rig.audit.records.first
            #expect(audited?.verdict == "block", "the block is audited")
            #expect(audited?.outcome?.contains("blocked") == true)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anAppThatDoesNotComeToTheFrontIsHandedToTheModel() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"Laggy is open\""])], settings: .quick, targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "open Laggy") == .done(summary: "Laggy is open", verified: nil))
        let sent = await rig.actor.sent
        #expect(sent.count == 1, "one model call, from the handover")
        #expect(sent.first?.userText == "open Laggy", "the request itself")
        #expect(sent.first?.receipts.map(\.modelText) == ["#1 failed: \(AgentLoop.didNotComeToFront("Laggy"))"])
        let notes = sent.first?.notes ?? []
        #expect(notes.contains(.text(QuickRequests.handOverNote(["open-app \"Laggy\""]))), "\(notes)")
    }

    @Test(.timeLimit(.minutes(1)))
    func theRestOfAChainDoesNotRunAfterAFailure() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], settings: .quick, targets: desk, launcher: desk)
        _ = await rig.loop.run(task: "open Laggy and press command k")
        #expect(await rig.hands.records.isEmpty, "the key does not go to the app in front instead")
        #expect(await rig.actor.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func userInputDuringAQuickRequestStopsItLikeAnyOther() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .quick, targets: desk, launcher: desk)
        await rig.hands.interrupt(atSeq: 1, kind: .mouse)
        let outcome = await rig.loop.run(task: "press command k")
        #expect(outcome == .paused(.userInterrupt(.mouse)))
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.hands.abortReasons.contains("user input"))
    }

    // MARK: - A session that stays open

    @Test(.timeLimit(.minutes(1)))
    func theSessionStaysOpenAndTheNextModelRequestKnowsTheQuickOne() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"Searched\""])], settings: .quickOpen, targets: desk, launcher: desk)
        let (seen, follower) = follow(rig.loop)
        defer { follower.cancel() }
        #expect(await rig.loop.submitRequest("now search for Clay"))
        await rig.loop.endConversation()
        let outcome = await rig.loop.run(task: "open Slack")
        #expect(outcome == .done(summary: "Searched", verified: nil), "the last request's result")
        let sent = await rig.actor.sent
        #expect(sent.count == 1, "only the second request went to the model")
        #expect(sent.first?.userText == "now search for Clay")
        let notes = sent.first?.notes ?? []
        #expect(notes.first == .nextRequest)
        #expect(notes.contains(.text(QuickRequests.finishedNote(["\"open Slack\": Opened Slack."]))), "\(notes)")
        #expect(await eventually { seen.all.count >= 4 })
        #expect(seen.all == ["quick:1", "finished:Opened Slack.:true", "turn:1", "finished:Searched:nil"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuickRequestAfterAModelRequestWorksToo() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"Typed\""])], settings: .quickOpen, targets: desk, launcher: desk)
        #expect(await rig.loop.submitRequest("press return"))
        await rig.loop.endConversation()
        let outcome = await rig.loop.run(task: "type the date")
        #expect(outcome == .done(summary: "Pressed Return.", verified: nil))
        #expect(await rig.actor.sent.count == 1)
        #expect(await rig.hands.records.map(\.command.command) == [.key([KeyChord([], .named(.return))])])
    }

    // MARK: - The timing log

    @Test(.timeLimit(.minutes(1)))
    func theLocalStepHasItsOwnLineWithNoRequestSent() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-quick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let desk = Desk()
        var s = AgentSettings.quickOpen
        s.timingLogDirectory = folder
        let rig = Rig(turns: [VM.turn(["done \"Searched\""])], settings: s, targets: desk, launcher: desk)
        #expect(await rig.loop.submitRequest("now search for Clay"))
        await rig.loop.endConversation()
        _ = await rig.loop.run(task: "open Slack")
        rig.loop.flushTimingLog()
        let lines = try timingLines(folder)
        try #require(lines.count == 2)
        #expect(lines[0].local == 1)
        #expect(lines[0].requestsSent == 0)
        #expect(lines[0].commands == 1)
        #expect(lines[0].end == .done)
        #expect(lines[0].sendToFirstTokenMs == nil)
        #expect(lines[0].request == 1)
        #expect(lines[1].local == nil, "a model turn")
        #expect(lines[1].request == 2)
        #expect(lines[1].turn == 1)
        let text = try String(contentsOf: folder.appending(path: try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).first)), encoding: .utf8)
        #expect(!text.lowercased().contains("slack"), "numbers only: no request text")
        #expect(!text.lowercased().contains("clay"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aSpokenRequestLogsTheTimeFromTheLastWordsToItsStart() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-quick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let desk = Desk()
        var s = AgentSettings.quickOpen
        s.timingLogDirectory = folder
        let rig = Rig(turns: [VM.turn(["done \"one\""])], settings: s, targets: desk, launcher: desk)
        let run = Task { await rig.loop.run(task: "type the date") }
        #expect(await eventually { await rig.loop.state == .waitingForUser(.nextRequest) })
        rig.clock.freeze()
        let now = rig.clock.now()
        let words = MonotonicInstant(nanoseconds: now.nanoseconds - 950_000_000) // 950 ms before
        await rig.loop.userFinishedSpeaking(Utterance(text: "Open Slack.", lastWordsAt: words, endPauseMs: 350, silenceMs: 372, endedBy: .audioPause))
        rig.clock.thaw()
        #expect(await eventually {
            let number = await rig.loop.requestNumber
            let state = await rig.loop.state
            return number == 2 && state == .waitingForUser(.nextRequest)
        })
        await rig.loop.endConversation()
        _ = await run.value
        rig.loop.flushTimingLog()
        let lines = try timingLines(folder)
        try #require(lines.count == 2)
        #expect(lines[0].lastSpeechToRequestMs == nil, "a typed request")
        #expect(lines[0].speechEndPauseMs == nil)
        let spoken = try #require(lines[1].lastSpeechToRequestMs)
        #expect(spoken >= 950)
        #expect(spoken < 1200)
        #expect(lines[1].speechEndPauseMs == 350, "the pause in force for these words")
        #expect(lines[1].speechSilenceMs == 372)
        #expect(lines[1].speechEndedBy == UtteranceEndRule.audioPause.rawValue)
        #expect(lines[0].speechSilenceMs == nil, "a typed request")
        #expect(lines[0].speechEndedBy == nil)
        #expect(lines[1].local == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSpokenFirstRequestLogsItsSpeechTimingFromWhenItWasRequested() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-quick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let desk = Desk()
        var s = AgentSettings.quick
        s.timingLogDirectory = folder
        let rig = Rig(turns: [], settings: s, targets: desk, launcher: desk)
        let now = rig.clock.now()
        let words = MonotonicInstant(nanoseconds: now.nanoseconds - 700_000_000)
        let spoken = Utterance(text: "Open Slack.", lastWordsAt: words, endPauseMs: 800, silenceMs: 815, endedBy: .recognizerPause)
        // The session took 200 ms to start: the request began then, not when the loop started.
        _ = await rig.loop.run(task: "Open Slack.", startupNanoseconds: 200_000_000, spoken: spoken)
        rig.loop.flushTimingLog()
        let lines = try timingLines(folder)
        try #require(lines.count == 1)
        let ms = try #require(lines[0].lastSpeechToRequestMs)
        #expect(ms >= 500)
        #expect(ms < 650)
        #expect(lines[0].speechEndPauseMs == 800)
        #expect(lines[0].speechSilenceMs == 815)
        #expect(lines[0].speechEndedBy == UtteranceEndRule.recognizerPause.rawValue)
    }
}

// MARK: - `done` after `open-app` (change 2)

@Suite(.serialized)
struct DoneAfterOpenAppTests {
    @Test(.timeLimit(.minutes(1)))
    func doneAfterAVerifiedOpenAppEndsTheRequestInOneTurn() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["open-app \"Slack\"", "done \"Opened Slack\""])], settings: .testing, targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "open Slack") == .done(summary: "Opened Slack", verified: nil))
        #expect(await rig.actor.sent.count == 1, "no second turn just to say done")
    }

    @Test(.timeLimit(.minutes(1)))
    func doneAfterAnOpenAppThatFailedWaits() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["open-app \"Laggy\"", "done \"Opened\""]), VM.turn(["done \"Not open\""])],
                      settings: .testing, targets: desk, launcher: desk)
        #expect(await rig.loop.run(task: "open Laggy") == .done(summary: "Not open", verified: nil))
        #expect(await rig.actor.sent.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func doneAfterOpenAppAndAKeyOrAClickStillWaits() async {
        for line in ["key cmd+k", "click 300,300"] {
            let desk = Desk()
            let rig = Rig(turns: [VM.turn(["open-app \"Slack\"", line, "done \"early\""]), VM.turn(["done \"seen\""])],
                          settings: .testing, targets: desk, launcher: desk)
            #expect(await rig.loop.run(task: "open Slack and do it") == .done(summary: "seen", verified: nil), "\(line)")
            let sent = await rig.actor.sent
            #expect(sent.count == 2, "\(line)")
            #expect(sent.last?.receipts.last?.isHeldBack == true, "\(line): the done was held back")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func doneAfterAKeyAloneStillWaits() async {
        let rig = Rig(turns: [VM.turn(["key cmd+k", "done \"early\""]), VM.turn(["done \"seen\""])], settings: .testing)
        #expect(await rig.loop.run(task: "do it") == .done(summary: "seen", verified: nil))
        #expect(await rig.actor.sent.count == 2)
    }
}
