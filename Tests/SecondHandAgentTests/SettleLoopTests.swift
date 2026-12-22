import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandAgent

// The settle at the end of a turn counts only what happened after the last input was posted
// (docs/agent-loop.md, "Settle after a turn"). Live: six clicks on Calculator's keys about 90 ms
// apart, ending in "Equals"; the next picture was taken 35 to 53 ms after the last click,
// before its result showed, because an earlier click's change and quiet counted before the
// last click satisfied the settle.

private func ms(_ a: MonotonicInstant, _ b: MonotonicInstant) -> Double { (Double(b.nanoseconds) - Double(a.nanoseconds)) / 1_000_000 }

/// Six clicks 90 ms apart, each taking 60 ms to post. Clicks 1 to 5 change the screen 40 ms
/// after they finish (so during the next click), the last one `lastDelayMs` after it finishes
/// (nil: it changes nothing).
private func sixClicks(lastDelayMs: Int?, settings: AgentSettings = .testing) async -> Rig {
    let rig = Rig(turns: [VM.turn(msPerLine: 90, (1...6).map { "click \($0 * 100),100" }), VM.turn(["done \"ok\""])], settings: settings, configure: { _, screen in
        screen.reactionPlan = { n in
            if n < 6 { return (40, 0) }
            return (lastDelayMs ?? 100_000, 0) // never, within the test
        }
    })
    await rig.hands.setPointerMs(60)
    return rig
}

@Suite(.serialized)
struct SettleLoopTests {
    /// Several inputs close together, then a change 90 ms after the last one: the picture of
    /// the next turn is the one after that change.
    @Test(.timeLimit(.minutes(1)))
    func thePictureAfterQuickClicksShowsTheLastClicksChange() async throws {
        let rig = await sixClicks(lastDelayMs: 90)
        #expect(await rig.loop.run(task: "46 times 19") == .done(summary: "ok", verified: nil))
        let records = await rig.hands.records
        try #require(records.count == 6)
        let last = try #require(records.last?.finishedAt)
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        let picture = try #require(sent[1].frames.last?.info)
        #expect(ms(last, picture.capturedAt) >= 90, "the frame after the last click's change: \(ms(last, picture.capturedAt)) ms")
        #expect(picture.id == rig.screen.latest()?.id, "and nothing newer came")
        let sentAt = try #require(await rig.actor.sentAt.last)
        #expect(ms(last, sentAt) >= 90 + 120, "quiet for settleQuietMs after that change: \(ms(last, sentAt)) ms")
    }

    /// A last input that changes nothing still ends the settle about `turnChangeTimeoutMs`
    /// after it.
    @Test(.timeLimit(.minutes(1)))
    func aLastInputThatChangesNothingEndsAfterTheChangeTimeout() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100"]), VM.turn(["done \"ok\""])], configure: { _, screen in
            screen.reactionPlan = { _ in (100_000, 0) } // nothing changes
        })
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let last = try #require(await rig.hands.records.last?.finishedAt)
        let sentAt = try #require(await rig.actor.sentAt.last)
        let waited = ms(last, sentAt)
        // turnChangeTimeoutMs (300) from the click, then the next picture's encode (15 ms).
        #expect(waited >= 300 && waited < 300 + 60, "\(waited) ms")
    }

    /// Clicks whose last one changes nothing, after earlier changes: the settle still waits
    /// `settleQuietMs` after the last click, never less.
    @Test(.timeLimit(.minutes(1)))
    func theSettleNeverEndsSoonerThanTheQuietTimeAfterTheLastInput() async throws {
        let rig = await sixClicks(lastDelayMs: nil)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        let last = try #require(await rig.hands.records.last?.finishedAt)
        let sentAt = try #require(await rig.actor.sentAt.last)
        #expect(ms(last, sentAt) >= 120, "\(ms(last, sentAt)) ms")
    }

    /// The timing log has, per turn, the time from the previous turn's last input to the
    /// capture of this turn's picture: numbers only.
    @Test(.timeLimit(.minutes(1)))
    func theTimingLogSaysHowLongAfterTheLastInputThePictureWasTaken() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sh-settle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = AgentSettings.testing
        s.timingLogDirectory = folder
        let rig = await sixClicks(lastDelayMs: 90, settings: s)
        #expect(await rig.loop.run(task: "x") == .done(summary: "ok", verified: nil))
        rig.loop.flushTimingLog()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        let text = try String(contentsOf: folder.appending(path: try #require(names.first)), encoding: .utf8)
        let found = try text.split(separator: "\n").map { try JSONDecoder().decode(TurnTiming.self, from: Data($0.utf8)) }
        try #require(found.count == 2)
        #expect(found[0].lastInputToFrameMs == nil, "no input before the first picture")
        let gap = try #require(found[1].lastInputToFrameMs)
        #expect(gap >= 90 && gap < 100, "\(gap) ms")
        #expect(text.contains("\"lastInputToFrameMs\":"), "the key in the line")
    }
}
