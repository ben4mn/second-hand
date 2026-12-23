import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// Quick clicks by label, typing and named shortcuts in the loop (docs/agent-loop.md, "Quick
// requests"): the loop writes the command a model would write (`click "Send"`, `type "hello"`,
// `key cmd+c`) and runs it through `process`, with no model call. The rig's pictures map one to
// one onto screen points.

private let textEditPID: Int32 = 41
private let slackPID: Int32 = 50
private let terminalPID: Int32 = 60
private let window = CGRect(x: 200, y: 100, width: 800, height: 600)

private func element(_ id: Int, _ role: ElementRole, _ label: String, _ x: Int, _ y: Int) -> ScreenElement {
    ScreenElement(id: ElementID(id), role: role, label: label, frame: CGRect(x: x, y: y, width: 60, height: 30))
}

private func snapshot(_ app: String, pid: Int32, _ elements: [ScreenElement], serial: UInt64) -> ElementSnapshot {
    ElementSnapshot(serial: serial, pid: pid, appName: app, windowTitle: app, elements: elements)
}

/// TextEdit's window: a Save button, a Bold button with its shortcut, two Cancel buttons, a 7.
private let textEditList = snapshot("TextEdit", pid: textEditPID, [
    element(1, .button, "Save…", 300, 120), element(2, .button, "Bold (⌘B)", 380, 120), element(3, .button, "Cancel", 460, 120),
    element(4, .button, "Cancel", 540, 120), element(5, .button, "7", 620, 120), element(6, .button, "Return", 700, 120),
], serial: 1)

/// Slack's window: a Send button, a Send link and the message field.
private let slackList = snapshot("Slack", pid: slackPID, [
    element(1, .field, "Message", 300, 600), element(2, .button, "Send", 900, 600), element(3, .link, "Send", 900, 200),
], serial: 2)

private let terminalList = snapshot("Terminal", pid: terminalPID, [element(1, .button, "Send", 300, 300)], serial: 3)

/// A desk: TextEdit in front; its focus takes typing unless a test says otherwise. Slack can be
/// opened. The element list is the front app's.
private final class Desk: TargetIdentifying, AppLauncher, ElementSource, @unchecked Sendable {
    private struct State {
        var front: Int32 = textEditPID
        var takesText = true
        var reads: [(pid: Int32, at: MonotonicInstant?)] = []
        var openedAt: MonotonicInstant?
        /// Lists by front app, then the next one after each read (a list that changes).
        var lists: [Int32: [ElementSnapshot]] = [textEditPID: [textEditList], slackPID: [slackList], terminalPID: [terminalList]]
    }

    private let state = Mutex(State())
    private let clockBox = Mutex<VirtualClock?>(nil)
    let slack = LaunchableApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", path: "/Applications/Slack.app", isRunning: true)

    init(front: Int32 = textEditPID, takesText: Bool = true) {
        state.withLock {
            $0.front = front
            $0.takesText = takesText
        }
    }

    func use(_ clock: VirtualClock) { clockBox.withLock { $0 = clock } }
    private var now: MonotonicInstant? { clockBox.withLock { $0 }?.now() }

    var frontPID: Int32 { state.withLock { $0.front } }
    /// Each element list read: the app in front then, and when.
    var reads: [(pid: Int32, at: MonotonicInstant?)] { state.withLock { $0.reads } }
    var openedAt: MonotonicInstant? { state.withLock { $0.openedAt } }

    /// The lists the front app shows, one per read, the last one from then on.
    func setLists(_ lists: [ElementSnapshot], for pid: Int32) { state.withLock { $0.lists[pid] = lists } }

    // MARK: TargetIdentifying

