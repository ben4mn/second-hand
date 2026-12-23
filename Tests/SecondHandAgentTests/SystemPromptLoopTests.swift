import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandAgent

// Input that would reach a macOS consent or password prompt does not run; the run pauses
// and the person answers the prompt themselves, then resumes.

private let consent = "com.apple.UserNotificationCenter"
private let paused = RunOutcome.paused(.targetChanged(AgentLoop.systemPromptMessage))

/// TextEdit in front; the prompt owns the window under (100, 100) only.
private func promptAt100(_ p: CGPoint?) -> ActionContext? {
    guard let p else { return nil }
    let owner = hypot(p.x - 100, p.y - 100) < 1 ? consent : "com.apple.TextEdit"
    return ActionContext(frontmostBundleID: "com.apple.TextEdit", pointerOwnerBundleIDs: [owner])
}

@Suite(.serialized)
struct SystemPromptLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func aClickOnThePromptIsRefusedAndPauses() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "click 300,300", "done"]), VM.turn(["done \"after the prompt\""])],
                      contextAt: promptAt100)
        let outcome = await rig.loop.run(task: "go")
        #expect(outcome == paused)
        #expect(await rig.hands.records.isEmpty, "neither click ran: the rest of the turn is dropped")
        #expect(await rig.loop.state == .paused(.targetChanged(AgentLoop.systemPromptMessage)))
        let blocked = await rig.audit.records.filter { $0.command == "click 100,100" }.first
        #expect(blocked?.reason == DefaultSafetyPolicy.systemPromptReason)

        // The person answers the prompt and resumes: the run goes on, and the model was told.
        #expect(await rig.loop.resume() == .done(summary: "after the prompt", verified: nil))
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.notes.contains(.text(AgentLoop.systemPromptNote)))
        #expect(second.receipts.contains { $0.outcome == .blocked(reason: DefaultSafetyPolicy.systemPromptReason) })
    }

    @Test(.timeLimit(.minutes(1)))
    func aClickElsewhereWhileThePromptIsUpStillRuns() async {
        let rig = Rig(turns: [VM.turn(["click 300,300", "done"]), VM.turn(["done"])], contextAt: promptAt100)
        #expect(await rig.loop.run(task: "go") == .done(summary: "", verified: nil))
        #expect(await rig.hands.records.map(\.command.command) == [.click(at: ActionPoint(300, 300), button: .left, count: 1)])
    }

    @Test(.timeLimit(.minutes(1)))
    func aDragThatEndsOnThePromptIsRefused() async {
        let rig = Rig(turns: [VM.turn(["drag 300,300 -> 100,100", "done"])], contextAt: promptAt100)
        #expect(await rig.loop.run(task: "go") == paused)
        #expect(await rig.hands.records.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func keysAndTypingWithTheFocusInThePromptAreRefused() async {
        for line in ["key return", "type \"hunter2\""] {
            // The focus (a lookup without a point) is in SecurityAgent; TextEdit is in front.
            let rig = Rig(turns: [VM.turn([line, "done"])],
                          contextAt: { p in p == nil ? ActionContext(frontmostBundleID: "com.apple.TextEdit", keyboardOwnerBundleIDs: ["com.apple.SecurityAgent"]) : nil })
            #expect(await rig.loop.run(task: "go") == paused, "\(line)")
            #expect(await rig.hands.records.isEmpty, "\(line)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func handsOwnLastCheckPausesToo() async {
        // The prompt appeared after the loop's review: Hands' gate refuses at the last moment.
        let rig = Rig(turns: [VM.turn(["click 300,300", "click 400,400", "done"])])
        await rig.hands.refuse(.click(at: ActionPoint(300, 300), button: .left, count: 1), reason: DefaultSafetyPolicy.systemPromptReason)
        #expect(await rig.loop.run(task: "go") == paused)
        #expect(await rig.hands.records.map(\.command.command) == [.click(at: ActionPoint(300, 300), button: .left, count: 1)],
                "only the refused click reached Hands")
    }

    @Test func theFocusLineNamesAPrompt() {
        let prompt = TargetIdentity(pid: 7, element: TargetToken(1), window: TargetToken(2), appName: "UserNotificationCenter",
                                    roleDescription: "button", title: "Allow", bundleID: "COM.APPLE.UserNotificationCenter")
        #expect(AgentLoop.focusLine(prompt, policy: DefaultSafetyPolicy()) == AgentLoop.systemPromptFocusLine)
        let editor = TargetIdentity(pid: 8, element: TargetToken(1), window: TargetToken(2), appName: "TextEdit",
                                    roleDescription: "text area", bundleID: "com.apple.TextEdit")
        #expect(AgentLoop.focusLine(editor, policy: DefaultSafetyPolicy()) == "TextEdit, text area")
    }
}
