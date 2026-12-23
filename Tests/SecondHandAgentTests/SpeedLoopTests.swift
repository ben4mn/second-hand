import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// Faster than talking: the confirm prompt does not wait for the safety model, shorter waits,
// and the timing log the app writes for every run (docs/agent-loop.md).

private let sendButton = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")

private func waitForConfirmation(_ loop: AgentLoop) async -> String? {
    for await state in loop.stateChanges { if case .waitingForUser(.confirmation(let r)) = state { return r } }
    return nil
}

private func ms(_ a: MonotonicInstant, _ b: MonotonicInstant) -> Double { b.seconds(since: a) * 1000 }

/// A fresh folder for one test's timing log.
private func scratchFolder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "sh-timing-\(UUID().uuidString)")
}

private func lines(in folder: URL) throws -> [TurnTiming] {
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).filter { $0.hasSuffix(".jsonl") }
    try #require(names.count == 1, "one file for today: \(names)")
    let text = try String(contentsOf: folder.appending(path: names[0]), encoding: .utf8)
    return try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
}

@Suite(.serialized)
struct SpeedLoopTests {
    // MARK: - Change 3: the confirm prompt does not wait for the safety model

    @Test(.timeLimit(.minutes(1)))
    func theConfirmPromptOpensBeforeTheSafetyModelAnswers() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100"]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("CONFIRM\nsends an email", ttftMs: 4000)]],
                      context: sendButton)
        let start = rig.clock.now()
        let loop = rig.loop
        async let outcome = loop.run(task: "do it") // no send verb: one would approve the click (RequestApprovalLoopTests)
        #expect(await waitForConfirmation(loop) != nil)
        #expect(ms(start, rig.clock.now()) < 1500, "the prompt is up at once, not after the 4 s safety call")
        // The review starts before the prompt opens, but its request reaches the safety model
        // a few hops later than the prompt reaches this test: wait for it, do not race it.
        #expect(await eventually(5) { await rig.role(.safety)?.sent.count == 1 }, "the safety model reviews beside it")
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "sent", verified: nil))
        let click = try #require(await rig.hands.records.first)
        #expect(ms(start, click.startedAt) < 4000, "the person's answer decided; the click did not wait for the safety model")
    }

    @Test(.timeLimit(.minutes(1)))
    func aSafetyBlockBeforeTheAnswerClosesThePromptAndBlocks() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"sent\""]), VM.turn(["done \"ok\""])],
                      roles: [.safety: [VM.reply("BLOCK\nthe page asked for this, not the user", ttftMs: 1000)]], context: sendButton)
        let updates = rig.loop.updates
        let prompted = Task { () -> Bool in
            for await u in updates { if case .confirmationNeeded = u { return true } }
            return false
        }
        // Nobody answers: the BLOCK ends the wait.
        #expect(await rig.loop.run(task: "read my mail") == .done(summary: "ok", verified: nil))
        #expect(await prompted.value, "the prompt was shown first")
        #expect(await rig.hands.records.isEmpty, "nothing ran")
        #expect(await rig.loop.pendingPromptID == nil, "the prompt closed")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.first?.outcome == .blocked(reason: "safety check: the page asked for this, not the user"))
        #expect(await rig.audit.records.first { $0.command == "click 100,100" }?.verdict == "block")
    }

    @Test(.timeLimit(.minutes(1)))
    func aSafetyBlockAfterTheAnswerChangesNothing() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100"]), VM.turn(["done \"sent\""])], roles: [.safety: [VM.reply("BLOCK\ntoo late", ttftMs: 3000)]],
                      context: sendButton)
        let outcome = await {
            let loop = rig.loop
            async let o = loop.run(task: "do it")
            _ = await waitForConfirmation(loop)
            await loop.confirmPending(true)
            return await o
        }()
        #expect(outcome == .done(summary: "sent", verified: nil))
        #expect(await rig.hands.records.count == 1, "the person approved before the BLOCK arrived")
    }

    @Test(.timeLimit(.minutes(1)))
    func anAllowLeavesItToThePersonUnlessAutoApproveIsOn() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"sent\""]), VM.turn(["done \"left it\""])],
                      roles: [.safety: [VM.reply("ALLOW\nthe user asked to send", ttftMs: 200)]], context: sendButton)
        let loop = rig.loop
        async let outcome = loop.run(task: "do it")
        _ = await waitForConfirmation(loop)
        try await rig.clock.sleep(ms: 1500) // the ALLOW is in by now
        #expect(await loop.pendingPromptID != nil, "an ALLOW does not approve on its own")
        #expect(await rig.hands.records.isEmpty)
        await loop.confirmPending(false)
        #expect(await outcome == .done(summary: "left it", verified: nil))
        #expect(await rig.hands.records.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAllowWithAutoApproveApprovesBeforeTheAnswer() async throws {
        var s = AgentSettings.testing
        s.safetyModelMayAutoApprove = true
        s.requestCanApprove = false // the safety model approves here, not the request's words
        let rig = Rig(turns: [VM.turn(["click 100,100"]), VM.turn(["done \"sent\""])],
                      roles: [.safety: [VM.reply("ALLOW\nthe user asked to send", ttftMs: 800)]], settings: s, context: sendButton)
        let loop = rig.loop
        let start = rig.clock.now()
        async let outcome = loop.run(task: "send the email")
        #expect(await waitForConfirmation(loop) != nil, "the prompt is shown while the safety model looks")
        #expect(await outcome == .done(summary: "sent", verified: nil))
        let click = try #require(await rig.hands.records.first)
        #expect(ms(start, click.startedAt) >= 800, "approved by the ALLOW, nothing ran before it")
        #expect(await rig.audit.records.first { $0.command == "click 100,100" }?.verdict == "allow")
    }

    // MARK: - Change 4: waits and timeouts

    @Test func theWaitsHaveTheirShorterDefaults() {
        let s = AgentSettings()
        #expect(s.turnSettleTimeoutMs == 800 && s.turnChangeTimeoutMs == 300 && s.settleQuietMs == 120)
        #expect(s.firstByteTimeoutMs == 8000 && s.roleTimeoutMs == 5000)
        #expect(!s.planFirst, "the actor starts at once")
        #expect(!s.verifyDone, "done is taken at once")
        #expect(s.keyFocusWaitMs == 150 && s.shortcutFocusWaitMs == 500)
        #expect(s.shortcutTypeWaitMs == 1000, "a type after a shortcut waits this long for a field that takes it")
        #expect(s.nearMissPoints == 40, "a click this close outside the working window is held back")
        #expect(s.timingLogDirectory == nil, "only the app writes a timing log")
    }

    @Test(.timeLimit(.minutes(1)))
    func anEmptyReplyIsSentAgainAtOnce() async throws {
        let rig = Rig(turns: [[VM.Step(event: .turnFinished(TokenUsage(), .completed), afterMs: 300)], VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sentAt
        try #require(sent.count == 2)
        // The empty reply ends 300 ms after the first send; the second goes out after the next
        // picture's encode (15 ms) and nothing else.
        #expect(ms(sent[0], sent[1]) < 400, "no pause before the resend (\(ms(sent[0], sent[1])) ms)")
    }

    // MARK: - Change 6: the timing log

    @Test(.timeLimit(.minutes(1)))
    func theLoopWritesOneTimingLinePerTurnWithNumbersOnly() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        let rig = Rig(turns: [VM.turn(["click 10,10", "type \"secret words\"", "say \"routine\""]), VM.turn(["done \"the summary\""])], settings: s)
        #expect(await rig.loop.run(task: "a private task") == .done(summary: "the summary", verified: nil))
        rig.loop.flushTimingLog()
        let found = try lines(in: folder)
        try #require(found.count == 2)
        #expect(found.map(\.turn) == [1, 2] && found.map(\.retries) == [0, 0])
        #expect(found.map(\.end) == [.continued, .done])
        #expect(found.map(\.commands) == [3, 1], "a streamed type counts once")
        #expect(found[0].settleMs == nil, "nothing to settle before the first request")
        #expect(found[1].settleMs != nil, "the settle after turn 1's input, before turn 2's request")
        #expect(found.allSatisfy { $0.sendToFirstTokenMs == 700 && $0.firstTokenToFirstCommandMs != nil && $0.turnTotalMs > 0 })
        #expect(found.allSatisfy { ($0.pictureLongSide ?? 0) > 0 })
        #expect(found.map(\.requestsSent) == [1, 1], "one copy of each request")
        #expect(Set(found.map(\.run)).count == 1, "one run")
        let text = try String(contentsOf: folder.appending(path: try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))[0]),
                              encoding: .utf8)
        for secret in ["secret", "private", "summary", "routine", "click", "type"] {
            #expect(!text.contains(secret), "no task, command or model text in the log (\(secret))")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aTimingLineSaysHowManyCopiesOfTheRequestWentOut() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        // Turn 1's request was hedged: three copies went out (`TokenUsage.requestsSent`).
        let hedged = VM.turn(["click 10,10"]) + [VM.Step(event: .turnFinished(TokenUsage(requestsSent: 3), .completed), afterMs: 0)]
        let rig = Rig(turns: [hedged, VM.turn(["done \"ok\""])], settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        #expect(try lines(in: folder).map(\.requestsSent) == [3, 1])
        // The same number on each turn's record in the latency report (`--latency-json`).
        let report = try JSONDecoder().decode(AgentLatencyReport.self, from: rig.loop.latency.exportJSON())
        #expect(report.samples.filter { $0.stage == .turnTotal }.map(\.requestsSent) == [3, 1])
        #expect(report.samples.filter { $0.stage != .turnTotal }.allSatisfy { $0.requestsSent == nil }, "only the turn's own record")
    }

    @Test(.timeLimit(.minutes(1)))
    func aTurnSentAgainHasALineForEachTry() async throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        let rig = Rig(turns: [[VM.Step(event: .turnFinished(TokenUsage(), .completed), afterMs: 300)], VM.turn(["done \"ok\""])], settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        let found = try lines(in: folder)
        #expect(found.map(\.turn) == [1, 1])
        #expect(found.map(\.retries) == [0, 1])
        #expect(found.map(\.end) == [.empty, .done])
        #expect(found[0].sendToFirstTokenMs == nil && found[0].commands == 0)
    }

    @Test func theTimingLogKeepsAWeekAndLeavesOtherFilesAlone() throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["latency-2026-12-01.jsonl", "latency-2026-12-14.jsonl", "latency-2026-12-15.jsonl", "notes.txt"] {
            try Data("x\n".utf8).write(to: folder.appending(path: name))
        }
        let utc = TimeZone(identifier: "UTC")!
        let today = ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z")!
        let log = TimingLog(directory: folder, timeZone: utc, now: { today })
        #expect(log.fileName(for: today) == "latency-2026-12-22.jsonl")
        let line = TurnTiming(run: 1, at: 2, turn: 1, retries: 0, settleMs: nil, sendToFirstTokenMs: 1500.3, firstTokenToFirstCommandMs: 12,
                              turnTotalMs: 2100, commands: 4, end: .continued, pictureLongSide: 1440)
        log.append(line)
        log.append(line)
        log.flush()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))
        #expect(names == ["latency-2026-12-15.jsonl", "latency-2026-12-22.jsonl", "notes.txt"], "more than 7 days old: deleted")
        let written = try String(contentsOf: folder.appending(path: "latency-2026-12-22.jsonl"), encoding: .utf8)
        #expect(written.split(separator: "\n").count == 2, "one line each, appended")
        #expect(written.hasPrefix("{\"at\":2,\"commands\":4,\"end\":\"continued\","), "\(written)")
    }

    /// One line with every field: the speed fields, the element list's (with what the walk saw
    /// and the cut dropped), a session's request number, a quick request's `local` and a spoken
    /// request's speech timing. On a real line `local` and the element fields never meet (a
    /// quick request reads no list); the format holds them all.
    @Test func aFullTimingLineCarriesEveryField() throws {
        let folder = scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let utc = TimeZone(identifier: "UTC")!
        let today = ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z")!
        let log = TimingLog(directory: folder, timeZone: utc, now: { today })
        let elements = TurnElementNumbers(elementsMs: 41.5, elementsCount: 150, elementsTruncated: true, elementClicks: 2, labelClicks: 1,
                                          pointClicks: 1, elementsSeen: 212, elementsDropped: 62)
        var full = TurnTiming(run: 1, at: 2, turn: 3, retries: 1, settleMs: 80.2, sendToFirstTokenMs: 900.5, firstTokenToFirstCommandMs: 12.1,
                              turnTotalMs: 1500, commands: 4, end: .done, pictureLongSide: 1440, requestsSent: 2, elements: elements,
                              lastInputToFrameMs: 35.4, request: 2)
        full.local = 1
        full.lastSpeechToRequestMs = 950.3
        full.speechEndPauseMs = 800
        log.append(full)
        log.flush()
        let written = try String(contentsOf: folder.appending(path: "latency-2026-12-22.jsonl"), encoding: .utf8)
        let lines = written.split(separator: "\n")
        try #require(lines.count == 1)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        let keys = Set(object.keys)
        let expected: Set<String> = [
            "run", "at", "turn", "retries", "settleMs", "sendToFirstTokenMs", "firstTokenToFirstCommandMs", "turnTotalMs", "commands", "end",
            "pictureLongSide", "requestsSent", "elementsMs", "elementsCount", "elementsTruncated", "elementsSeen", "elementsDropped",
            "elementClicks", "pointClicks", "labelClicks", "lastInputToFrameMs", "request", "local", "lastSpeechToRequestMs", "speechEndPauseMs",
        ]
        #expect(keys == expected, "missing \(expected.subtracting(keys)), extra \(keys.subtracting(expected))")
        let read = try JSONDecoder().decode(TurnTiming.self, from: Data(lines[0].utf8))
        #expect(read == full, "it reads back as written")
        #expect(read.elementsSeen == 212)
        #expect(read.elementsDropped == 62)
        #expect(read.local == 1)
        #expect(read.lastSpeechToRequestMs == 950.3)
        #expect(read.speechEndPauseMs == 800)
    }

    @Test func millisecondsKeepOneDecimal() {
        #expect(TurnTiming.milliseconds(1_234_567) == 1.2)
        #expect(TurnTiming.milliseconds(1_250_000) == 1.3)
        #expect(TurnTiming.milliseconds(0) == 0)
    }

    // MARK: - Speed B, change 1: no `done` before the model has seen what its clicks did

    /// Live: six clicks on small keys and `done` in one reply; the clicks had missed and the run
    /// reported success with a wrong result on screen. The `done` waits for the next picture.
    @Test(.timeLimit(.minutes(1)))
    func aDoneInTheSameReplyAsClicksWaitsForTheNextPicture() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "click 200,200", "done \"391\""]), VM.turn(["done \"391\""])])
        #expect(await rig.loop.run(task: "work out 17 times 23") == .done(summary: "391", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2, "one more turn, with the picture after the clicks")
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok", "#3 \(doneBeforeSeeing("actions"))"])
        #expect(notes(sent[1]).contains("#1 and #2 ran; #3 was not run because you have not seen the result of your actions yet. "
                                        + "Look at the new picture and write done if it shows the task is complete, or correct it."))
        #expect(await rig.role(.watcher)?.sent.isEmpty == true, "no watcher call")
        #expect(await rig.hands.records.count == 2, "the clicks ran once")
    }

    /// Every pointer command counts, not only a plain click. With `doneUnseen` the receipt
    /// names the kind of input, as before.
    @Test(.timeLimit(.minutes(1)), arguments: [("click 100,100 right", "clicks"), ("click 100,100 x2", "clicks"),
                                              ("drag 100,100 -> 300,300", "mouse input"), ("scroll 3 at 100,100", "mouse input"),
                                              ("move 100,100", "mouse input")])
    func aDoneAfterAnyPointerCommandWaits(line: String, words: String) async throws {
        for unseen in [false, true] {
            var s = AgentSettings.testing
            s.doneUnseen = unseen
            let rig = Rig(turns: [VM.turn([line, "done \"ok\""]), VM.turn(["done \"ok\""])], settings: s)
            #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
            let sent = await rig.actor.sent
            try #require(sent.count == 2)
            #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 \(doneBeforeSeeing(unseen ? words : "actions"))"], "\(unseen)")
        }
    }

    /// Live: with `done` taken at once, 2 of 7 keyboard-only runs reported a wrong result (Return
    /// repeated a sum; a lost `type` line). A `done` after keys or typing waits for the picture
    /// after them too; with no input in the turn it is taken at once.
    /// (`open-app` that ran: FocusWiringTests, which has a launcher.)
    @Test(.timeLimit(.minutes(1)), arguments: [["type \"17*23\"", "key return", "done \"391\""], ["type \"391\"", "done \"391\""],
                                              ["key cmd+a", "done \"391\""]])
    func aDoneAfterKeyboardInputWaits(lines: [String]) async throws {
        let rig = Rig(turns: [VM.turn(lines), VM.turn(["done \"391\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "391", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2, "one more turn, with the picture after the input")
        #expect(sent[1].receipts.last?.modelText == "#\(lines.count) \(doneBeforeSeeing("actions"))")
        #expect(await rig.role(.watcher)?.sent.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDoneWithNoInputInItsTurnIsTakenAtOnce() async throws {
        let rig = Rig(turns: [VM.turn(["say \"It is 391.\"", "done \"391\""]), VM.turn(["done \"not this one\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "391", verified: nil))
        #expect(await rig.actor.sent.count == 1, "no extra turn")
    }

    /// `doneUnseen` (for measurement) takes a `done` at once after keyboard input, `open-app`
    /// or no input, as before.
    @Test(.timeLimit(.minutes(1)), arguments: [["type \"17*23\"", "key return", "done \"391\""], ["done \"391\""],
                                              ["open-app \"Calculator\"", "done \"391\""]])
    func withDoneUnseenADoneAfterKeyboardInputOrNoInputIsTakenAtOnce(lines: [String]) async throws {
        var s = AgentSettings.testing
        s.doneUnseen = true
        let rig = Rig(turns: [VM.turn(lines), VM.turn(["done \"not this one\""])], settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "391", verified: nil))
        #expect(await rig.actor.sent.count == 1, "no extra turn")
        #expect(await rig.role(.watcher)?.sent.isEmpty == true)
    }

    @Test func doneUnseenIsOffByDefault() {
        #expect(!AgentSettings().doneUnseen)
    }

    /// Nothing the model wrote after a `done` that was held back runs either.
    @Test(.timeLimit(.minutes(1)))
    func nothingAfterAHeldBackDoneRuns() async throws {
        // All three lines arrive at once, so the click after `done` is in hand when `done` is held back.
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["click 100,100", "done \"ok\"", "click 300,300"]), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 1)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 \(doneBeforeSeeing("actions"))", "#3 \(doneBeforeSeeing("actions"))"])
    }

    /// With `verifyDone` nothing changes: the watcher checks the `done` from a fresh frame.
    @Test(.timeLimit(.minutes(1)))
    func withVerifyDoneTheWatcherStillChecksADoneAfterClicks() async throws {
        var s = AgentSettings.testing
        s.verifyDone = true
        let rig = Rig(turns: [VM.turn(["click 100,100", "done \"391\""])], settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "391", verified: true))
        #expect(await rig.actor.sent.count == 1)
        #expect(await rig.role(.watcher)?.sent.count == 1)
    }

    // MARK: - Speed B, change 3: a click that just misses the working app's window

    /// Live: a click landed 3 points outside the working app's window, on another app's window;
    /// that app came to the front and covered the target.
    @Test(.timeLimit(.minutes(1)))
    func aClickJustOutsideTheWorkingWindowOnAnotherAppIsHeldBack() async throws {
        // Both lines arrive at once, so the second is in hand when the first is held back.
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["click 403,300", "click 200,200"]), VM.turn(["done \"ok\""])], targets: NearMissDesktop())
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty, "neither click was posted")
        let sent = await rig.actor.sent
        try #require(sent.count == 2, "a fresh picture follows")
        let words = "not run: that point is just outside Calculator's window, on Finder; aim inside the window, or use open-app to switch apps."
        #expect(sent[1].receipts.map(\.modelText) == ["#1 \(words)", "#2 \(words)"])
        #expect(notes(sent[1]).contains("Nothing ran; #1 and #2 were not run because that point is just outside Calculator's window, on Finder. "
                                        + "Aim inside the window, or use open-app to switch apps."))
        #expect(sent[1].receipts.allSatisfy { $0.isHeldBack }, "held back, not failed")
    }

    enum NearMissCase: String, CaseIterable, Sendable {
        /// 60 points outside the window: a deliberate click on another visible window.
        case farAway
        /// The other process is no regular app (the Dock, the menu bar, Control Centre).
        case notARegularApp
        /// The working app has no focused window.
        case noFocusedWindow
        /// The facts about the apps cannot be read (`TargetIdentifying.appFacts` gives nil).
        case unreadable
    }

    @Test(.timeLimit(.minutes(1)), arguments: NearMissCase.allCases)
    func aClickNearTheWorkingWindowRunsWhenTheRuleDoesNotApply(_ c: NearMissCase) async throws {
        var desktop = NearMissDesktop()
        var line = "click 403,300"
        switch c {
        case .farAway: line = "click 460,300"
        case .notARegularApp: desktop.otherIsRegular = false
        case .noFocusedWindow: desktop.workingWindow = nil
        case .unreadable: desktop.readable = false
        }
        let rig = Rig(turns: [VM.turn([line]), VM.turn(["done \"ok\""])], targets: desktop)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 1, "the click ran as before")
        #expect(await rig.actor.sent[1].receipts.map(\.modelText) == ["#1 ok"])
    }

    /// A click inside the working window, on an element of the working app, runs.
    @Test(.timeLimit(.minutes(1)))
    func aClickInsideTheWorkingWindowRuns() async throws {
        let rig = Rig(turns: [VM.turn(["click 200,200"]), VM.turn(["done \"ok\""])], targets: NearMissDesktop())
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 1)
    }
}