    func identity(at point: CGPoint?) async -> TargetIdentity? {
        let (f, text) = state.withLock { ($0.front, $0.takesText) }
        return TargetIdentity(pid: f, frontmostPID: f, element: TargetToken("\(f)-focus"), window: TargetToken("\(f)-window"),
                              appName: "App \(f)", roleDescription: text ? "text area" : "group", bundleID: bundle(f),
                              role: text ? "AXTextArea" : "AXGroup", takesText: text)
    }

    func appFacts(pid: Int32) async -> AppFacts? { AppFacts(name: "App \(pid)", isRegular: true, focusedWindowFrame: window) }

    private func bundle(_ pid: Int32) -> String {
        switch pid {
        case slackPID: "com.tinyspeck.slackmacgap"
        case terminalPID: "com.apple.Terminal"
        default: "com.apple.TextEdit"
        }
    }

    // MARK: AppLauncher

    func apps(named name: String) async -> [LaunchableApp] { [slack].filter { $0.name.caseInsensitiveCompare(name) == .orderedSame } }

    func open(_ app: LaunchableApp) async -> Bool {
        let at = now
        state.withLock {
            $0.front = slackPID
            $0.openedAt = at
        }
        return true
    }

    func isInFront(_ app: LaunchableApp) async -> Bool { state.withLock { $0.front } == slackPID }

    // MARK: ElementSource

    func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot? {
        let at = now
        return state.withLock { s in
            s.reads.append((s.front, at))
            guard var lists = s.lists[s.front], let first = lists.first else { return nil }
            if lists.count > 1 {
                lists.removeFirst()
                s.lists[s.front] = lists
            }
            return first
        }
    }

    func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss> {
        snapshot.element(id).map { .success($0.frame) } ?? .failure(.notListed)
    }
}

private extension AgentSettings {
    static var quick: AgentSettings {
        var s = AgentSettings.testing
        s.quickRequests = true
        s.openAppWaitMs = 600
        return s
    }
}

private func rig(_ desk: Desk, turns: [[VirtualModel.Step]] = [], roles: [ModelRole: [[VirtualModel.Step]]] = [:],
                 settings: AgentSettings = .quick, context: ActionContext = ActionContext(frontmostBundleID: "com.apple.TextEdit"),
                 targets: Bool = true, actorCanRetract: Bool = true) -> Rig {
    Rig(turns: turns, roles: roles, settings: settings, context: context, targets: targets ? desk : nil, elements: desk, launcher: desk,
        actorCanRetract: actorCanRetract) { clock, _ in desk.use(clock) }
}

private func clickAt(_ e: ScreenElement) -> Command {
    .click(at: ActionPoint(Int(e.frame.midX), Int(e.frame.midY)), button: .left, count: 1)
}

private func notRun(_ label: String) -> String { "\(Receipt.notRunPrefix)Second Hand found no one element labelled \"\(label)\"" }

private func ms(_ a: MonotonicInstant, _ b: MonotonicInstant) -> Double { b.seconds(since: a) * 1000 }

private func waitForConfirmation(_ loop: AgentLoop) async -> String? {
    for await state in loop.stateChanges { if case .waitingForUser(.confirmation(let r)) = state { return r } }
    return nil
}

