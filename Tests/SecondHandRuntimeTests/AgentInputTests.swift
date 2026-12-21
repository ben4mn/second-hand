import AppKit
import CoreGraphics
import Foundation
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
