import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// Starting while the user talks (docs/agent-loop.md, "Starting while the user talks"): the app a
// request begins with opens before the sentence ends, and the request's first model turn goes out
// on a stable draft, its reply held until the utterance ends.

private let textEditPID: Int32 = 41
private let slackPID: Int32 = 50
private let safariPID: Int32 = 55
private let window = CGRect(x: 200, y: 100, width: 800, height: 600)

/// A desk: TextEdit in front with its document focused; Slack, Safari and Keychain Access can be
/// opened. Counts the apps it opened.
private final class Desk: TargetIdentifying, AppLauncher, @unchecked Sendable {
    private let front = Mutex<Int32>(textEditPID)
    private let opened = Mutex<[String]>([])
    let slack = LaunchableApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", path: "/Applications/Slack.app", isRunning: true)
    let safari = LaunchableApp(name: "Safari", bundleID: "com.apple.Safari", path: "/Applications/Safari.app")
    let keychain = LaunchableApp(name: "Keychain Access", bundleID: "com.apple.keychainaccess",
                                 path: "/System/Applications/Utilities/Keychain Access.app")

    var frontPID: Int32 { front.withLock { $0 } }
    /// The apps `open` was asked for, by name, in order.
    var opens: [String] { opened.withLock { $0 } }

    private func pid(_ app: LaunchableApp) -> Int32 {
        switch app.bundleID {
        case slack.bundleID: slackPID
        case safari.bundleID: safariPID
        default: 99
        }
    }

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        let f = front.withLock { $0 }
        return TargetIdentity(pid: f, frontmostPID: f, element: TargetToken("\(f)-focus"), window: TargetToken("\(f)-window"),
                              appName: "App \(f)", roleDescription: "text area", bundleID: f == slackPID ? slack.bundleID : "com.apple.TextEdit",
                              role: "AXTextArea", takesText: true)
    }

    func appFacts(pid: Int32) async -> AppFacts? { AppFacts(name: "App \(pid)", isRegular: true, focusedWindowFrame: window) }
    func apps(named name: String) async -> [LaunchableApp] { find(name) }
    func candidates(named name: String) async -> [LaunchableApp] { find(name) }
    func reuse(_ found: [LaunchableApp], named name: String) async -> [LaunchableApp] { found }

    private func find(_ name: String) -> [LaunchableApp] {
        [slack, safari, keychain].filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func open(_ app: LaunchableApp) async -> Bool {
        opened.withLock { $0.append(app.name) }
        front.withLock { $0 = pid(app) }
        return true
    }

    func isInFront(_ app: LaunchableApp) async -> Bool { front.withLock { $0 } == pid(app) }

    /// Another app comes to the front (the user switched while talking).
    func bringToFront(_ pid: Int32) { front.withLock { $0 = pid } }
}

private extension AgentSettings {
    /// Quick requests on (the app's default), as the early `open-app` needs them.
    static var early: AgentSettings {
        var s = AgentSettings.testing
        s.quickRequests = true
        s.openAppWaitMs = 600
        return s
    }

    static var earlyOpen: AgentSettings {
        var s = early
        s.staysOpenAfterDone = true
        return s
    }
}

/// The loop's updates, as short words.
private final class Seen: Sendable {
    private let items = Mutex<[String]>([])
    func add(_ s: String) { items.withLock { $0.append(s) } }
    var all: [String] { items.withLock { $0 } }
}