@Suite(.serialized)
struct QuickClickLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func oneMatchClicksItWithNoModelCall() async {
        let desk = Desk()
        let r = rig(desk)
        let outcome = await r.loop.run(task: "Click save.")
        #expect(outcome == .done(summary: "Clicked Save.", verified: nil), "a click is not checked")
        #expect(await r.actor.sent.isEmpty, "no model call")
        let records = await r.hands.records
        #expect(records.map(\.command.command) == [clickAt(textEditList.elements[0])])
        #expect(records.map(\.command.sourceLine) == ["click \"Save…\""], "the command a model would write")
        #expect(desk.reads.count == 1, "one element list")
        #expect(await r.audit.records.map(\.command) == ["click 330,135"], "audited like any click")
    }

    @Test(.timeLimit(.minutes(1)))
    func aShortcutHintAndANumberWordDoNotStopTheMatch() async {
        for (task, index) in [("press bold", 1), ("click seven", 4)] {
            let desk = Desk()
            let r = rig(desk)
            _ = await r.loop.run(task: task)
            #expect(await r.hands.records.map(\.command.command) == [clickAt(textEditList.elements[index])], "\(task)")
            #expect(await r.actor.sent.isEmpty, "\(task)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func twoMatchesHandTheRequestToTheModel() async throws {
        let desk = Desk()
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
        #expect(await r.loop.run(task: "click cancel") == .done(summary: "ok", verified: nil))
        #expect(await r.hands.records.isEmpty, "nothing was clicked")
        let sent = try #require(await r.actor.sent.first)
        #expect(await r.actor.sent.count == 1)
        #expect(sent.userText == "click cancel")
        #expect(sent.receipts.map(\.modelText) == ["#1 \(notRun("cancel"))"])
        #expect(sent.notes.contains(.text(QuickRequests.handOverNote(["click \"cancel\""]))), "\(sent.notes)")
    }

    @Test(.timeLimit(.minutes(1)))
    func aTruncatedListHandsTheRequestToTheModelEvenWithOneMatch() async throws {
        for dropped in [0, 3] { // the walk ran out of time, or the cap cut rows
            let desk = Desk()
            desk.setLists([ElementSnapshot(serial: 9, pid: textEditPID, appName: "TextEdit", windowTitle: "TextEdit",
                                           elements: [element(1, .button, "Delete", 300, 300)], truncated: true, dropped: dropped)], for: textEditPID)
            let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
            #expect(await r.loop.run(task: "click delete") == .done(summary: "ok", verified: nil), "dropped \(dropped)")
            #expect(await r.hands.records.isEmpty, "dropped \(dropped): another Delete may be missing from the list")
            #expect(await r.actor.sent.count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aDisabledMatchIsNeverClicked() async {
        let desk = Desk()
        var off = element(1, .button, "Delete", 300, 300)
        off.enabled = false
        desk.setLists([snapshot("TextEdit", pid: textEditPID, [off, element(2, .button, "Keep", 400, 300)], serial: 9)], for: textEditPID)
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
        _ = await r.loop.run(task: "click delete")
        #expect(await r.hands.records.isEmpty)
        #expect(await r.actor.sent.count == 1, "the model takes it")
    }

    @Test(.timeLimit(.minutes(1)))
    func theSameLabelInTheWindowAndASheetHandsOver() async {
        let desk = Desk()
        desk.setLists([snapshot("TextEdit", pid: textEditPID, [element(1, .button, "Delete", 300, 300), element(2, .button, "Delete", 500, 400)],
                                serial: 9)], for: textEditPID) // the window's row button and the sheet's
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
        _ = await r.loop.run(task: "click delete")
        #expect(await r.hands.records.isEmpty)
        #expect(await r.actor.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func theLabelIsLookedUpWithItsLastWordsFirst() async {
        let desk = Desk()
        desk.setLists([snapshot("Shop", pid: textEditPID, [element(1, .button, "Buy now", 300, 300), element(2, .button, "Buy", 400, 300)],
                                serial: 9)], for: textEditPID)
        let r = rig(desk)
        #expect(await r.loop.run(task: "click buy now") == .done(summary: QuickRequests.clicked("Buy now"), verified: nil))
        let desk2 = Desk()
        desk2.setLists([snapshot("Mail", pid: textEditPID, [element(1, .button, "Send", 300, 300)], serial: 9)], for: textEditPID)
        let r2 = rig(desk2)
        #expect(await r2.loop.run(task: "click send please") == .done(summary: QuickRequests.clicked("Send"), verified: nil),
                "no Send please: then Send")
    }

    @Test(.timeLimit(.minutes(1)))
    func noMatchHandsTheRequestToTheModel() async throws {
        let desk = Desk()
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
        #expect(await r.loop.run(task: "press the blue button") == .done(summary: "ok", verified: nil))
        #expect(await r.hands.records.isEmpty)
        let sent = try #require(await r.actor.sent.first)
        #expect(sent.receipts.map(\.modelText) == ["#1 \(notRun("blue"))"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aRoleWordNarrowsTheMatch() async throws {
        let desk = Desk(front: slackPID)
        let r = rig(desk)
        #expect(await r.loop.run(task: "click the send button") == .done(summary: "Clicked Send.", verified: nil))
        let records = await r.hands.records
        #expect(records.map(\.command.command) == [clickAt(slackList.elements[1])])
        #expect(records.map(\.command.sourceLine) == ["click e2 \"Send\""], "by id: the link shares the label")
        #expect(await r.actor.sent.isEmpty)

        let desk2 = Desk(front: slackPID)
        let r2 = rig(desk2, turns: [VM.turn(["done \"ok\""])])
        _ = await r2.loop.run(task: "click send")
        #expect(await r2.hands.records.isEmpty, "without the role word two elements match")
        #expect(await r2.actor.sent.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func pressReturnStaysAChordWhenAButtonIsCalledReturn() async {
        let desk = Desk()
        let r = rig(desk)
        #expect(await r.loop.run(task: "press return") == .done(summary: "Pressed Return.", verified: nil))
        #expect(await r.hands.records.map(\.command.command) == [.key([KeyChord([], .named(.return))])])
        #expect(desk.reads.isEmpty, "a key needs no element list")
    }

    @Test(.timeLimit(.minutes(1)))
    func withoutAnElementListTheModelTakesIt() async throws {
        let desk = Desk()
        var s = AgentSettings.quick
        s.elementList = false
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])], settings: s)
        _ = await r.loop.run(task: "click save")
        #expect(await r.hands.records.isEmpty)
        #expect(desk.reads.isEmpty)
        let sent = try #require(await r.actor.sent.first)
        #expect(sent.receipts.map(\.modelText) == ["#1 \(notRun("save"))"])
    }

    @Test(.timeLimit(.minutes(1)))
    func withQuickRequestsOffTheModelWritesTheClick() async throws {
        let desk = Desk()
        var s = AgentSettings.quick
        s.quickRequests = false
        let r = rig(desk, turns: [VM.turn(["click \"Save…\""]), VM.turn(["done \"saved\""])], settings: s)
        #expect(await r.loop.run(task: "click save") == .done(summary: "saved", verified: nil))
        let sent = await r.actor.sent
        #expect(sent.count == 2, "the model wrote the click")
        #expect(sent.first?.userText == "click save")
        #expect(sent.first?.receipts.isEmpty == true, "nothing ran before the model")
        #expect(await r.hands.records.map(\.command.command) == [clickAt(textEditList.elements[0])])
    }

    @Test(.timeLimit(.minutes(1)))
    func aClickAfterAClickLooksUpItsLabelInAListReadAfterTheSettle() async throws {
        let desk = Desk()
        // The first click opens a menu: the second list has its item.
        let menu = snapshot("TextEdit", pid: textEditPID, [element(1, .menu, "Format", 300, 40)], serial: 10)
        let open = snapshot("TextEdit", pid: textEditPID, [element(1, .menu, "Format", 300, 40), element(2, .item, "Font", 300, 80)],
                            serial: 11)
        desk.setLists([menu, open], for: textEditPID)
        let r = rig(desk)
        let outcome = await r.loop.run(task: "click the format menu and then click font")
        #expect(outcome == .done(summary: "Clicked Format. Clicked Font.", verified: nil))
        #expect(await r.hands.records.map(\.command.command) == [clickAt(menu.elements[0]), clickAt(open.elements[1])])
        let reads = desk.reads
        try #require(reads.count == 2)
        let first = try #require(await r.hands.records.first?.finishedAt)
        let second = try #require(reads[1].at)
        let gap: Double = ms(first, second)
        let quiet = Double(AgentSettings.quick.settleQuietMs)
        #expect(gap >= quiet, "read after the settle wait: \(gap) ms")
    }
}