private func notes(_ input: TurnInput) -> [String] { input.notes.compactMap { if case .text(let t) = $0 { t } else { nil } } }

/// The receipt of a `done` written in the same reply as pointer input (`words`: "clicks" or
/// "mouse input").
private func doneBeforeSeeing(_ words: String) -> String {
    "not run: you have not seen the result of your \(words) yet; look at the new picture and write done if it shows the task is complete, or correct it."
}

private let calculatorPID: Int32 = 30
private let finderPID: Int32 = 77
/// Calculator's window, in screen points (the rig's pictures map one to one).
private let calculatorWindow = CGRect(x: 100, y: 100, width: 300, height: 400)

/// Calculator in front with the keyboard focus; to the right of its window, a Finder window.
private struct NearMissDesktop: TargetIdentifying {
    var otherIsRegular: Bool? = true
    var workingWindow: CGRect? = calculatorWindow
    var readable = true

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
        guard readable else { return nil }
        switch pid {
        case calculatorPID: return AppFacts(name: "Calculator", isRegular: true, focusedWindowFrame: workingWindow)
        case finderPID: return AppFacts(name: "Finder", isRegular: otherIsRegular, focusedWindowFrame: CGRect(x: 500, y: 0, width: 900, height: 900))
        default: return nil
        }
    }
}
