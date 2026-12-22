import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// T4: replies without a command. An empty reply is a passing server fault: the same turn is
// sent again (at most twice more, no new turn number). A reply with text but no command is
// noted on the next turn. Three turns in a row without a command end the run.

/// An empty reply: the server's content is empty; its reasoning text (if any) never counts.
private func empty(reasoning: String? = nil) -> [VM.Step] {
    reasoning.map { [VM.Step(event: .textDelta($0), afterMs: 300)] } ?? [VM.Step(event: .turnFinished(TokenUsage(), .completed), afterMs: 300)]
}

/// The run's `noCommand` and `turnStarted` updates, in order.
private func watch(_ loop: AgentLoop) -> Task<[String], Never> {
    Task {
        var seen: [String] = []
        for await u in loop.updates {
            switch u {
            case .turnStarted(let n): seen.append("turn \(n)")
            case .noCommand(let r): seen.append(ReplyWording.line(r))
            default: break
            }
            if seen.count >= 64 { break }
        }
        return seen
    }
}

@Suite(.serialized)
struct NoCommandReplyTests {
    @Test(.timeLimit(.minutes(1)))
    func emptyTwiceThenACommandLosesNoTurn() async throws {
        let rig = Rig(turns: [VM.turn(["say \"hi\""]), empty(), empty(reasoning: "I should click the field"), VM.turn(["click 10,10"]),
                              VM.turn(["done \"ok\""])])
        let log = watch(rig.loop)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        await rig.loop.stop()
        #expect(await rig.hands.records.map(\.command.command) == [.click(at: ActionPoint(10, 10), button: .left, count: 1)])
        let sent = await rig.actor.sent
        try #require(sent.count == 5)
        #expect(sent[1].receipts.map(\.modelText) == ["#1 ok"], "turn 1's receipt")
        #expect(sent[2].receipts == sent[1].receipts && sent[3].receipts == sent[1].receipts && sent[2].notes == sent[1].notes
                && sent[3].notes == sent[1].notes, "the same turn sent again: the same receipts and notes")
        #expect(!sent[3].notes.contains(.text(ReplyWording.noCommandNote)), "a retried empty reply is not the model's fault")
        log.cancel()
        let lines = await log.value
        #expect(lines.prefix(6) == ["turn 1", "turn 2", "The reply was empty; sending the same turn again (1 of 2).",
                                    "The reply was empty; sending the same turn again (2 of 2).", "turn 3"], "\(lines)")
    }

    @Test(.timeLimit(.minutes(1)))
    func threeEmptyRepliesInOneTurnCountAsOneTurnWithoutACommand() async throws {
        let rig = Rig(turns: [empty(), empty(), empty(), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 4)
        #expect(sent[3].userText == "x", "the task is sent again, never lost")
        #expect(sent[3].notes.contains(.text(ReplyWording.noCommandNote)))
    }

    @Test(.timeLimit(.minutes(1)))
    func proseWithoutACommandIsNotedOnTheNextTurn() async throws {
        let rig = Rig(turns: [VM.reply("I will open the Calculator app and then type the sum."), VM.turn(["done \"ok\""])])
        let log = watch(rig.loop)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        await rig.loop.stop()
        let sent = await rig.actor.sent
        try #require(sent.count == 2, "prose is not sent again: it is the model's answer")
        #expect(sent[1].notes.contains(.text("Your last reply had no command, so nothing ran. Start your reply with a command.")))
        log.cancel()
        #expect(await log.value.contains("The reply had no command, so nothing ran."))
    }

    @Test(.timeLimit(.minutes(1)))
    func linesItDidNotUnderstandSayItAlready() async throws {
        let rig = Rig(turns: [VM.turn(["click here"]), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let notes = await rig.actor.sent[1].notes
        #expect(notes.contains { if case .parseIssues = $0 { true } else { false } })
        #expect(!notes.contains(.text(ReplyWording.noCommandNote)), "one line about it, not two")
    }

    @Test(.timeLimit(.minutes(1)))
    func threeTurnsWithoutACommandEndTheRun() async throws {
        var s = AgentSettings.testing
        s.maxTurns = 15
        let rig = Rig(turns: [VM.reply("Let me think."), empty(), empty(), empty(), VM.reply("Still thinking."), VM.turn(["done \"never\""])], settings: s)
        let message = "The model answered 3 times without a command. Try again, or choose another setup in Settings."
        #expect(await rig.loop.run(task: "x") == .paused(.error(message)))
        #expect(await rig.loop.state == .paused(.error(message)))
        #expect(await rig.actor.sent.count == 5, "prose, three empty replies (one turn), prose: three turns")
    }

    @Test(.timeLimit(.minutes(1)))
    func aCommandBetweenResetsTheCount() async throws {
        let rig = Rig(turns: [VM.reply("a"), VM.reply("b"), VM.turn(["say \"c\""]), VM.reply("d"), VM.reply("e"), VM.turn(["done \"ok\""])])
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
    }

    @Test func theLogLinesAndTheFailure() {
        #expect(ReplyWording.line(.empty(retry: 1, of: 2)) == "The reply was empty; sending the same turn again (1 of 2).")
        #expect(ReplyWording.line(.empty(retry: nil, of: 2)) == "The reply was empty, so nothing ran.")
        #expect(ReplyWording.line(.noCommand) == "The reply had no command, so nothing ran.")
        #expect(AgentSettings().emptyReplyRetries == 2 && AgentSettings().noCommandTurnsLimit == 3)
    }
}