@Suite(.serialized)
struct QuickTypeLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func typingKeepsTheUsersWordsAndNeedsNoModelCall() async {
        let desk = Desk()
        let r = rig(desk)
        #expect(await r.loop.run(task: "Type Hello, World.") == .done(summary: "Typed 12 characters.", verified: nil))
        #expect(await r.hands.records.map(\.command.command) == [.type("Hello, World")])
        #expect(await r.actor.sent.isEmpty)
        #expect(desk.reads.isEmpty, "typing needs no element list")
    }

    @Test(.timeLimit(.minutes(1)))
    func withNoTextFocusTheModelTakesIt() async throws {
        guard case .failed(let noFocus) = HeldBack.noFocus.receipt else {
            Issue.record("not a failed receipt")
            return
        }
        for withTargets in [true, false] {
            let desk = Desk(takesText: false)
            let r = rig(desk, turns: [VM.turn(["done \"ok\""])], targets: withTargets)
            _ = await r.loop.run(task: "type hello")
            #expect(await r.hands.records.isEmpty, "targets \(withTargets)")
            let sent = try #require(await r.actor.sent.first)
            #expect(sent.userText == "type hello")
            #expect(sent.receipts.map(\.modelText) == ["#1 \(noFocus)"], "targets \(withTargets): \(sent.receipts.map(\.modelText))")
            #expect(sent.notes.contains(.text(QuickRequests.handOverNote(["type \"hello\""]))))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func saltAndPepperIsTypedWholeAndReturnRunsAfterTyping() async {
        let desk = Desk()
        let r = rig(desk)
        #expect(await r.loop.run(task: "type salt and pepper") == .done(summary: "Typed 15 characters.", verified: nil))
        #expect(await r.hands.records.map(\.command.command) == [.type("salt and pepper")])

        let desk2 = Desk()
        let r2 = rig(desk2)
        let outcome = await r2.loop.run(task: "type hello and press return")
        #expect(outcome == .done(summary: "Typed 5 characters. Pressed Return.", verified: nil))
        #expect(await r2.hands.records.map(\.command.command) == [.type("hello"), .key([KeyChord([], .named(.return))])])
        #expect(await r2.actor.sent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTrailingPlaceGoesToTheModelWithNothingRun() async throws {
        let desk = Desk()
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
        _ = await r.loop.run(task: "type hello in the message box")
        #expect(await r.hands.records.isEmpty)
        let sent = try #require(await r.actor.sent.first)
        #expect(sent.receipts.isEmpty, "not a quick request: nothing ran")
    }

    @Test(.timeLimit(.minutes(1)))
    func everyNamedShortcutRunsAsItsChord() async {
        for (task, chord) in [("copy that", "cmd+c"), ("select all", "cmd+a"), ("undo", "cmd+z"), ("zoom in", "cmd+plus"), ("escape", "escape")] {
            let desk = Desk()
            let r = rig(desk)
            _ = await r.loop.run(task: task)
            #expect(await r.hands.records.map(\.command.command) == [.key([KeyNames.chord(chord)!])], "\(task)")
            #expect(await r.actor.sent.isEmpty, "\(task)")
        }
    }
}

