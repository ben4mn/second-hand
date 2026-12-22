import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandAgent

// T8: a wrong NO from the watcher must not keep the actor redoing its work, and a run the
// watcher finds stuck twice ends.

private let no1 = VM.reply("NO\nno TextEdit window with the added text is visible")
private let no2 = VM.reply("NO\na dark window is in front.")

/// The watcher checks `done` only when asked to (`verifyDone`, off by default).
private var checking: AgentSettings {
    var s = AgentSettings.testing
    s.verifyDone = true
    return s
}

@Suite(.serialized)
struct CheckBoundTests {
    @Test(.timeLimit(.minutes(1)))
    func twoNosThenDoneEndsNotConfirmed() async throws {
        let rig = Rig(turns: [VM.turn(["key a", "done \"typed\""]), VM.turn(["key b", "done \"typed\""]), VM.turn(["key c", "done \"typed it\""])],
                      roles: [.watcher: [no1, no2, VM.reply("YES\nnever asked")]], settings: checking)
        let outcome = await rig.loop.run(task: "type the lines")
        #expect(outcome == .done(summary: "typed it. The check of the screen did not confirm it: a dark window is in front.", verified: false))
        #expect(await rig.role(.watcher)?.sent.count == 2, "no third check")
        let sent = await rig.actor.sent
        try #require(sent.count == 3)
        #expect(sent[1].notes.contains(.text("A check of the screen could not confirm that the task is done: no TextEdit window with the added text is visible. "
            + "Input whose receipt was ok has run: do not send it again unless the new frame shows its result is missing. If the task is done, say done again.")))
        #expect(sent[2].notes.contains(.text("A check of the screen could not confirm that the task is done: a dark window is in front. "
            + "Input whose receipt was ok has run: do not send it again unless the new frame shows its result is missing. "
            + "If the task is done, say done: it ends the task without another check.")))
    }

    @Test(.timeLimit(.minutes(1)))
    func aNoThenYesEndsDone() async throws {
        let rig = Rig(turns: [VM.turn(["key a", "done \"typed\""]), VM.turn(["key b", "done \"fixed\""])],
                      roles: [.watcher: [no1, VM.reply("YES\nthe lines are there")]], settings: checking)
        #expect(await rig.loop.run(task: "x") == .done(summary: "fixed", verified: true), "a NO does not stop the run by itself")
        #expect(await rig.actor.sent.count == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func stuckTwiceEndsTheRunAsFailed() async throws {
        var s = AgentSettings.testing
        s.maxTurns = 20
        // Nothing changes on the screen: the watcher is asked after every 3 quiet turns.
        let rig = Rig(turns: Array(repeating: VM.turn(["say \"looking\""]), count: 10),
                      roles: [.watcher: [VM.reply("STUCK\nit opens the same menu again"), VM.reply("STUCK\nthe same menu again.")]], settings: s)
        #expect(await rig.loop.run(task: "x") == .paused(.error("No progress: the same menu again.")))
        let sent = await rig.actor.sent
        #expect(sent.count == 6, "two rounds of three quiet turns")
        #expect(sent[3].notes.contains(.text("You seem stuck: it opens the same menu again. Try a different approach.")), "the first STUCK is a note")
    }

    @Test func theWords() {
        #expect(CheckWording.doneNotConfirmed(summary: "", reason: "no window.") == "The check of the screen did not confirm it: no window.")
        #expect(CheckWording.noProgress("") == "No progress.")
        #expect(AgentSettings().maxDoneRejections == 2 && AgentSettings().maxStuckVerdicts == 2)
    }
}
