import AppKit
import CoreGraphics
import Foundation
import SecondHandAgent
import Testing
@testable import SecondHandRuntime

// The agent must never operate, focus or type into the app's own windows. These
// tests use the same stamp Hands put on every event they post.

private func key(_ code: CGKeyCode = 36, down: Bool = true, ours: Bool) throws -> CGEvent {
    let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
    if ours { SyntheticInput.stamp(e) }
    return e
}

private func mouse(_ type: CGEventType, at p: CGPoint = CGPoint(x: 40, y: 40), ours: Bool) throws -> CGEvent {
    let e = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left))
    if ours { SyntheticInput.stamp(e) }
    return e
}

@Test func theAgentsOwnEventsNeverAnswerAPrompt() throws {
    let user = try key(ours: false)
    #expect(!SyntheticInput.isOurs(user))
    #expect(SyntheticInput.mayAnswerPrompt(triggeredBy: user))
    #expect(!SyntheticInput.mayAnswerPrompt(triggeredBy: try key(ours: true)), "the agent's Return can never approve its action")
    #expect(!SyntheticInput.mayAnswerPrompt(triggeredBy: try mouse(.leftMouseUp, ours: true)), "nor its click")
    #expect(SyntheticInput.mayAnswerPrompt(triggeredBy: nil), "no event (an accessibility action) is the user")
}

@Test func everyKindOfAgentEventIsRefusedAndTheUsersAreNot() throws {
    let scrollUser = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0))
    let scrollOurs = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0))
    SyntheticInput.stamp(scrollOurs)
    let user: [CGEvent] = [try key(ours: false), try key(down: false, ours: false), try mouse(.leftMouseDown, ours: false),
                           try mouse(.mouseMoved, ours: false), try mouse(.leftMouseDragged, ours: false), scrollUser]
    let ours: [CGEvent] = [try key(ours: true), try key(down: false, ours: true), try mouse(.leftMouseDown, ours: true),
                           try mouse(.leftMouseUp, ours: true), try mouse(.mouseMoved, ours: true),
                           try mouse(.leftMouseDragged, ours: true), scrollOurs]
    for e in user { #expect(!SyntheticInput.refuses(e), "\(e.type.rawValue) from the user goes through") }
    for e in ours { #expect(SyntheticInput.refuses(e), "\(e.type.rawValue) from the agent is refused") }
    #expect(!SyntheticInput.refuses(nil), "an event with no CGEvent (app-defined) is not input")
}

/// The app reads the stamp from `NSEvent.cgEvent` in its event monitor and panels.
@Test func theStampSurvivesTheRoundTripThroughNSEvent() throws {
    for original in [try key(ours: true), try mouse(.leftMouseDown, ours: true), try mouse(.mouseMoved, ours: true)] {
        let ns = try #require(NSEvent(cgEvent: original))
        let back = try #require(ns.cgEvent)
        #expect(SyntheticInput.isOurs(back), "type \(original.type.rawValue)")
        #expect(SyntheticInput.refuses(back))
    }
    let plain = try #require(NSEvent(cgEvent: try key(ours: false))?.cgEvent)
    #expect(!SyntheticInput.isOurs(plain))
}

// MARK: - The pill lets the agent's clicks through

@Test func thePillTakesTheMouseOnlyForTheUsersOwnPointer() {
    var gate = PillMouseGate()
    #expect(gate.acceptsMouse, "hidden: nothing to protect")
    gate.modeChanged(.preparing)
    #expect(!gate.acceptsMouse, "the agent may post input: clicks go to what is under the pill")
    gate.pointerMoved(inside: true, isOurs: true)
    #expect(!gate.acceptsMouse, "the agent's pointer over the pill changes nothing")
    gate.pointerMoved(inside: true, isOurs: false)
    #expect(gate.acceptsMouse, "the user's own pointer over the pill: it is a control again")
    gate.pointerMoved(inside: true, isOurs: true)
    #expect(!gate.acceptsMouse, "a move by the agent (it moves the same cursor) turns it off")
    gate.pointerMoved(inside: true, isOurs: false)
    gate.pointerMoved(inside: false, isOurs: false)
    #expect(!gate.acceptsMouse, "the pointer left the pill")

    gate.modeChanged(.running)
    #expect(!gate.acceptsMouse)
    for mode: HUDState.Mode in [.waiting(.confirm("ok?")), .waiting(.question("which?")), .paused(.requested),
                                 .finished(.stopped), .hidden] {
        gate.modeChanged(mode)
        #expect(gate.acceptsMouse, "the agent posts nothing while \(mode) shows")
    }

    // Back to running after the user clicked Allow on the pill: their pointer is still
    // there, but the agent acts next, so it takes a fresh move by the user.
    gate.modeChanged(.waiting(.confirm("ok?")))
    gate.pointerMoved(inside: true, isOurs: false)
    gate.modeChanged(.running)
    #expect(!gate.acceptsMouse)
}

// MARK: - Allow waits half a second

@Test func allowWaitsAfterAPromptAppearsAndAfterEveryAnswer() {
    let t0 = Date(timeIntervalSince1970: 500)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    func request(_ id: PromptID, _ text: String) -> SessionEvent { .promptRequest(PromptRequest(id: id, prompt: .confirm(text))) }
    var gate = ConfirmationGate()
    #expect(!gate.mayAllow(now: t0), "no prompt yet")
    #expect(ConfirmationGate.armDelay == 0.5)

    let first = PromptID()
    gate.observe(request(first, "Send the email to Pat?"), now: at(0))
    #expect(!gate.mayAllow(now: at(0.49)), "a double-click cannot approve what just appeared")
    #expect(gate.mayAllow(now: at(0.5)))
    #expect(gate.mayAllow(first, now: at(0.5)))
    #expect(gate.armsAt == at(0.5))
    // The loop's state change and the id-less prompt event for it change nothing.
    gate.observe(.state(.waitingForUser(.confirmation("Send the email to Pat?"))), now: at(0.3))
    gate.observe(.prompt(.confirm("Send the email to Pat?")), now: at(0.3))
    gate.observe(request(first, "Send the email to Pat?"), now: at(0.4))
    #expect(gate.mayAllow(now: at(0.5)), "the same request seen again keeps the clock")

    let second = PromptID()
    gate.observe(request(second, "Delete 40 files?"), now: at(0.6))
    #expect(!gate.mayAllow(now: at(1.0)), "a new prompt restarts the wait")
    #expect(gate.mayAllow(second, now: at(1.1)))
    #expect(!gate.mayAllow(first, now: at(1.1)), "Allow for the prompt it replaced never works")

    gate.noteAnswered()
    #expect(!gate.mayAllow(now: at(5)), "after an answer, nothing until the next prompt")
    #expect(gate.armsAt == nil)
    gate.observe(.state(.acting), now: at(5))
    #expect(!gate.mayAllow(now: at(6)))
    let third = PromptID()
    gate.observe(request(third, "Delete 40 files?"), now: at(6))
    #expect(!gate.mayAllow(now: at(6.2)), "the same text asked again is a new prompt")
    #expect(gate.mayAllow(third, now: at(6.5)))

    gate.observe(.promptRequest(PromptRequest(id: PromptID(), prompt: .question("Which file?"))), now: at(7))
    #expect(!gate.mayAllow(now: at(9)), "a question leaves nothing to allow")
}