@Suite(.serialized)
struct QuickMixedChainTests {
    @Test(.timeLimit(.minutes(1)))
    func aMixedChainRunsInOrderAndTheClickReadsTheOpenedAppsList() async throws {
        let desk = Desk()
        let r = rig(desk, roles: [.safety: [VirtualModel.reply("CONFIRM\nsends a message")]])
        let loop = r.loop
        let run = Task { await loop.run(task: "open Slack and click the message field and type hello and press return") }
        // Return in Slack's composer is reviewed like any Return: no word of the request asks for a send.
        #expect(await waitForConfirmation(loop) == "This would send what is typed in Slack.")
        await loop.confirmPending(true)
        let outcome = await run.value
        #expect(outcome == .done(summary: "Opened Slack. Clicked Message. Typed 5 characters. Pressed Return.", verified: nil))
        #expect(await r.actor.sent.isEmpty)
        #expect(await r.hands.records.map(\.command.command)
            == [clickAt(slackList.elements[0]), .type("hello"), .key([KeyChord([], .named(.return))])])
        let reads = desk.reads
        try #require(reads.count == 1)
        #expect(reads[0].pid == slackPID, "the list of the app that opened")
        let opened = try #require(desk.openedAt)
        let read = try #require(reads[0].at)
        let gap: Double = ms(opened, read)
        let quiet = Double(AgentSettings.quick.settleQuietMs)
        #expect(gap >= quiet, "read after the settle wait: \(gap) ms")
        let audit = await r.audit.records.map(\.command)
        #expect(audit == ["open-app \"Slack\"", "click 330,615", "type \"hello\"", "key return"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedMiddlePartHandsTheRestToTheModelWithTheNote() async throws {
        let desk = Desk()
        let r = rig(desk, turns: [VM.turn(["done \"ok\""])])
        _ = await r.loop.run(task: "open Slack and click save and press return")
        #expect(desk.frontPID == slackPID)
        #expect(await r.hands.records.isEmpty, "the key does not run after the click that did not")
        let sent = try #require(await r.actor.sent.first)
        #expect(sent.userText == "open Slack and click save and press return")
        #expect(sent.receipts.map(\.modelText) == ["#1 ok", "#2 \(notRun("save"))"])
        #expect(sent.notes.contains(.text(QuickRequests.handOverNote(["open-app \"Slack\"", "click \"save\""]))), "\(sent.notes)")
    }
}

