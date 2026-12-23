import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandAgent

// A line of the reply that would have been a command but does not parse stops the rest of
// the turn (docs/agent-loop.md, "A line that does not parse"). Live: the `type` line was lost,
// `key return` ran alone and `done` ended the task; in a chat app that sends what is in the box.

private func notes(_ input: TurnInput) -> [String] { input.notes.compactMap { if case .text(let t) = $0 { t } else { nil } } }

private func parseIssues(_ input: TurnInput) -> [ParseIssue] {
    input.notes.compactMap { if case .parseIssues(let i) = $0 { i } else { nil } }.flatMap { $0 }
}

/// The receipt of a command after line `line` did not parse.
private func afterBadLine(_ line: Int) -> String {
    "not run: line \(line) of your reply was not understood, so the rest of the turn did not run; you now see the newest screen. "
        + "Send this again if it still applies."
}

@Suite(.serialized)
struct BadLineLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func nothingAfterABadLineRunsAndTheTurnDoesNotFinish() async throws {
        // All lines arrive at once: `key return` and `done` are in hand when the bad line is found.
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["type 58*37=", "key return", "done \"2146\""]), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "work out 58 times 37") == .done(summary: "ok", verified: nil), "the first done was not taken")
        #expect(await rig.hands.records.isEmpty, "Return did not go out")
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 \(afterBadLine(1))", "#2 \(afterBadLine(1))"])
        #expect(parseIssues(sent[1]).map(\.line) == [1] && parseIssues(sent[1]).first?.message == "type: expected quoted text")
        #expect(notes(sent[1]).contains("Nothing ran; #1 and #2 were not run because line 1 of your reply was not understood, so the rest of "
                                        + "the turn did not run. Send them again if they still apply."))
    }

    @Test(.timeLimit(.minutes(1)))
    func whatRanBeforeTheBadLineStands() async throws {
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["key cmd+a", "key bogus+", "type \"x\""]), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [.key([KeyChord(.cmd, .character("a"))])])
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 \(afterBadLine(2))"])
        #expect(notes(sent[1]).contains("#1 ran; #2 was not run because line 2 of your reply was not understood, so the rest of the turn "
                                        + "did not run. Send it again if it still applies."))
    }

    /// Prose (`notACommand`) stays ignored: it never stops a turn.
    @Test(.timeLimit(.minutes(1)))
    func proseBetweenCommandsDoesNotStopATurn() async throws {
        let rig = Rig(turns: [VM.turn(["Sure, I will select all.", "key cmd+a", "Now the copy.", "key cmd+c", "That is it."]), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 2)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok"])
        #expect(parseIssues(sent[1]).isEmpty, "prose is not reported")
    }

    /// Prose that starts with a capitalised command word is prose too (review 22 Dec).
    @Test(.timeLimit(.minutes(1)))
    func capitalisedProseBetweenCommandsDoesNotStopATurn() async throws {
        let rig = Rig(turns: [VM.turn(msPerLine: 0, ["key cmd+a", "Click \"=\" to see the total.", "key cmd+c", "Wait for the copy."]),
                              VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 2)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 ok"])
        #expect(parseIssues(sent[1]).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLineTooLongStopsTheTurnToo() async throws {
        let long = "click " + String(repeating: "1", count: 70_000)
        let rig = Rig(turns: [VM.turn(msPerLine: 0, [long, "key return"]), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 \(afterBadLine(1))"])
        #expect(parseIssues(sent[1]).map(\.kind) == [.lineTooLong])
    }

    /// A `done` taken before the bad line stands: nothing after a `done` runs anyway.
    @Test(.timeLimit(.minutes(1)))
    func aBadLineAfterATakenDoneChangesNothing() async throws {
        let rig = Rig(turns: [VM.turn(["done \"ok\"", "type oops"]), VM.turn(["done \"not this one\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.actor.sent.count == 1)
    }

    /// The loop says when it drops a line, in stream order, with its kind and message (the CLI
    /// prints it); prose is not announced.
    @Test(.timeLimit(.minutes(1)))
    func eachDroppedLineIsAnnouncedWhenItIsFound() async throws {
        let rig = Rig(turns: [VM.turn(["key cmd+a", "type hello", "key return"]), VM.turn(["Looks right.", "done \"ok\""])])
        let updates = rig.loop.updates
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        var seen: [String] = []
        var finished = 0
        for await u in updates {
            switch u {
            case .receipt(let r): seen.append("receipt #\(r.seq)")
            case .parseIssue(let i): seen.append("issue line \(i.line) \(i.kind.rawValue): \(i.message)")
            case .turnFinished: finished += 1
            default: break
            }
            if finished == 1 { break }
        }
        #expect(seen == ["receipt #1", "issue line 2 invalidArguments: type: expected quoted text", "receipt #2"]
                    || seen == ["receipt #1", "issue line 2 invalidArguments: type: expected quoted text"],
                "\(seen)")
        #expect(seen.filter { $0.hasPrefix("issue") }.count == 1)
    }

    /// Classic mode runs the reply's commands after it ends: a bad line stops the rest there too.
    @Test(.timeLimit(.minutes(1)))
    func classicModeStopsAtTheBadLineToo() async throws {
        var s = AgentSettings.testing
        s.mode = .classic
        let rig = Rig(turns: [VM.turn(["key cmd+a", "type hello", "key return"]), VM.turn(["done \"ok\""])], settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.count == 1)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok", "#2 \(afterBadLine(2))"])
    }
}
