import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import SecondHandTesting
import Synchronization
import Testing
@testable import SecondHandAgent

// The user's own request approves what it asked for in plain words (docs/brain.md, "Safety"):
// no prompt and no safety-model call, and the audit line says so with a fixed reason.

private let composer = ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXTitle: "Message #general",
                                     targetAXRole: "AXTextArea")
private let payButton = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXTitle: "Pay now", targetAXRole: "AXButton")

private func waitForConfirmation(_ loop: AgentLoop) async -> String? {
    for await state in loop.stateChanges { if case .waitingForUser(.confirmation(let r)) = state { return r } }
    return nil
}

/// A prompt is never answered in these tests unless the test answers it: a run that ends on its
/// own showed none. This also counts the prompts it saw, to say so in the checks.
private final class Prompts: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var seen: Int { count.withLock { $0 } }
}

private func countPrompts(_ loop: AgentLoop) -> (Prompts, Task<Void, Never>) {
    let prompts = Prompts()
    let task = Task { for await u in loop.updates { if case .confirmationNeeded = u { prompts.add() } } }
    return (prompts, task)
}

/// The seqs the loop said the request approved.
private final class Approvals: Sendable {
    private let seqs = Mutex<[Int]>([])
    func add(_ seq: Int) { seqs.withLock { $0.append(seq) } }
    var all: [Int] { seqs.withLock { $0 } }
}

private let safetyAsks: [ModelRole: [[VirtualModel.Step]]] = [.safety: [VirtualModel.reply("CONFIRM\nsends a message")]]

@Suite(.serialized)
struct RequestApprovalLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func aRequestToSendRunsReturnInAChatComposerWithoutAPrompt() async throws {
        let rig = Rig(turns: [VM.turn(["key return"]), VM.turn(["done \"sent\""])], roles: safetyAsks, context: composer)
        let (prompts, follower) = countPrompts(rig.loop)
        defer { follower.cancel() }
        #expect(await rig.loop.run(task: "send Clay a message saying hi") == .done(summary: "sent", verified: nil))
        #expect(await rig.hands.records.count == 1, "Return ran")
        #expect(await rig.role(.safety)?.sent.isEmpty == true, "the safety model was not called")
        #expect(prompts.seen == 0)
        let line = try #require(await rig.audit.records.first { $0.command == "key return" })
        #expect(line.verdict == "allow")
        #expect(line.reason == "The request asked for this.", "the fixed reason, never the request's text")
    }

    /// The run's trace says where a prompt would have been (`AgentUpdate.approvedByRequest`):
    /// once per command, also for a `type` that streams in pieces.
    @Test(.timeLimit(.minutes(1)))
    func theLoopSaysOnceForEachCommandTheRequestApproved() async throws {
        let rig = Rig(turns: [VM.turn(["type \"see you at 5\\n\"", "key return"]), VM.turn(["done \"sent\""])], roles: safetyAsks,
                      context: composer)
        let approved = Approvals()
        let follower = Task { for await u in rig.loop.updates { if case .approvedByRequest(let seq) = u { approved.add(seq) } } }
        defer { follower.cancel() }
        #expect(await rig.loop.run(task: "message Clay that I'm late") == .done(summary: "sent", verified: nil))
        let both = await eventually(5) { approved.all.count >= 2 }
        #expect(both)
        #expect(approved.all == [1, 2], "one each: the typed line break and the Return")
    }

    @Test(.timeLimit(.minutes(1)))
    func withTheOptionOffTheSameRequestAsks() async throws {
        var s = AgentSettings.testing
        s.requestCanApprove = false
        let rig = Rig(turns: [VM.turn(["key return"]), VM.turn(["done \"sent\""])], roles: safetyAsks, settings: s, context: composer)
        let loop = rig.loop
        async let outcome = loop.run(task: "send Clay a message saying hi")
        #expect(await waitForConfirmation(loop) == "This would send what is typed in Slack.")
        #expect(await eventually(5) { await rig.role(.safety)?.sent.count == 1 }, "the safety model reviews beside the prompt")
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "sent", verified: nil))
        #expect(await rig.audit.records.first { $0.command == "key return" }?.verdict == "confirm")
    }

    @Test(.timeLimit(.minutes(1)))
    func aRequestWithoutTheVerbAsks() async throws {
        let rig = Rig(turns: [VM.turn(["key return"]), VM.turn(["done \"sent\""])], roles: safetyAsks, context: composer)
        let loop = rig.loop
        async let outcome = loop.run(task: "open the general channel")
        #expect(await waitForConfirmation(loop) == "This would send what is typed in Slack.")
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "sent", verified: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func aPaymentAlwaysAsks() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100"]), VM.turn(["done \"paid\""])], roles: [.safety: [VM.reply("CONFIRM\nspends money")]],
                      context: payButton)
        let loop = rig.loop
        async let outcome = loop.run(task: "pay the invoice and send the receipt to Pat")
        #expect(await waitForConfirmation(loop) == "\"Pay now\" looks like it will spend money")
        #expect(await rig.hands.records.isEmpty, "nothing runs before the answer")
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "paid", verified: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func aModelWrittenConfirmStaysAPrompt() async throws {
        let rig = Rig(turns: [VM.turn(["confirm \"Delete 3 files?\"", "key cmd+delete"]), VM.turn(["done \"deleted\""])])
        let loop = rig.loop
        async let outcome = loop.run(task: "delete the three files")
        #expect(await waitForConfirmation(loop) == "Delete 3 files?")
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "deleted", verified: nil))
    }

    @Test(.timeLimit(.minutes(1)))
    func anEarlierRequestOfTheSessionDoesNotApproveTheNextOne() async throws {
        var s = AgentSettings.testing
        s.staysOpenAfterDone = true
        let rig = Rig(turns: [VM.turn(["done \"first\""]), VM.turn(["key return"]), VM.turn(["done \"second\""])],
                      roles: safetyAsks, settings: s, context: composer)
        #expect(await rig.loop.submitRequest("now press return in the box"))
        await rig.loop.endConversation()
        let loop = rig.loop
        let run = Task { await loop.run(task: "send Clay a message saying hi") }
        #expect(await waitForConfirmation(loop) == "This would send what is typed in Slack.", "the second request asked for no send")
        await loop.confirmPending(true)
        #expect(await run.value == .done(summary: "second", verified: nil))
        #expect(await rig.audit.records.first { $0.command == "key return" }?.verdict == "confirm")
    }

    @Test(.timeLimit(.minutes(1)))
    func wordsSpokenDuringTheRequestApprove() async throws {
        let rig = Rig(turns: [VM.turn(msPerLine: 400, ["click 10,10", "click 20,20"]), VM.turn(["key return"]), VM.turn(["done \"sent\""])],
                      roles: safetyAsks, context: composer)
        await rig.hands.setOnExecute { [loop = rig.loop] c in if c.seq == 1 { await loop.userStartedSpeaking() } }
        let (prompts, follower) = countPrompts(rig.loop)
        defer { follower.cancel() }
        let run = Task { await rig.loop.run(task: "open the general channel") }
        #expect(await eventually { await rig.loop.state == .waitingForUser(.speech) })
        await rig.loop.userFinishedSpeaking(Utterance(text: "and send it to Clay"))
        #expect(await run.value == .done(summary: "sent", verified: nil))
        #expect(prompts.seen == 0)
        #expect(await rig.role(.safety)?.sent.isEmpty == true)
        #expect(await rig.audit.records.first { $0.command == "key return" }?.reason == "The request asked for this.")
    }

    @Test(.timeLimit(.minutes(1)))
    func wordsSpokenDuringTheRequestCanAlsoTakeItBack() async throws {
        let rig = Rig(turns: [VM.turn(msPerLine: 400, ["click 10,10", "click 20,20"]), VM.turn(["key return"]), VM.turn(["done \"not sent\""])],
                      roles: safetyAsks, context: composer)
        await rig.hands.setOnExecute { [loop = rig.loop] c in if c.seq == 1 { await loop.userStartedSpeaking() } }
        let loop = rig.loop
        let run = Task { await loop.run(task: "open the general channel") }
        #expect(await eventually { await loop.state == .waitingForUser(.speech) })
        await loop.userFinishedSpeaking(Utterance(text: "but don't send it yet"))
        #expect(await waitForConfirmation(loop) == "This would send what is typed in Slack.")
        await loop.confirmPending(false)
        #expect(await run.value == .done(summary: "not sent", verified: nil))
        #expect(await rig.hands.records.count == 1, "only the first click ran")
    }
}