@Suite(.serialized)
struct QuickClickSafetyTests {
    private static let mail = snapshot("Mail", pid: textEditPID, [element(1, .button, "Send", 300, 120)], serial: 20)
    private static let sendButton = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")
    private static let safetyAsks: [ModelRole: [[VirtualModel.Step]]] = [.safety: [VirtualModel.reply("CONFIRM\nsends a message")]]

    /// What the review of the click said, and whether the user was asked.
    private func review(quick: Bool, approve: Bool) async throws -> (verdict: String?, reason: String?, asked: String?) {
        let desk = Desk()
        desk.setLists([Self.mail], for: textEditPID)
        var s = AgentSettings.quick
        s.quickRequests = quick
        s.requestCanApprove = approve
        let turns: [[VirtualModel.Step]] = quick ? [] : [VM.turn(["click \"Send\""]), VM.turn(["done \"Clicked Send.\""])]
        let r = rig(desk, turns: turns, roles: Self.safetyAsks, settings: s, context: Self.sendButton)
        let loop = r.loop
        let run = Task { await loop.run(task: "click send") }
        var asked: String?
        if !approve {
            asked = await waitForConfirmation(loop)
            await loop.confirmPending(true)
        }
        #expect(await run.value == .done(summary: "Clicked Send.", verified: nil), "quick \(quick), approve \(approve)")
        #expect(await r.hands.records.map(\.command.command) == [clickAt(Self.mail.elements[0])])
        let calls = quick ? 0 : 2
        #expect(await r.actor.sent.count == calls)
        let line = try #require(await r.audit.records.first { $0.command.hasPrefix("click") })
        return (line.verdict, line.reason, asked)
    }

