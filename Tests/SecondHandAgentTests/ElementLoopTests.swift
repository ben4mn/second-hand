import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Synchronization
import Testing
@testable import SecondHandAgent

// The element list in every actor turn, and clicks on listed elements (`click "Label"`,
// `click eN`, `click eN "Label"`) run by the loop (docs/agent-loop.md, "The element list in a
// turn"). The rig's pictures map one to one onto screen points.

/// Three keys of a calculator, in screen points. Every label is its own: no line shows an id.
private let keys = FakeElementSource.makeSnapshot([
    (.button, "All Clear", CGRect(x: 10, y: 10, width: 40, height: 30)),
    (.button, "4", CGRect(x: 10, y: 50, width: 40, height: 30)),
    (.button, "=", CGRect(x: 100, y: 200, width: 40, height: 30)),
])

/// `keys` as the model reads it.
private let keysText = """
    Elements in Calculator (click by label, e.g. click "All Clear"):
    button "All Clear" 30,25
    button "4" 30,65
    button "=" 120,215
    """

/// A window where some labels cannot name their element: "Edit" twice, one button with none.
/// "Delete" is disabled.
private let pad: ElementSnapshot = {
    var s = FakeElementSource.makeSnapshot([
        (.button, "6", CGRect(x: 10, y: 10, width: 40, height: 30)),
        (.link, "Edit", CGRect(x: 60, y: 10, width: 40, height: 30)),
        (.link, "edit", CGRect(x: 110, y: 10, width: 40, height: 30)),
        (.button, "", CGRect(x: 160, y: 10, width: 40, height: 30)),
        (.button, "More…", CGRect(x: 210, y: 10, width: 40, height: 30)),
        (.button, "Delete", CGRect(x: 260, y: 10, width: 40, height: 30)),
    ], appName: "Mail")
    s.elements[5].enabled = false
    return s
}()

private let padText = """
    Elements in Mail (click by label, e.g. click "6"):
    button "6" 30,25
    e2 link "Edit" 80,25
    e3 link "edit" 130,25
    e4 button "" 180,25
    button "More…" 230,25
    button "Delete" 280,25 disabled
    """

private let sendButton = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")

private func click(_ x: Int, _ y: Int, _ button: MouseButton = .left, _ count: Int = 1) -> Command {
    .click(at: ActionPoint(x, y), button: button, count: count)
}

private func notes(_ input: TurnInput) -> [String] { input.notes.compactMap { if case .text(let t) = $0 { t } else { nil } } }

private func ms(_ a: MonotonicInstant, _ b: MonotonicInstant) -> Double { b.seconds(since: a) * 1000 }

/// The receipt of a click on a listed element that was not found: `name` is `e7` or `"Save"`.
private func missed(_ name: String, _ miss: ElementMiss) -> String {
    "not run: \(name) \(miss.words); you now see the newest screen. Pick it from the new list."
}

/// The receipt of a command after such a click.
private func afterMissed(_ seq: Int) -> String {
    "not run: #\(seq) did not find its element, so the rest of the turn did not run; you now see the newest screen. Send this again if it still applies."
}

private func doneBeforeSeeing(_ words: String) -> String {
    "not run: you have not seen the result of your \(words) yet; look at the new picture and write done if it shows the task is complete, or correct it."
}

private var doneUnseen: AgentSettings {
    var s = AgentSettings.testing
    s.doneUnseen = true
    return s
}

private func waitForConfirmation(_ loop: AgentLoop) async -> String? {
    for await state in loop.stateChanges { if case .waitingForUser(.confirmation(let r)) = state { return r } }
    return nil
}

/// An element source that takes `delayMs` of the rig's virtual time to read.
private final class SlowElementSource: ElementSource {
    let delayMs: Int
    let snapshot: ElementSnapshot
    private let clockBox = Mutex<VirtualClock?>(nil)

    init(delayMs: Int, snapshot: ElementSnapshot) {
        self.delayMs = delayMs
        self.snapshot = snapshot
    }

    func use(_ clock: VirtualClock) { clockBox.withLock { $0 = clock } }

    func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot? {
        if let clock = clockBox.withLock({ $0 }) { try? await clock.sleep(ms: delayMs) }
        return snapshot
    }

    func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss> {
        snapshot.element(id).map { .success($0.frame) } ?? .failure(.notListed)
    }
}

@Suite(.serialized)
struct ElementListTurnTests {
    // MARK: - Change 1: the list in every actor turn

