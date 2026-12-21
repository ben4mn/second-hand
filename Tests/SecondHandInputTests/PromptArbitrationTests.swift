import CoreGraphics
import Foundation
import Testing
import SecondHandCore
@testable import SecondHandInput

/// The arbiter's record of the person around a prompt: what counts as an action, which
/// action answered, and whether the person used the Mac.
@Suite struct PromptArbitrationTests {
    private let t0 = MonotonicInstant(nanoseconds: 1_000_000_000_000)
    private func at(_ ms: Int) -> MonotonicInstant { MonotonicInstant(nanoseconds: t0.nanoseconds &+ UInt64(ms) * 1_000_000) }
    private func event(_ kind: TapEvent.Kind, _ ms: Int, key: Int64 = 0, button: Int64 = 0, flags: CGEventFlags = [], repeats: Bool = false,
                       p: CGPoint = CGPoint(x: 700, y: 40)) -> TapEvent {
        TapEvent(kind: kind, location: p, keyCode: key, button: button, flagsRaw: flags.rawValue, isAutorepeat: repeats, at: at(ms))
    }

    @Test func onlyDownsModifierDownsAndScrollsAreActions() {
        let a = InputArbiter()
        a.observe(event(.mouseUp, 1))
        a.observe(event(.keyUp, 2, key: 3))
        a.observe(event(.mouseMoved, 3))
        a.observe(event(.keyDown, 4, key: 3, repeats: true))
        #expect(a.lastActionInputAt == nil, "ups, movement and key repeats are not actions")
        a.observe(event(.flagsChanged, 5, flags: .maskShift))
        #expect(a.lastActionInputAt == at(5), "a modifier going down is")
        a.observe(event(.flagsChanged, 6))
        #expect(a.lastActionInputAt == at(5), "and going up is not")
        a.observe(event(.scroll, 7))
        #expect(a.lastActionInputAt == at(7))
    }