private func follow(_ loop: AgentLoop) -> (Seen, Task<Void, Never>) {
    let seen = Seen()
    let task = Task {
        for await u in loop.updates {
            switch u {
            case .turnStarted(let n): seen.add("turn:\(n)")
            case .quickRequest(let n): seen.add("quick:\(n)")
            case .question: seen.add("question")
            case .confirmationNeeded: seen.add("confirm")
            case .receipt(let r): seen.add("receipt:\(r.seq)")
            case .thought: seen.add("thought")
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

private func openedNote(_ done: String) -> TurnNote { .text(EarlyStart.openedNote(done)) }

// MARK: - The rules

@Test func onlyACompleteOpenAppClauseFollowedByMoreWordsOrAPauseOpensEarly() {
    #expect(EarlyStart.openClause("open Slack and search for Clay", stable: false) == ["slack"])
    #expect(EarlyStart.openClause("Open Slack, then search", stable: false) == ["slack"])
    #expect(EarlyStart.openClause("please open the Notes app and then make a list", stable: false) == ["notes", "the notes"])
    #expect(EarlyStart.openClause("switch to Safari and", stable: false) == nil, "nothing after the joiner yet")
    #expect(EarlyStart.openClause("open Slack", stable: false) == nil, "the name may still grow")
    #expect(EarlyStart.openClause("open Slack", stable: true) == ["slack"], "the user paused")
    #expect(EarlyStart.openClause("open Slack and", stable: true) == ["slack"])
    for words in ["press command k and then type hello", "scroll down and click it", "type hello and press return",
                  "click the button and open Slack", "search for Clay and open Slack", "open"] {
        #expect(EarlyStart.openClause(words, stable: false) == nil, "\(words)")
        #expect(EarlyStart.openClause(words, stable: true) == nil, "\(words)")
    }
    #expect(EarlyStart.mayOpenApp("open Sl"))
    #expect(EarlyStart.mayOpenApp("Switch to"))
    #expect(!EarlyStart.mayOpenApp("press command"))
    #expect(!EarlyStart.mayOpenApp("openly"))
}

@Test func draftsAndFinalWordsAreComparedWithoutCasePunctuationOrSpacing() {
    #expect(EarlyStart.normalized("Search for Clay, then  open his DMs.") == EarlyStart.normalized("search for clay then open his dms"))
    #expect(EarlyStart.normalized("Set it to 3.5") != EarlyStart.normalized("set it to 35"), "a mark inside a number counts")
    #expect(EarlyStart.normalized("What is 2+2?") != EarlyStart.normalized("what is 2-2"))
    #expect(EarlyStart.normalized("search for clay") != EarlyStart.normalized("search for clay's notes"))
    #expect(EarlyStart.normalized(" ...! ").isEmpty)
}

// MARK: - Change 1: the app opens while the user is still speaking

@Suite(.serialized)
struct EarlyOpenAppTests {
    @Test(.timeLimit(.minutes(1)))
    func theNamedAppOpensOnceBeforeTheUtteranceEndsAndTheModelIsTold() async throws {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"Searched\""])], settings: .early, targets: desk, launcher: desk)
        let loop = rig.loop
        await loop.hearDraft("open Slack", stable: false)
        await loop.hearDraft("open Slack and", stable: false)
        #expect(desk.opens.isEmpty, "not before a joiner and one more word")
        await loop.hearDraft("open Slack and search", stable: false)
        #expect(await eventually { desk.frontPID == slackPID }, "opened while the user speaks")
        await loop.hearDraft("open Slack and search for", stable: false)
        await loop.hearDraft("open Slack and search for Clay", stable: true)
        #expect(await loop.state == .idle, "nothing runs: the request has not started")
        let outcome = await loop.run(task: "Open Slack and search for Clay.")
        #expect(outcome == .done(summary: "Searched", verified: nil))
        #expect(desk.opens == ["Slack"], "once")
        let sent = await rig.actor.sent
        try #require(sent.count == 1, "one model turn: the early call, taken")
        #expect(sent[0].notes.contains(openedNote(AgentLoop.opened("Slack"))), "the model is told the app is open: \(sent[0].notes)")
        let audit = await rig.audit.records.map(\.command)
        #expect(audit == ["open-app \"Slack\"", "done \"Searched\""], "audited like any command, before the request's own turn")
    }

    @Test(.timeLimit(.minutes(1)))
    func aSessionWaitingForTheNextRequestOpensItEarlyWithoutABargeIn() async throws {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"first\""]), VM.turn(["done \"Searched\""])], settings: .earlyOpen, targets: desk, launcher: desk)
        let loop = rig.loop
        let run = Task { await loop.run(task: "type the date") }
        #expect(await eventually { await loop.state == .waitingForUser(.nextRequest) })
        await loop.userStartedSpeaking()
        await loop.hearDraft("open Slack and search", stable: false)
        #expect(await eventually { desk.frontPID == slackPID })
        #expect(await loop.state == .waitingForUser(.nextRequest), "still waiting: the speech is not a barge-in")
        #expect(await !rig.hands.abortReasons.contains("user input"))
        await loop.userFinishedSpeaking(Utterance(text: "open Slack and search for Clay"))
        #expect(await eventually { await rig.actor.sent.count == 2 })
        let second = try #require(await rig.actor.sent.last)
        #expect(second.userText == "open Slack and search for Clay")
        #expect(second.notes.first == .nextRequest)
        #expect(second.notes.contains(openedNote(AgentLoop.opened("Slack"))), "\(second.notes)")
        #expect(desk.opens == ["Slack"])
        await loop.endConversation()
        _ = await run.value
    }

    @Test(.timeLimit(.minutes(1)))
    func aWholeQuickChainRunsOnlyThePartsNotDoneYet() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .early, targets: desk, launcher: desk)
        await rig.loop.hearDraft("open Slack and press command k", stable: false)
        #expect(await eventually { desk.frontPID == slackPID })
        #expect(await rig.hands.records.isEmpty, "the key waits for the end of the sentence")
        let outcome = await rig.loop.run(task: "Open Slack and press command K.")
        #expect(outcome == .done(summary: "Opened Slack. Pressed Command-K.", verified: nil))
        #expect(desk.opens == ["Slack"], "not opened again")
        #expect(await rig.hands.records.map(\.command.command) == [.key([KeyChord(.cmd, .character("k"))])])
        #expect(await rig.actor.sent.isEmpty, "no model call")
    }

    @Test(.timeLimit(.minutes(1)))
    func aChainOfOnlyTheOpenedAppEndsWithNothingMoreToRun() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .early, targets: desk, launcher: desk)
        await rig.loop.hearDraft("open Slack", stable: true)
        #expect(await eventually { desk.frontPID == slackPID })
        #expect(await rig.loop.run(task: "open Slack") == .done(summary: "Opened Slack.", verified: true))
        #expect(desk.opens == ["Slack"])
        #expect(await rig.actor.sent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aProtectedAppIsBlockedAndNothingIsOpened() async throws {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"no\""])], settings: .early, targets: desk, launcher: desk)
        await rig.loop.hearDraft("open Keychain Access and copy the password", stable: false)
        #expect(await eventually { await rig.audit.records.count == 1 })
        let audited = try #require(await rig.audit.records.first)
        #expect(audited.verdict == "block")
        #expect(desk.opens.isEmpty)
        #expect(desk.frontPID == textEditPID)
        _ = await rig.loop.run(task: "open Keychain Access and copy the password")
        let notes = await rig.actor.sent.first?.notes ?? []
        #expect(!notes.contains { if case .text(let t) = $0 { t.contains("While the user was still speaking") } else { false } },
                "nothing was opened, so nothing is said")
    }

    @Test(.timeLimit(.minutes(1)))
    func aKeyAScrollOrTypingNeverRunsEarly() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .early, targets: desk, launcher: desk, actorCanRetract: false)
        for words in ["press command k and then open Slack", "scroll down and open Slack", "type hello and press return", "press return"] {
            await rig.loop.hearDraft(words, stable: false)
            await rig.loop.hearDraft(words, stable: true)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.audit.records.isEmpty)
        #expect(desk.opens.isEmpty)
        #expect(await rig.actor.sent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func whenTheRecognizerChangesItsMindNothingIsUndone() async throws {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], settings: .early, targets: desk, launcher: desk)
        await rig.loop.hearDraft("open Slack and search", stable: false)
        #expect(await eventually { desk.frontPID == slackPID })
        _ = await rig.loop.run(task: "open Slacker and search")
        #expect(desk.frontPID == slackPID, "the app stays open")
        let sent = try #require(await rig.actor.sent.first)
        #expect(sent.userText == "open Slacker and search")
        #expect(!sent.notes.contains(openedNote(AgentLoop.opened("Slack"))), "the request does not begin with it: not mentioned")
    }

    @Test(.timeLimit(.minutes(1)))
    func withQuickRequestsOffNoAppOpensEarly() async {
        let desk = Desk()
        var s = AgentSettings.early
        s.quickRequests = false
        let rig = Rig(turns: [], settings: s, targets: desk, launcher: desk, actorCanRetract: false)
        await rig.loop.hearDraft("open Slack and search for Clay", stable: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(desk.opens.isEmpty)
    }
}