    @Test(.timeLimit(.minutes(1)))
    func everyActorTurnCarriesTheListOfItsPicture() async throws {
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click 500,500"]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent.map(\.elements) == [keysText, keysText])
        #expect(fake.snapshotCalls.count == 2)
        #expect(fake.snapshotCalls.allSatisfy { $0.budgetMs == 80 && $0.maxElements == 150 }, "the default budget and cap")
    }

    @Test(.timeLimit(.minutes(1)))
    func idsAreShownOnlyWhereALabelCannotNameTheElement() async throws {
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: pad))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.actor.sent.first?.elements == padText)
    }

    /// The planner and the watcher look at the screen too, but only the actor clicks listed elements.
    @Test(.timeLimit(.minutes(1)))
    func thePlannerAndTheWatcherGetNoList() async throws {
        var s = AgentSettings.testingPlanFirst
        s.verifyDone = true
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click \"4\"", "done \"4\""])], roles: [.planner: [VM.reply("1. Press 4")]], settings: s, elements: fake)
        #expect(await rig.loop.run(task: "press 4") == .done(summary: "4", verified: true))
        #expect(await rig.actor.sent.map(\.elements) == [keysText])
        let planner = await rig.role(.planner)?.sent ?? []
        let watcher = await rig.role(.watcher)?.sent ?? []
        #expect(planner.count == 1 && watcher.count == 1, "both were asked")
        #expect((planner + watcher).allSatisfy { $0.elements == nil })
        #expect(fake.snapshotCalls.count == 1, "read for the actor's turn only")
    }

    /// A click by label goes through the safety review like any click; the safety model gets no list.
    @Test(.timeLimit(.minutes(1)))
    func theSafetyModelGetsNoListAndReviewsTheResolvedClick() async throws {
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click \"All Clear\""]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("ALLOW\nthe user asked", ttftMs: 100)]],
                      context: sendButton, elements: fake)
        let loop = rig.loop
        async let outcome = loop.run(task: "do it") // no send verb: one would approve the click (RequestApprovalLoopTests)
        #expect(await waitForConfirmation(loop) != nil, "the policy asks before a click on Send, by label too")
        #expect(await eventually(5) { await rig.role(.safety)?.sent.count == 1 })
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "sent", verified: nil))
        #expect(await rig.role(.safety)?.sent.allSatisfy { $0.elements == nil } == true)
        #expect(await rig.hands.records.map(\.command.command) == [click(30, 25)])
        #expect(await rig.audit.records.first { $0.seq == 1 }?.command == "click 30,25", "the audit has the click that ran")
    }

    enum NoList: String, CaseIterable, Sendable {
        case settingOff, sourceGivesNone, noSource
    }

    /// Without a list the turn runs as before: no list is sent, clicks by coordinates run, and a
    /// click on a listed element is not run.
    @Test(.timeLimit(.minutes(1)), arguments: NoList.allCases)
    func withoutAListATurnRunsAsBefore(_ c: NoList) async throws {
        var s = AgentSettings.testing
        if c == .settingOff { s.elementList = false }
        let fake = FakeElementSource(snapshot: c == .sourceGivesNone ? nil : keys)
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["click 120,215", "click e3"]), VM.turn(msPerLine: 0, ["click \"=\""]), VM.turn(["done \"ok\""])],
                      settings: s, elements: c == .noSource ? nil : fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 3)
        #expect(sent.allSatisfy { $0.elements == nil })
        #expect(fake.snapshotCalls.count == (c == .sourceGivesNone ? 3 : 0), "never asked when the list is off or there is no source")
        #expect(await rig.hands.records.map(\.command.command) == [click(120, 215)])
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 \(missed("e3", .notListed))"])
        #expect(sent[2].receipts.map(\.modelText) == ["#1 not run: no element is labelled \"=\"; you now see the newest screen. Pick it from the new list."])
        #expect(fake.locateCalls.isEmpty)
    }

    // MARK: - The wait for the list

    @Test(.timeLimit(.minutes(1)))
    func aListReadInItsBudgetGoesWithThePicture() async throws {
        let slow = SlowElementSource(delayMs: 60, snapshot: keys)
        let rig = Rig(turns: [VM.turn(["done \"ok\""])], elements: slow) { clock, _ in slow.use(clock) }
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.actor.sent.first?.elements == keysText)
        let sentAt = try #require(await rig.actor.sentAt.first)
        // The picture's encode (15 ms) ran beside the read: the request waited for the read alone.
        #expect(ms(start, sentAt) >= 60 && ms(start, sentAt) < 75, "\(ms(start, sentAt)) ms")
    }

    @Test(.timeLimit(.minutes(1)))
    func theRequestNeverWaitsLongerThanTheBudgetAndOneCall() async throws {
        let slow = SlowElementSource(delayMs: 2000, snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click e1"]), VM.turn(["done \"ok\""])], elements: slow) { clock, _ in slow.use(clock) }
        let start = rig.clock.now()
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent.allSatisfy { $0.elements == nil }, "too late: sent without it")
        let sentAt = try #require(await rig.actor.sentAt.first)
        #expect(ms(start, sentAt) >= 230 && ms(start, sentAt) < 240, "80 ms budget + 150 ms for one call: \(ms(start, sentAt)) ms")
        #expect(sent[1].receipts.map(\.modelText) == ["#1 \(missed("e1", .notListed))"], "no list was kept for a late read")
        #expect(await rig.hands.records.isEmpty)
    }

    // MARK: - Change 2: clicks on listed elements

    @Test(.timeLimit(.minutes(1)))
    func aClickByLabelClicksTheCenterTheSourceFindsWithoutTheStaleCheck() async throws {
        let fake = FakeElementSource(snapshot: keys)
        fake.setLocation(ElementID(3), .success(CGRect(x: 200, y: 300, width: 40, height: 60))) // it moved since the list
        let rig = Rig(turns: [VM.turn(["click \"=\""]), VM.turn(["click 120,215"]), VM.turn(["done \"ok\""])], elements: fake) { _, screen in
            screen.changeRule = { _, _, _, _ in true } // the screen keeps changing everywhere
        }
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [click(220, 330)], "the center found at click time")
        let sent = await rig.actor.sent
        try #require(sent.count == 3)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok"], "not stale: the element was found there")
        #expect(sent[2].receipts.map(\.modelText) == ["#1 stale"], "a click by coordinates there is stale")
        #expect(fake.locateCalls == [ElementID(3)])
        #expect(await rig.hands.records.first?.command.sourceLine == "click \"=\"", "the line the model wrote")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [("click \"=\" right", click(120, 215, .right)), ("double-click \"=\"", click(120, 215, .left, 2)),
                                              ("right-click \"=\"", click(120, 215, .right)), ("click \"=\" x3", click(120, 215, .left, 3)),
                                              ("click e3 \"=\" right x2", click(120, 215, .right, 2))])
    func aClickOnAListedElementKeepsItsButtonAndCount(line: String, expected: Command) async throws {
        let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: keys))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [expected])
    }

    /// The label compares trimmed, with whitespace runs as one space, without case, and with
    /// `…` and `...` the same.
    @Test(.timeLimit(.minutes(1)), arguments: [("click \"  all   CLEAR \"", click(30, 25)), ("click \"MORE...\"", click(230, 25)),
                                              ("click \"More…\"", click(230, 25))])
    func aLabelMatchesWithoutCaseOrExtraSpaces(line: String, expected: Command) async throws {
        let both = FakeElementSource.makeSnapshot(keys.elements.map { ($0.role, $0.label, $0.frame) } + [(.button, "More…", pad.elements[4].frame)])
        let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: both))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [expected])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ElementMiss.allCases)
    func aClickWhoseElementIsNotFoundIsNotRunAndTheRestWaits(_ miss: ElementMiss) async throws {
        let fake = FakeElementSource(snapshot: keys)
        fake.setLocation(ElementID(2), .failure(miss))
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["click \"4\"", "type \"5\""]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty, "nothing was posted")
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 \(missed("\"4\"", miss))", "#2 \(afterMissed(1))"])
        #expect(sent[1].receipts.allSatisfy { $0.isHeldBack }, "held back, not failed")
        #expect(notes(sent[1]).contains("Nothing ran; #2 was not run because #1 did not find its element, so the rest of the turn did not run. "
                                        + "Send it again if it still applies."))
        #expect(sent[1].elements == keysText, "a new picture and a new list")
    }

    /// A disabled element is picked by its label and found disabled, as by id.
    @Test(.timeLimit(.minutes(1)))
    func aDisabledElementIsNotClicked() async throws {
        let rig = Rig(turns: [VM.turn(["click \"Delete\""]), VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: pad))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 \(missed("\"Delete\"", .disabled))"])
    }

    @Test(.timeLimit(.minutes(1)))
    func theReceiptsReadInPlainWords() {
        #expect(missed("e7", .gone) == "not run: e7 is gone; you now see the newest screen. Pick it from the new list.")
        #expect(HeldBack.elementMissed(ElementID(7), .covered).receipt
            == .failed(reason: "not run: e7 is covered by something else; you now see the newest screen. Pick it from the new list."))
        #expect(HeldBack.elementMissed(ElementID(7), .notListed).receipt
            == .failed(reason: "not run: e7 is not in the element list; you now see the newest screen. Pick it from the new list."))
        #expect(HeldBack.elementMissed("\"Save\"", .disabled).receipt
            == .failed(reason: "not run: \"Save\" is disabled; you now see the newest screen. Pick it from the new list."))
        #expect(HeldBack.noSuchLabel("6").receipt
            == .failed(reason: "not run: no element is labelled \"6\"; you now see the newest screen. Pick it from the new list."))
        #expect(HeldBack.sharedLabel("Edit", [ElementID(31), ElementID(35)]).receipt
            == .failed(reason: "not run: \"Edit\" is the label of e31, e35; click one by id from the new list."))
        #expect(HeldBack.idNotShown(ElementID(5)).receipt == .failed(reason: "not run: e5 is not an id in the newest list; click by label."))
    }

    /// An element that moved off the picture the command's frame was taken from is off screen
    /// for the model too, whatever the source says.
    @Test(.timeLimit(.minutes(1)))
    func anElementFoundOffThePictureIsOffScreen() async throws {
        let fake = FakeElementSource(snapshot: keys)
        fake.setLocation(ElementID(2), .success(CGRect(x: 1500, y: 100, width: 40, height: 30)))
        let rig = Rig(turns: [VM.turn(["click \"4\""]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 \(missed("\"4\"", .offScreen))"])
    }

    // MARK: - Picking by label

    @Test(.timeLimit(.minutes(1)))
    func aLabelNoElementHasIsNotRunAndTheRestWaits() async throws {
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["click \"9\"", "click \"=\""]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 not run: no element is labelled \"9\"; you now see the newest screen. Pick it from the new list.",
                                                      "#2 \(afterMissed(1))"])
        #expect(sent[1].elements == keysText, "a new picture and a new list")
        #expect(fake.locateCalls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSharedLabelIsNotRunAndNamesTheIds() async throws {
        let fake = FakeElementSource(snapshot: pad)
        let rig = Rig(turns: [VM.turn(["click \"Edit\""]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 not run: \"Edit\" is the label of e2, e3; click one by id from the new list."])
        #expect(fake.locateCalls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func anIdWithItsOwnLabelClicksIt() async throws {
        let rig = Rig(turns: [VM.turn(["click e3 \"EDIT\""]), VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: pad))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [click(130, 25)])
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 ok"])
    }

    /// Live: the model wanted "6" and wrote e16 ("2"). With the label, the label wins when it
    /// names one element, and the receipt says so.
    @Test(.timeLimit(.minutes(1)))
    func anIdWithAnotherElementsUniqueLabelClicksThatElementAndSaysSo() async throws {
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click e3 \"4\""]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [click(30, 65)])
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 ok: clicked \"4\" (e2, not e3)"])
        #expect(fake.locateCalls == [ElementID(2)])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [("click e1 \"9\"", "#1 not run: no element is labelled \"9\"; you now see the newest screen. Pick it from the new list."),
                                              ("click e1 \"Edit\"", "#1 not run: \"Edit\" is the label of e2, e3; click one by id from the new list.")])
    func anIdWithALabelThatNamesNoOneElementIsNotRun(line: String, receipt: String) async throws {
        let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: pad))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == [receipt])
    }

    /// Live: the fast models wrote the wrong id for the label they wanted. An id whose line
    /// showed no id is not run.
    @Test(.timeLimit(.minutes(1)))
    func aBareIdTheListDidNotShowIsNotRun() async throws {
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click e2"]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 not run: e2 is not an id in the newest list; click by label."])
        #expect(fake.locateCalls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [("click e4", click(180, 25)), ("click e2", click(80, 25)), ("right-click e3", click(130, 25, .right))])
    func aBareIdTheListShowedRuns(line: String, expected: Command) async throws {
        let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])], elements: FakeElementSource(snapshot: pad))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [expected])
    }

    @Test(.timeLimit(.minutes(1)))
    func anIdTheListDoesNotHoldIsNotListed() async throws {
        let fake = FakeElementSource(snapshot: keys)
        let rig = Rig(turns: [VM.turn(["click e9"]), VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 \(missed("e9", .notListed))"])
    }

    /// A click bound to an older picture (`frame N click "4"`) is picked from that picture's list
    /// while the loop keeps it (the newest 4); after that no element has the label, and the
    /// source is not asked.
    @Test(.timeLimit(.minutes(1)))
    func aClickForAnOlderListCountsOnlyWhileThatListIsKept() async throws {
        let fake = FakeElementSource(snapshot: keys)
        // Each turn clicks, so each turn's picture is a new frame.
        let rig = Rig(turns: [VM.turn(["click \"All Clear\""]), VM.turn(["frame 1 click \"4\""]), VM.turn(["click \"All Clear\""]),
                              VM.turn(["click \"All Clear\""]), VM.turn(["click \"All Clear\""]), VM.turn(["frame 1 click \"4\""]),
                              VM.turn(["done \"ok\""])], elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 7)
        #expect(Set(sent.prefix(6).compactMap { $0.frames.first?.info.id }).count == 6, "a new frame each turn")
        #expect(sent[2].receipts.map(\.modelText) == ["#2 ok"], "frame 1's list is still kept")
        #expect(sent[6].receipts.map(\.modelText) == ["#2 not run: no element is labelled \"4\"; you now see the newest screen. Pick it from the new list."],
                "four newer lists since")
        #expect(fake.locateCalls == [ElementID(1), ElementID(2), ElementID(1), ElementID(1), ElementID(1)])
        #expect(await rig.hands.records.count == 5)
    }

    // MARK: - `done` after clicks on listed elements

    /// Live: 3 of 6 element-click runs reported done with a wrong result. A `done` in the same
    /// reply as clicks by label waits for the picture after them, like any input.
    @Test(.timeLimit(.minutes(1)))
    func aDoneAfterClicksByLabelWaitsForTheNextPicture() async throws {
        let rig = Rig(turns: [VM.turn(["click \"4\"", "click \"=\"", "done \"4\""]), VM.turn(["done \"4\""])],
                      elements: FakeElementSource(snapshot: keys))
        #expect(await rig.loop.run(task: "press 4 =") == .done(summary: "4", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2, "one more turn, with the picture after the clicks")
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok", "#3 \(doneBeforeSeeing("actions"))"])
        #expect(await rig.hands.records.count == 2)
        #expect(await rig.role(.watcher)?.sent.isEmpty == true)
    }

    /// With `doneUnseen` (for measurement) a `done` after clicks on listed elements is taken at
    /// once, by label or by a shown id.
    @Test(.timeLimit(.minutes(1)), arguments: [["click \"4\"", "click \"=\"", "done \"4\""], ["click e4", "click e2", "done \"4\""]])
    func withDoneUnseenADoneAfterClicksOnListedElementsIsTakenAtOnce(lines: [String]) async throws {
        let rig = Rig(turns: [VM.turn(lines), VM.turn(["done \"not this one\""])], settings: doneUnseen,
                      elements: FakeElementSource(snapshot: lines[0].contains("e4") ? pad : keys))
        #expect(await rig.loop.run(task: "press 4 =") == .done(summary: "4", verified: nil))
        #expect(await rig.actor.sent.count == 1, "no extra turn")
        #expect(await rig.hands.records.count == 2)
        #expect(await rig.role(.watcher)?.sent.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(["click \"4\"", "click 300,300", "done \"ok\""], "clicks"),
                                              (["click 300,300", "click \"4\"", "done \"ok\""], "clicks"),
                                              (["click \"4\"", "scroll 3 at 300,300", "done \"ok\""], "mouse input")])
    func withDoneUnseenADoneAfterAMixWithOtherPointerInputWaits(lines: [String], words: String) async throws {
        let rig = Rig(turns: [VM.turn(lines), VM.turn(["done \"ok\""])], settings: doneUnseen, elements: FakeElementSource(snapshot: keys))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2, "one more turn, with the picture after the input")
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok", "#3 \(doneBeforeSeeing(words))"])
    }

    @Test(.timeLimit(.minutes(1)))
    func withDoneUnseenADoneAfterAClickOnAListedElementThatDidNotRunWaits() async throws {
        let rig = Rig(turns: [VM.turn(["click \"4\"", "done \"ok\""]), VM.turn(["done \"ok\""])], settings: doneUnseen,
                      elements: FakeElementSource(snapshot: keys))
        await rig.hands.refuse(click(30, 65), reason: "refused")
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 blocked: refused", "#2 \(doneBeforeSeeing("clicks"))"])
    }

    // MARK: - The near-miss guard and clicks on listed elements

    @Test(.timeLimit(.minutes(1)), arguments: ["click 403,300", "click 403,300 x2", "double-click 403,300", "click 403,300 right",
                                              "right-click 403,300"])
    func everyFormOfAClickByCoordinatesJustOutsideTheWindowIsHeldBack(line: String) async throws {
        let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])], targets: WorkingWindowDesktop())
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent[1].receipts.map(\.modelText)
            == ["#1 not run: that point is just outside Calculator's window, on Finder; aim inside the window, or use open-app to switch apps."])
    }

    /// An element of the working app found just outside its window (a popover over the edge):
    /// `locate` found it there and on top, so it is clicked.
    @Test(.timeLimit(.minutes(1)))
    func aClickOnAListedElementJustOutsideTheWindowRuns() async throws {
        let fake = FakeElementSource(snapshot: FakeElementSource.makeSnapshot([(.button, "More", CGRect(x: 393, y: 290, width: 20, height: 20))]))
        let rig = Rig(turns: [VM.turn(["click \"More\""]), VM.turn(["done \"ok\""])], targets: WorkingWindowDesktop(), elements: fake)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [click(403, 300)])
    }

    // MARK: - Change 6: the timing log and the latency report

    @Test(.timeLimit(.minutes(1)))
    func eachTurnsTimingHasItsElementNumbersAndNoText() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-elements-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        var truncated = keys
        truncated.truncated = true
        let rig = Rig(turns: [VM.turn(["click \"4\"", "click 300,300"]), VM.turn(["done \"ok\""])], settings: s,
                      elements: FakeElementSource(snapshot: truncated))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        try #require(names.count == 1)
        let text = try String(contentsOf: folder.appending(path: names[0]), encoding: .utf8)
        let found = try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
        try #require(found.count == 2)
        #expect(found.map(\.elementsCount) == [3, 3] && found.map(\.elementsTruncated) == [true, true])
        #expect(found.map(\.elementClicks) == [1, 0] && found.map(\.labelClicks) == [1, 0] && found.map(\.pointClicks) == [1, 0])
        #expect(found.allSatisfy { $0.elementsMs != nil })
        for secret in ["All Clear", "Calculator", "click", "button", "\"4\""] {
            #expect(!text.contains(secret), "no element or command text in the log (\(secret))")
        }
        // The same numbers on each turn's record in the latency report (`--latency-json`).
        let report = try JSONDecoder().decode(AgentLatencyReport.self, from: rig.loop.latency.exportJSON())
        let turns = report.samples.filter { $0.stage == .turnTotal }
        #expect(turns.map(\.elementsCount) == [3, 3] && turns.map(\.elementsTruncated) == [true, true])
        #expect(turns.map(\.elementClicks) == [1, 0] && turns.map(\.labelClicks) == [1, 0] && turns.map(\.pointClicks) == [1, 0])
        #expect(turns.allSatisfy { $0.elementsMs != nil })
        #expect(report.samples.filter { $0.stage != .turnTotal }.allSatisfy {
            $0.elementsMs == nil && $0.elementsCount == nil && $0.elementsTruncated == nil && $0.elementClicks == nil && $0.labelClicks == nil
                && $0.pointClicks == nil
        }, "only the turn's own record")
    }

    /// The log says how many elements the walk saw and how many the cut left out.
    @Test(.timeLimit(.minutes(1)))
    func theTimingLogCountsWhatTheWalkSawAndDropped() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-elements-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        var cut = keys
        cut.truncated = true
        cut.dropped = 40
        let rig = Rig(turns: [VM.turn(["click 300,300"]), VM.turn(["done \"ok\""])], settings: s, elements: FakeElementSource(snapshot: cut))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        let text = try String(contentsOf: folder.appending(path: try #require(names.first)), encoding: .utf8)
        let found = try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
        let seen: [Int?] = found.map(\.elementsSeen)
        let dropped: [Int?] = found.map(\.elementsDropped)
        #expect(seen == [43, 43])
        #expect(dropped == [40, 40])
        #expect(found.map(\.elementsCount) == [3, 3])
        // No list asked for: absent.
        let off = TurnTiming(run: 1, at: 2, turn: 1, retries: 0, settleMs: nil, sendToFirstTokenMs: nil, firstTokenToFirstCommandMs: nil,
                             turnTotalMs: 3, commands: 0, end: .continued, pictureLongSide: nil)
        let line = String(decoding: try JSONEncoder().encode(off), as: UTF8.self)
        #expect(!line.contains("elementsSeen") && !line.contains("elementsDropped"))
    }

    /// `labelClicks` counts clicks picked by label (also an id with its label); a click by a
    /// shown id is an element click but not a label click.
    @Test(.timeLimit(.minutes(1)))
    func labelClicksAreTheElementClicksPickedByLabel() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-elements-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        let rig = Rig(turns: [VM.turn(["click \"6\"", "click e4", "click e2 \"Edit\"", "click e1 \"More...\""]), VM.turn(["done \"ok\""])],
                      settings: s, elements: FakeElementSource(snapshot: pad))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        let text = try String(contentsOf: folder.appending(path: try #require(names.first)), encoding: .utf8)
        let found = try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
        #expect(found.map(\.elementClicks) == [4, 0] && found.map(\.labelClicks) == [3, 0] && found.map(\.pointClicks) == [0, 0])
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok", "#3 ok", "#4 ok: clicked \"More…\" (e5, not e1)"])
        #expect(!text.contains("More") && !text.contains("Edit"), "numbers only")
    }

    @Test(.timeLimit(.minutes(1)))
    func aTurnWithoutAListHasNoListNumbers() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-elements-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        s.elementList = false
        let rig = Rig(turns: [VM.turn(["click 300,300"]), VM.turn(["done \"ok\""])], settings: s, elements: FakeElementSource(snapshot: keys))
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        let text = try String(contentsOf: folder.appending(path: try #require(names.first)), encoding: .utf8)
        let found = try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
        #expect(found.allSatisfy { $0.elementsMs == nil && $0.elementsCount == nil && $0.elementsTruncated == nil })
        #expect(found.map(\.pointClicks) == [1, 0] && found.map(\.elementClicks) == [0, 0] && found.map(\.labelClicks) == [0, 0])
        #expect(!text.contains("elementsMs"), "absent, not null")
    }

    @Test func theDefaults() {
        let s = AgentSettings()
        #expect(s.elementList && s.elementListBudgetMs == 80 && s.elementListMaxElements == 150 && s.elementListCallMs == 150)
        #expect(AgentLoop.keptLists == 4)
    }
}

private let calculatorPID: Int32 = 30
private let finderPID: Int32 = 77
/// Calculator's window, in screen points.
private let calculatorWindow = CGRect(x: 100, y: 100, width: 300, height: 400)

/// Calculator in front with the keyboard focus; to the right of its window, a Finder window.
/// Facts as the live context reads them: the app's name and whether it has a Dock icon from the
/// running app, its focused window's frame from Accessibility.
private struct WorkingWindowDesktop: TargetIdentifying {
    func identity(at point: CGPoint?) async -> TargetIdentity? {
        guard let point else {
            return TargetIdentity(pid: calculatorPID, frontmostPID: calculatorPID, element: TargetToken("display"), window: TargetToken("calculator"),
                                  appName: "Calculator", roleDescription: "group", bundleID: "com.apple.calculator", role: "AXGroup", takesText: false)
        }
        if calculatorWindow.contains(point) {
            return TargetIdentity(pid: calculatorPID, frontmostPID: calculatorPID, element: TargetToken("key"), window: TargetToken("calculator"),
                                  appName: "Calculator", bundleID: "com.apple.calculator", role: "AXButton")
        }
        return TargetIdentity(pid: finderPID, frontmostPID: calculatorPID, element: TargetToken("files"), window: TargetToken("finder"),
                              appName: "Finder", bundleID: "com.apple.finder", role: "AXOutline")
    }

    func appFacts(pid: Int32) async -> AppFacts? {
        switch pid {
        case calculatorPID: AppFacts(name: "Calculator", isRegular: true, focusedWindowFrame: calculatorWindow)
        case finderPID: AppFacts(name: "Finder", isRegular: true, focusedWindowFrame: CGRect(x: 500, y: 0, width: 900, height: 900))
        default: nil
        }
    }
}