    @Test(.timeLimit(.minutes(1)))
    func clickSendFollowsTheSameRulesAsTheModelsClick() async throws {
        for approve in [true, false] {
            let quick = try await review(quick: true, approve: approve)
            let model = try await review(quick: false, approve: approve)
            #expect(quick.verdict == model.verdict, "approve \(approve)")
            #expect(quick.reason == model.reason, "approve \(approve)")
            #expect(quick.asked == model.asked, "approve \(approve)")
            if approve {
                #expect(quick.verdict == "allow")
                #expect(quick.reason == SafetyVerdict.requestApprovedReason, "the request's own words approve the send")
                #expect(quick.asked == nil)
            } else {
                #expect(quick.verdict == "confirm")
                #expect(quick.asked != nil, "asked, as for the model's click")
            }
        }
    }

    /// "the send" is a noun to the request's words, but "click the send button" names the
    /// control by its title (docs/brain.md, the named-control rule): no prompt.
    @Test(.timeLimit(.minutes(1)))
    func clickTheSendButtonIsApprovedByNamingTheControl() async throws {
        let desk = Desk()
        desk.setLists([Self.mail], for: textEditPID)
        let r = rig(desk, roles: Self.safetyAsks, context: Self.sendButton)
        #expect(await r.loop.run(task: "click the send button") == .done(summary: "Clicked Send.", verified: nil))
        let line = try #require(await r.audit.records.first { $0.command.hasPrefix("click") })
        #expect(line.verdict == "allow")
        #expect(line.reason == SafetyVerdict.requestApprovedReason)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSafetyBlockEndsTheRequestWithNoModelCall() async throws {
        let desk = Desk(front: terminalPID)
        let r = rig(desk, context: ActionContext(frontmostBundleID: "com.apple.Terminal"))
        let outcome = await r.loop.run(task: "click send")
        #expect(outcome == .paused(.error("com.apple.Terminal is protected; Second Hand does not operate it")))
        #expect(await r.hands.records.isEmpty)
        #expect(await r.actor.sent.isEmpty, "a block ends the request")
        let line = try #require(await r.audit.records.first { $0.command.hasPrefix("click") })
        #expect(line.verdict == "block")
    }

    @Test(.timeLimit(.minutes(1)))
    func aDeclinedConfirmationHandsTheRequestToTheModel() async throws {
        let desk = Desk()
        desk.setLists([Self.mail], for: textEditPID)
        var s = AgentSettings.quick
        s.requestCanApprove = false
        let r = rig(desk, turns: [VM.turn(["done \"left it\""])], roles: Self.safetyAsks, settings: s, context: Self.sendButton)
        let loop = r.loop
        let run = Task { await loop.run(task: "click send") }
        #expect(await waitForConfirmation(loop) != nil)
        await loop.confirmPending(false)
        #expect(await run.value == .done(summary: "left it", verified: nil))
        #expect(await r.hands.records.isEmpty)
        let sent = try #require(await r.actor.sent.first)
        #expect(sent.notes.contains(.confirmation(approved: false)))
    }
}

@Suite(.serialized)
struct QuickEarlyStartTests {
    @Test(.timeLimit(.minutes(1)))
    func aDraftClickOrTypeRunsNothingBeforeTheUtteranceEnds() async {
        let desk = Desk()
        let r = rig(desk, actorCanRetract: false)
        for words in ["click send and", "click save", "type hello", "type hello and", "copy that", "select all and"] {
            await r.loop.hearDraft(words, stable: false)
            await r.loop.hearDraft(words, stable: true)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await r.hands.records.isEmpty)
        #expect(await r.audit.records.isEmpty)
        #expect(desk.reads.isEmpty, "no element list was read")
        #expect(await r.actor.sent.isEmpty)
        // The finished utterance runs.
        #expect(await r.loop.run(task: "click save") == .done(summary: "Clicked Save.", verified: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func aStableQuickDraftMakesNoEarlyModelCall() async {
        let desk = Desk()
        let r = rig(desk)
        await r.loop.hearDraft("type hello", stable: true)
        await r.loop.hearDraft("click save", stable: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await r.actor.sent.isEmpty)
        #expect(await r.hands.records.isEmpty)
    }
}