// MARK: - Change 2: the first model turn goes out on a stable draft

@Suite(.serialized)
struct EarlyCallTests {
    @Test(.timeLimit(.minutes(1)))
    func aMatchingDraftsHeldCommandsRunAtTheEndWithNoSecondCall() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"clicked\""])])
        let (seen, follower) = follow(rig.loop)
        defer { follower.cancel() }
        await rig.loop.hearDraft("click the blue button", stable: true)
        #expect(await eventually { await rig.actor.finishedAt.count == 1 }, "the whole reply came while the user spoke")
        #expect(await rig.hands.records.isEmpty, "held")
        #expect(await rig.loop.state == .idle)
        #expect(!seen.all.contains("turn:1"), "no turn shows before the request starts")
        let outcome = await rig.loop.run(task: "Click the blue button.")
        #expect(outcome == .done(summary: "clicked", verified: nil))
        let sent = await rig.actor.sent
        #expect(sent.count == 2, "the first turn was the early call: no second call for it; the next turn sees the click")
        #expect(sent.first?.userText == "click the blue button")
        #expect(sent.last?.receipts.map(\.modelText) == ["#1 ok"], "the held click ran at the end of the utterance")
        #expect(await rig.actor.retractions == 0)
        #expect(await rig.hands.records.map(\.command.command) == [.click(at: ActionPoint(10, 10), button: .left, count: 1)])
        #expect(await eventually { seen.all.contains("turn:1") })
    }

    @Test(.timeLimit(.minutes(1)))
    func otherFinalWordsTakeTheCallBackAndLeaveNoTrace() async throws {
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"early\""]), VM.turn(["done \"final\""])])
        let (seen, follower) = follow(rig.loop)
        defer { follower.cancel() }
        await rig.loop.hearDraft("click the blue", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 1 })
        let outcome = await rig.loop.run(task: "click the blue button")
        #expect(outcome == .done(summary: "final", verified: nil))
        #expect(await rig.actor.sent.count == 2)
        #expect(await rig.actor.retractions == 1)
        let history = await rig.actor.history
        #expect(history.map(\.userText) == ["click the blue button"], "only the request's own turn stays in the model's history")
        #expect(await rig.hands.records.isEmpty, "nothing of the early reply ran")
        #expect(await rig.audit.records.map(\.command) == ["done \"final\""], "only the request's own turn is audited")
        #expect(await eventually { seen.all.contains("receipt:1") })
        let turns = seen.all.filter { $0.hasPrefix("turn:") }
        let receipts = seen.all.filter { $0.hasPrefix("receipt") }
        #expect(turns == ["turn:1"], "one turn in the record")
        #expect(receipts == ["receipt:1"], "the done's receipt only")
    }

    @Test(.timeLimit(.minutes(1)))
    func aNewerDraftReplacesTheOlderCall() async throws {
        let rig = Rig(turns: [VM.turn(ttftMs: 3000, ["done \"old\""]), VM.turn(["done \"new\""])])
        await rig.loop.hearDraft("search for the", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 1 })
        await rig.loop.hearDraft("search for the latest report", stable: false)
        #expect(await eventually { await rig.actor.retractions == 1 }, "newer words take the old call back")
        await rig.loop.hearDraft("search for the latest report", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 2 })
        #expect(await rig.loop.run(task: "Search for the latest report.") == .done(summary: "new", verified: nil))
        #expect(await rig.actor.sent.count == 2, "the newer call was taken")
        #expect(await rig.actor.history.map(\.userText) == ["search for the latest report"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aStopTakesTheCallBack() async {
        let rig = Rig(turns: [VM.turn(ttftMs: 5000, ["done \"x\""])])
        await rig.loop.hearDraft("search for the latest report", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 1 })
        await rig.loop.stop()
        #expect(await eventually { await rig.actor.retractions == 1 })
        #expect(await rig.actor.history.isEmpty)
        #expect(await rig.actor.finishReasons == [.interrupted])
    }

    @Test(.timeLimit(.minutes(1)))
    func theEndOfAConversationTakesTheCallBack() async throws {
        var s = AgentSettings.testing
        s.staysOpenAfterDone = true
        s.maxSpeechWaitMs = 1000
        s.nextRequestIdleMs = 500
        let rig = Rig(turns: [VM.turn(["done \"one\""]), VM.turn(ttftMs: 20_000, ["done \"two\""])], settings: s)
        let run = Task { await rig.loop.run(task: "type the date") }
        #expect(await eventually { await rig.loop.state == .waitingForUser(.nextRequest) })
        await rig.loop.userStartedSpeaking()
        await rig.loop.hearDraft("search for the latest report", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 2 })
        // The speech wait, then the idle limit, pass: the conversation ends.
        #expect(await run.value == .done(summary: "one", verified: nil))
        #expect(await eventually { await rig.actor.retractions == 1 })
        #expect(await rig.actor.history.map(\.userText) == ["type the date"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aStopWhileWaitingForTheNextRequestTakesTheCallBack() async {
        var s = AgentSettings.testing
        s.staysOpenAfterDone = true
        let rig = Rig(turns: [VM.turn(["done \"one\""]), VM.turn(ttftMs: 20_000, ["done \"two\""])], settings: s)
        let run = Task { await rig.loop.run(task: "type the date") }
        #expect(await eventually { await rig.loop.state == .waitingForUser(.nextRequest) })
        await rig.loop.userStartedSpeaking()
        await rig.loop.hearDraft("search for the latest report", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 2 })
        #expect(await rig.loop.endIfWaitingForNextRequest())
        #expect(await run.value == .done(summary: "one", verified: nil))
        #expect(await eventually { await rig.actor.retractions == 1 })
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldQuestionOrConfirmShowsOnlyAfterTheUtteranceEnds() async throws {
        for (line, kind) in [("ask \"Which report?\"", "question"), ("confirm \"Delete it?\"", "confirm")] {
            let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])])
            let (seen, follower) = follow(rig.loop)
            await rig.loop.hearDraft("delete the old report", stable: true)
            #expect(await eventually { await rig.actor.finishedAt.count == 1 }, "\(kind): the reply is in")
            try? await Task.sleep(nanoseconds: 50_000_000)
            #expect(!seen.all.contains(kind), "\(kind): no prompt while the user speaks")
            #expect(await rig.loop.pendingPromptID == nil)
            #expect(await rig.loop.state == .idle)
            let run = Task { await rig.loop.run(task: "Delete the old report.") }
            #expect(await eventually { await rig.loop.pendingPromptID != nil }, "\(kind): the prompt shows once the request starts")
            if kind == "question" { await rig.loop.answerPending("the March one") } else { await rig.loop.confirmPending(true) }
            #expect(await run.value == .done(summary: "ok", verified: nil), "\(kind)")
            #expect(seen.all.contains(kind))
            follower.cancel()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func requestApprovalReadsTheFinalWordsNotTheDraft() async throws {
        let policy = WordsPolicy()
        let rig = Rig(turns: [VM.turn(["type \"hello\""]), VM.turn(["done \"typed\""])], safety: policy)
        await rig.loop.hearDraft("type hello in the box", stable: true)
        #expect(await eventually { await rig.actor.finishedAt.count == 1 })
        #expect(policy.seen.isEmpty, "nothing is reviewed while the user speaks")
        #expect(await rig.loop.run(task: "Type hello in the box.") == .done(summary: "typed", verified: nil))
        #expect(await rig.actor.sent.count == 2, "the early call was the first turn")
        #expect(await rig.actor.sent.first?.userText == "type hello in the box", "the model saw the draft")
        #expect(!policy.seen.isEmpty)
        #expect(policy.seen.allSatisfy { $0 == RequestWords(["Type hello in the box."]) }, "the final words: \(policy.seen)")
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuickRequestMakesNoEarlyModelCall() async {
        let desk = Desk()
        let rig = Rig(turns: [], settings: .early, targets: desk, launcher: desk)
        await rig.loop.hearDraft("press command k", stable: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.loop.run(task: "press command k") == .done(summary: "Pressed Command-K.", verified: nil))
        #expect(await rig.actor.sent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSessionThatCannotTakeATurnBackGetsNoEarlyCall() async {
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], actorCanRetract: false)
        await rig.loop.hearDraft("search for the latest report", stable: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await rig.actor.sent.isEmpty)
        #expect(await rig.loop.run(task: "search for the latest report") == .done(summary: "ok", verified: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func aSetupWithAPlannerKeepsThePlannerPath() async {
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], roles: [.planner: [VM.reply("1. search")]])
        await rig.loop.prepare(draft: "search for the latest report")
        await rig.loop.hearDraft("search for the latest report", stable: true)
        #expect(await eventually { await rig.role(.planner)?.sent.count == 1 }, "the plan starts as before")
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(await rig.actor.sent.isEmpty, "no early actor call: its first turn carries the plan")
    }

    @Test(.timeLimit(.minutes(1)))
    func anotherAppInFrontAtTheEndTakesTheCallBack() async {
        let desk = Desk()
        let rig = Rig(turns: [VM.turn(["click 10,10", "done \"early\""]), VM.turn(["done \"fresh\""])], settings: .early, targets: desk,
                      launcher: desk)
        // Not a quick request (a click by label is one, and makes no early call).
        await rig.loop.hearDraft("find the blue button", stable: true)
        #expect(await eventually { await rig.actor.finishedAt.count == 1 })
        desk.bringToFront(safariPID) // the user switched apps while talking
        #expect(await rig.loop.run(task: "find the blue button") == .done(summary: "fresh", verified: nil))
        #expect(await rig.actor.retractions == 1)
        #expect(await rig.hands.records.isEmpty)
    }

    // MARK: - The timing log

    @Test(.timeLimit(.minutes(1)))
    func theRequestsFirstLineSaysWhatStartedEarly() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-early-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let desk = Desk()
        var s = AgentSettings.early
        s.timingLogDirectory = folder
        let rig = Rig(turns: [VM.turn(ttftMs: 3000, ["done \"old\""]), VM.turn(["done \"Searched\""])], settings: s, targets: desk, launcher: desk)
        await rig.loop.hearDraft("open Slack and search for", stable: true)
        #expect(await eventually { desk.frontPID == slackPID })
        #expect(await eventually { await rig.actor.sent.count == 1 })
        await rig.loop.hearDraft("open Slack and search for Clay", stable: true)
        #expect(await eventually { await rig.actor.sent.count == 2 })
        #expect(await eventually { await rig.actor.finishedAt.count == 2 })
        rig.clock.freeze()
        let before = rig.clock.now()
        rig.clock.thaw()
        #expect(await rig.loop.run(task: "Open Slack and search for Clay") == .done(summary: "Searched", verified: nil))
        let sentAt = try #require(await rig.actor.sentAt.last)
        rig.loop.flushTimingLog()
        let lines = try timingLines(folder)
        try #require(lines.count == 1)
        #expect(lines[0].earlyRequest == 1)
        let ahead = try #require(lines[0].earlyRequestMs)
        let gap: Double = Double(before.nanoseconds - sentAt.nanoseconds) / 1_000_000
        let atLeast: Double = gap - 1
        #expect(ahead >= atLeast, "sent at least that long before the request started")
        #expect(lines[0].earlyCallsCancelled == 1, "the older draft's call")
        #expect(lines[0].appOpenedEarly == 1)
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).first)
        let text = try String(contentsOf: folder.appending(path: name), encoding: .utf8).lowercased()
        #expect(!text.contains("slack"), "numbers only")
        #expect(!text.contains("clay"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aRequestWithNothingEarlyHasNoneOfTheFields() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-early-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], settings: s)
        _ = await rig.loop.run(task: "search for the report")
        rig.loop.flushTimingLog()
        let line = try #require(try timingLines(folder).first)
        #expect(line.earlyRequest == nil)
        #expect(line.earlyRequestMs == nil)
        #expect(line.earlyCallsCancelled == nil)
        #expect(line.appOpenedEarly == nil)
    }
}

/// Records the request words every review got; allows everything.
private final class WordsPolicy: SafetyPolicy, @unchecked Sendable {
    private let words = Mutex<[RequestWords?]>([])
    var seen: [RequestWords?] { words.withLock { $0 } }
    func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict { .allow }
    func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?, request: RequestWords?) -> SafetyVerdict {
        words.withLock { $0.append(request) }
        return .allow
    }
}
