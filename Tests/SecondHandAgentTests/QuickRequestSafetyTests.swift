import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Synchronization
import Testing
@testable import SecondHandAgent

// Where quick requests (docs/agent-loop.md, "Quick requests") meet the request that approves
// what it asked for (docs/brain.md, "The request can approve"): a quick request's commands go
// to the safety policy with the request's own words, exactly as a model's commands do, and
// those words are only ever the request that runs.

private let composer = ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXTitle: "Message #general",
                                     targetAXRole: "AXTextArea")
private let sendInSlack = "This would send what is typed in Slack."
/// The safety model, asked beside each prompt, agrees that it asks.
private let safetyAsks: [ModelRole: [[VirtualModel.Step]]] = [.safety: [VirtualModel.reply("CONFIRM\nsends a message")]]

private func waitForConfirmation(_ loop: AgentLoop) async -> String? {
    for await state in loop.stateChanges { if case .waitingForUser(.confirmation(let r)) = state { return r } }
    return nil
}

/// An app whose name holds a word that asks for a send.
private final class Shelf: AppLauncher, Sendable {
    let sendFiles = LaunchableApp(name: "Send Files", bundleID: "com.example.sendfiles", path: "/Applications/Send Files.app")
    private let front = Mutex<String?>(nil)

    func apps(named name: String) async -> [LaunchableApp] {
        [sendFiles].filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func open(_ app: LaunchableApp) async -> Bool {
        front.withLock { $0 = app.bundleID }
        return true
    }

    func isInFront(_ app: LaunchableApp) async -> Bool { front.withLock { $0 } == app.bundleID }
}

private extension AgentSettings {
    /// Quick requests on, and the request's words may approve (the default, said here).
    static var quickApproving: AgentSettings {
        var s = AgentSettings.testing
        s.quickRequests = true
        s.requestCanApprove = true
        return s
    }

    static var quickApprovingOpen: AgentSettings {
        var s = quickApproving
        s.staysOpenAfterDone = true
        return s
    }
}

@Suite(.serialized)
struct QuickRequestSafetyTests {
    // MARK: - The same review as a model's command

    @Test(.timeLimit(.minutes(1)))
    func aQuickReturnInAChatComposerStillAsks() async throws {
        let rig = Rig(turns: [], roles: safetyAsks, settings: .quickApproving, context: composer)
        let loop = rig.loop
        async let outcome = loop.run(task: "press return")
        #expect(await waitForConfirmation(loop) == sendInSlack, "no word of the request asks for a send")
        #expect(await rig.hands.records.isEmpty, "nothing runs before the answer")
        let reviewed = await eventually(5) { await rig.role(.safety)?.sent.count == 1 }
        #expect(reviewed, "the safety model reviews beside the prompt, as for a model's command")
        await loop.confirmPending(true)
        #expect(await outcome == .done(summary: "Pressed Return.", verified: nil))
        #expect(await rig.actor.sent.isEmpty, "still no model call")
        let line = try #require(await rig.audit.records.first { $0.command == "key return" })
        #expect(line.verdict == "confirm")
        #expect(line.reason == sendInSlack)
    }

    @Test(.timeLimit(.minutes(1)))
    func aQuickKeyIntoAProtectedAppIsBlocked() async throws {
        let terminal = ActionContext(frontmostBundleID: "com.apple.Terminal")
        let rig = Rig(turns: [], settings: .quickApproving, context: terminal)
        let outcome = await rig.loop.run(task: "press return")
        #expect(outcome == .paused(.error("com.apple.Terminal is protected; Second Hand does not operate it")))
        #expect(await rig.hands.records.isEmpty)
        #expect(await rig.actor.sent.isEmpty, "a block ends the request with no model call")
        let line = try #require(await rig.audit.records.first { $0.command == "key return" })
        #expect(line.verdict == "block")
    }

    // MARK: - Only the request that runs

    @Test(.timeLimit(.minutes(1)))
    func aQuickRequestEarlierInTheSessionDoesNotApproveALaterOne() async throws {
        // The first request's words would approve a send ("Send" is in the app's name).
        #expect(RequestApprovalMatcher().approves(.send, in: RequestWords("open Send Files")))
        let shelf = Shelf()
        let rig = Rig(turns: [VM.turn(["key return"]), VM.turn(["done \"second\""])], roles: safetyAsks, settings: .quickApprovingOpen,
                      context: composer, launcher: shelf)
        #expect(await rig.loop.submitRequest("now press return in the box"))
        await rig.loop.endConversation()
        let loop = rig.loop
        let run = Task { await loop.run(task: "open Send Files") }
        #expect(await waitForConfirmation(loop) == sendInSlack, "the second request asked for no send")
        await loop.confirmPending(true)
        #expect(await run.value == .done(summary: "second", verified: nil))
        let sent = await rig.actor.sent
        try #require(sent.count == 2)
        #expect(sent[0].userText == "now press return in the box")
        // The model is told of the first request, words and all; the policy is not.
        let told = QuickRequests.finishedNote(["\"open Send Files\": Opened Send Files."])
        #expect(sent[0].notes.contains(.text(told)), "\(sent[0].notes)")
        let reviewed = try #require(await rig.role(.safety)?.sent.first?.userText)
        #expect(reviewed.contains("Earlier request (finished): open Send Files"), "and so is the safety model")
        let verdict: String? = await rig.audit.records.first { $0.command == "key return" }?.verdict
        #expect(verdict == "confirm")
    }

    @Test(.timeLimit(.minutes(1)))
    func anEarlierRequestDoesNotApproveALaterQuickOne() async throws {
        let rig = Rig(turns: [VM.turn(["done \"first\""])], roles: safetyAsks, settings: .quickApprovingOpen, context: composer)
        #expect(await rig.loop.submitRequest("press return"))
        await rig.loop.endConversation()
        let loop = rig.loop
        let run = Task { await loop.run(task: "send Clay a message saying hi") }
        #expect(await waitForConfirmation(loop) == sendInSlack, "the finished request's words approve nothing now")
        await loop.confirmPending(true)
        #expect(await run.value == .done(summary: "Pressed Return.", verified: nil))
        #expect(await rig.actor.sent.count == 1, "only the first request went to the model")
        let reviewed = try #require(await rig.role(.safety)?.sent.first?.userText)
        #expect(reviewed.contains("Earlier request (finished): send Clay a message saying hi"), "the safety model is told of it")
        let verdict: String? = await rig.audit.records.first { $0.command == "key return" }?.verdict
        #expect(verdict == "confirm")
    }
}
