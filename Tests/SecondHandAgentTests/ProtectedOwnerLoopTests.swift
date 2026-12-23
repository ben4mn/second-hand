import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import SecondHandSafety
import Testing
@testable import SecondHandAgent

// M2: a protected app is refused by who owns what the input reaches, through the loop.

private let terminal = "com.apple.Terminal"
private let refused = ReceiptOutcome.blocked(reason: "\(terminal) is protected; Second Hand does not operate it")

/// Finder in front; a terminal window is topmost at (100, 100) only; elsewhere the editor is.
private func terminalAt100(_ p: CGPoint?) -> ActionContext? {
    guard let p else { return nil }
    let onTerminal = hypot(p.x - 100, p.y - 100) < 1
    return ActionContext(frontmostBundleID: "com.apple.finder", pointerOwnerBundleIDs: onTerminal ? [terminal] : ["com.apple.TextEdit", terminal],
                         pointerTargetBundleIDs: [onTerminal ? terminal : "com.apple.TextEdit"])
}

@Suite(.serialized)
struct ProtectedOwnerLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func aClickOnAVisibleTerminalWindowIsRefused() async throws {
        let rig = Rig(turns: [VM.turn(["click 100,100", "click 300,300"]), VM.turn(["done \"ok\""])], contextAt: terminalAt100)
        #expect(await rig.loop.run(task: "go") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty, "refused, and the rest of the turn dropped")
        let second = try #require(await rig.actor.sent.dropFirst().first)
        #expect(second.receipts.first?.outcome == refused)
        #expect(await rig.audit.records.first { $0.command == "click 100,100" }?.bundleID == terminal, "L4: the audit names the owner")
    }

    @Test(.timeLimit(.minutes(1)))
    func aClickOnAWindowAboveATerminalRuns() async {
        let rig = Rig(turns: [VM.turn(["click 300,300", "done"]), VM.turn(["done"])], contextAt: terminalAt100)
        #expect(await rig.loop.run(task: "go") == .done(summary: "", verified: nil))
        #expect(await rig.hands.records.count == 1)
        #expect(await rig.audit.records.first { $0.command == "click 300,300" }?.bundleID == "com.apple.TextEdit")
    }

    @Test(.timeLimit(.minutes(1)))
    func aDragThatEndsOnATerminalIsRefused() async {
        let rig = Rig(turns: [VM.turn(["drag 300,300 -> 100,100"]), VM.turn(["done \"ok\""])], contextAt: terminalAt100)
        #expect(await rig.loop.run(task: "go") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func typingWithTheFocusInATerminalIsRefused() async {
        let rig = Rig(turns: [VM.turn(["type \"ls\""]), VM.turn(["done \"ok\""])],
                      contextAt: { p in p == nil ? ActionContext(frontmostBundleID: "com.apple.finder", keyboardTargetBundleID: terminal) : nil })
        #expect(await rig.loop.run(task: "go") == .done(summary: "ok", verified: nil))
        #expect(await rig.hands.records.isEmpty)
    }
}