// MARK: - A click that names the control

private let sendButton = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")

@Suite(.serialized)
struct NamedControlApprovalLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func aModelsClickOnTheNamedControlRunsWithoutAPrompt() async {
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"sent\""])], roles: safetyAsks, context: sendButton)
        let (prompts, follower) = countPrompts(rig.loop)
        defer { follower.cancel() }
        #expect(await rig.loop.run(task: "click the send button") == .done(summary: "sent", verified: nil))
        #expect(await rig.hands.records.count == 1, "the click ran")
        #expect(prompts.seen == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuickClickOnTheNamedControlRunsWithoutAPrompt() async {
        var s = AgentSettings.testing
        s.quickRequests = true
        let list = FakeElementSource(snapshot: FakeElementSource.makeSnapshot([(.button, "Send", CGRect(x: 300, y: 300, width: 80, height: 30))]))
        let rig = Rig(turns: [], roles: safetyAsks, settings: s, context: sendButton, elements: list)
        let (prompts, follower) = countPrompts(rig.loop)
        defer { follower.cancel() }
        #expect(await rig.loop.run(task: "click the send button") == .done(summary: QuickRequests.clicked("Send"), verified: nil))
        #expect(await rig.actor.sent.isEmpty, "no model call")
        #expect(prompts.seen == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func withAskAlwaysTheNamedControlStillAsks() async {
        var s = AgentSettings.testing
        s.requestCanApprove = false // `--ask-always`, "Skip the OK when I asked for it" off
        let rig = Rig(turns: [VM.turn(["click 10,10"]), VM.turn(["done \"sent\""])], roles: safetyAsks, settings: s, context: sendButton)
        async let outcome = rig.loop.run(task: "click the send button")
        #expect(await waitForConfirmation(rig.loop) != nil, "it asks")
        await rig.loop.confirmPending(false)
        _ = await outcome
        #expect(await rig.hands.records.isEmpty)
    }
}