    @Test func theAnsweringClickIsExcusedAndStartsNoQuietPeriod() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseMoved, 100))
        a.observe(event(.mouseDown, 200))
        a.observe(event(.mouseUp, 280))
        #expect(!a.answered(at: at(300), inApp: true, countsBefore: true), "one action: it gave the answer")
        #expect(a.windowActed == false)
        #expect(a.gate(at: at(301)) == .ok, "no click quiet period after Allow")
        #expect(a.beginCommand())
        #expect(!a.isInWindow)
    }

    @Test func anotherActionDuringThePromptMeansThePersonActed() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.keyDown, 100, key: 0)) // typing elsewhere
        a.observe(event(.mouseDown, 200))       // then Allow
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true))
        #expect(!a.beginCommand(), "the approved command may not begin")
        #expect(a.isInWindow, "the window stays open until the agent re-plans")
    }

    @Test func aQuestionsEarlierInputDoesNotCount() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        for ms in [100, 150, 200] { a.observe(event(.keyDown, ms, key: 3)) }
        #expect(!a.answered(at: at(300), inApp: true, countsBefore: false))
        a.observe(event(.mouseDown, 400))
        #expect(a.windowActed == true, "an action after the answer counts")
    }

    @Test func anActionAfterTheAnswerIsReportedWithoutLatching() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 200))
        a.observe(event(.mouseUp, 250))
        a.answered(at: at(300), inApp: true, countsBefore: true)
        a.observe(event(.mouseMoved, 350))
        #expect(a.windowActed == false, "moving the pointer is not acting")
        let (_, emitted) = a.observe(event(.mouseDown, 400, p: CGPoint(x: 1, y: 1)))
        #expect(emitted != nil && !a.isLatched, "reported, not a takeover")
        let (_, again) = a.observe(event(.mouseUp, 700, p: CGPoint(x: 1, y: 1)))
        #expect(again == nil, "its up is not another report")
        #expect(!a.beginCommand())
    }

    @Test func theAnsweringKeysLateDownIsTheGestureAndItsLateUpStartsNothing() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.answered(at: at(300), inApp: true, countsBefore: true) // Return fired the button before its event arrived
        a.observe(event(.keyDown, 290, key: 36))
        #expect(a.windowActed == false, "the one action before the answer is the answering act")
        a.observe(event(.keyUp, 950, key: 36))
        #expect(a.gate(at: at(951)) == .ok, "its up starts no keyboard quiet period")
        #expect(a.beginCommand())
    }

    @Test func aLateActionThatIsNotTheGestureMeansThePersonActed() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 200))
        a.answered(at: at(300), inApp: true, countsBefore: true)
        a.observe(event(.keyDown, 100, key: 0)) // delivered late, stamped during the prompt
        #expect(a.windowActed == true, "the safe direction")
    }

    @Test func elsewhereEverythingUpToTheAnswerIsNotCountedAndLaterInputIsATakeover() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.keyDown, 100, key: 16)) // y at the terminal
        #expect(a.isLatched)
        a.answered(at: at(300), inApp: false, countsBefore: false)
        #expect(!a.isLatched && !a.isInWindow)
        let (_, early) = a.observe(event(.keyDown, 50, key: 17)) // typed earlier, delivered late
        #expect(early == nil && !a.isLatched, "not counted though it is not the answering key")
        let (_, late) = a.observe(event(.keyDown, 250, key: 36)) // Return, delivered late
        #expect(late == nil && !a.isLatched)
        let (_, after) = a.observe(event(.mouseDown, 400))
        #expect(after != nil && a.isLatched, "after the answer it is a takeover")
    }

    @Test func closingThePromptForgetsTheWindow() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.keyDown, 100, key: 0))
        a.observe(event(.mouseDown, 200))
        a.answered(at: at(300), inApp: true, countsBefore: true)
        a.closePrompt()
        #expect(a.windowActed == nil && !a.isEngaged)
        #expect(a.beginCommand(), "a later run's first command begins")
    }

    @Test func doubleEscapeStillStopsInTheWindow() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.answered(at: at(10), inApp: true, countsBefore: true)
        a.observe(event(.keyDown, 100, key: 53))
        let (_, second) = a.observe(event(.keyDown, 200, key: 53))
        #expect(second?.kind == .doubleEscape)
    }

    // MARK: Event stamps

    @Test func stampsAreReadInWhicheverUnitLandsNearNow() {
        let now = MonotonicInstant(nanoseconds: 12_262_158_572_833)
        let appleSilicon: (UInt32, UInt32) = (125, 3)
        // 5 ms ago, as nanoseconds and as mach ticks.
        let ns = now.nanoseconds - 5_000_000
        #expect(EventStamp.monotonic(ns, now: now, timebase: appleSilicon) == MonotonicInstant(nanoseconds: ns))
        let ticks = UInt64(Double(ns) * 3 / 125)
        let fromTicks = EventStamp.monotonic(ticks, now: now, timebase: appleSilicon)
        #expect(fromTicks.map { Int64(bitPattern: $0.nanoseconds &- ns) }.map { abs($0) < 100 } == true)
        // Intel: one unit.
        #expect(EventStamp.monotonic(ns, now: now, timebase: (1, 1)) == MonotonicInstant(nanoseconds: ns))
        // Not stamped, or far from now: the caller uses the callback time.
        #expect(EventStamp.monotonic(0, now: now) == nil)
        #expect(EventStamp.monotonic(now.nanoseconds + 50_000_000, now: now, timebase: (1, 1)) == nil, "not from the future")
        #expect(EventStamp.monotonic(now.nanoseconds - 60_000_000_000, now: now, timebase: (1, 1)) == nil, "not a minute old")
    }

    @Test func thisMachinesTimebaseIsKnown() {
        let tb = EventStamp.machTimebase
        #expect(tb.numer > 0 && tb.denom > 0)
    }
}
