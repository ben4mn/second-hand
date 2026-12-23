import CoreGraphics
import Foundation
import Testing
import SecondHandCore
@testable import SecondHandInput

/// The arbiter's record of the person around a prompt: what counts as an action, which
/// action answered, and whether the person used the Mac.
@Suite struct PromptArbitrationTests {
    private let t0 = MonotonicInstant(nanoseconds: 1_000_000_000_000)
    private func at(_ ms: Int) -> MonotonicInstant { MonotonicInstant(nanoseconds: UInt64(Int64(t0.nanoseconds) + Int64(ms) * 1_000_000)) }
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
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true) == .clean, "one action: it gave the answer")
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
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true) == .acted)
        #expect(!a.beginCommand(), "the approved command may not begin")
        #expect(a.isInWindow, "the window stays open until the agent re-plans")
    }

    @Test func aQuestionsEarlierInputDoesNotCount() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        for ms in [100, 150, 200] { a.observe(event(.keyDown, ms, key: 3)) }
        #expect(a.answered(at: at(300), inApp: true, countsBefore: false) == .clean)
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

    @Test func theAnsweringKeysUpStartsNothing() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.keyDown, 290, key: 36)) // Return presses Allow
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true) == .clean)
        a.observe(event(.keyDown, 800, key: 36, repeats: true))
        a.observe(event(.keyUp, 950, key: 36))
        #expect(a.windowActed == false, "its repeats and its up are the gesture's")
        #expect(a.gate(at: at(951)) == .ok, "its up starts no keyboard quiet period")
        #expect(a.beginCommand())
    }

    /// Review 3, item 2: once the answer is judged (after the tap sync) the gesture is fixed.
    @Test func aPressDeliveredAfterTheAnswerIsNeverTheGesture() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true) == .clean, "no gesture: an Accessibility press")
        a.observe(event(.mouseDown, 250, p: CGPoint(x: 1, y: 1))) // stamped before the answer, delivered after it
        #expect(a.windowActed == true, "it is not made the gesture; it counts")
    }

    @Test func withoutAGestureEveryActionDuringThePromptCounts() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 100, p: CGPoint(x: 1, y: 1))) // a click elsewhere, then nothing
        a.observe(event(.mouseUp, 150, p: CGPoint(x: 1, y: 1)))
        #expect(a.answered(at: at(3000), inApp: true, countsBefore: true) == .acted,
                "a press seconds before the answer did not give it (an Accessibility press did)")
    }

    @Test func anUnsyncedAnswerInTheAppCountsAsActing() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 200))
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true, synced: false) == .acted)
    }

    @Test func afterTheCommandBeganALatePressBeforeTheAnswerIsATakeover() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 200))
        a.observe(event(.mouseUp, 260))
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true) == .clean)
        #expect(a.beginCommand())
        let (_, again) = a.observe(event(.mouseUp, 270)) // the gesture's own up, late: nothing
        #expect(again == nil && !a.isLatched)
        let (_, late) = a.observe(event(.keyDown, 150, key: 0)) // stamped during the prompt, delivered now
        #expect(late != nil && a.isLatched, "latched and reported: the run pauses")
    }

    // MARK: Review 3, item 1: a double-click over two prompts

    @Test func anAnswerRightAfterThePreviousOneIsRefusedAndThePromptStaysOpen() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 100))
        a.observe(event(.mouseUp, 160))
        #expect(a.answered(at: at(170), inApp: true, countsBefore: true) == .clean)
        #expect(a.beginPrompt(at: at(200)), "the window was clean")
        a.observe(event(.mouseDown, 250)) // the double-click's second click lands on the new prompt
        a.observe(event(.mouseUp, 300))
        #expect(a.answered(at: at(310), inApp: true, countsBefore: true) == .tooSoon)
        #expect(a.windowActed == nil && a.isEngaged, "nothing changed: the prompt is still open")
        a.observe(event(.mouseDown, 2000)) // a deliberate click later
        a.observe(event(.mouseUp, 2080))
        #expect(a.answered(at: at(2090), inApp: true, countsBefore: true) == .clean, "the refused click is excused, not counted")
    }

    @Test func aNewPromptIsRefusedWhileTheLastAnswersWindowHasActions() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDown, 100))
        #expect(a.answered(at: at(170), inApp: true, countsBefore: true) == .clean)
        a.observe(event(.mouseDown, 250, p: CGPoint(x: 1, y: 1))) // the second click of a double-click
        #expect(!a.beginPrompt(at: at(400)), "the person acted in the window: no new prompt")
        #expect(a.windowActed == true, "the window is kept, so the agent re-plans")
    }

    // MARK: Review 3, item 6: input around a question

    @Test func aDropAfterAQuestionsAnswerCounts() {
        let a = InputArbiter()
        a.observe(event(.mouseDown, -50, p: CGPoint(x: 1, y: 1))) // a drag starts before the prompt
        a.beginPrompt(at: at(0))
        a.observe(event(.mouseDragged, 100, p: CGPoint(x: 50, y: 50)))
        #expect(a.answered(at: at(300), inApp: true, countsBefore: false) == .clean, "a question's earlier input does not count")
        a.observe(event(.mouseDragged, 400, p: CGPoint(x: 90, y: 90)))
        #expect(a.windowActed == false, "movement is not acting")
        a.observe(event(.mouseUp, 500, p: CGPoint(x: 90, y: 90)))
        #expect(a.windowActed == true, "the drop after the answer is an action")
    }

    @Test func repeatsOfAKeyHeldFromBeforeThePromptCount() {
        let a = InputArbiter()
        a.observe(event(.keyDown, -500, key: 0)) // held since before the prompt
        a.beginPrompt(at: at(0))
        a.observe(event(.keyDown, 40, key: 0, repeats: true))
        a.observe(event(.mouseDown, 200))
        #expect(a.answered(at: at(300), inApp: true, countsBefore: true) == .acted, "it kept typing during the prompt")
        let b = InputArbiter()
        b.observe(event(.keyDown, -500, key: 0))
        b.beginPrompt(at: at(0))
        b.observe(event(.keyDown, 40, key: 0, repeats: true))
        #expect(b.answered(at: at(300), inApp: true, countsBefore: false) == .clean, "for a question, not before the answer")
        b.observe(event(.keyDown, 340, key: 0, repeats: true))
        #expect(b.windowActed == true, "but after it")
    }

    @Test func elsewhereTheUpsAndRepeatsOfWhatWasHeldAtTheAnswerBelongToIt() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        a.observe(event(.flagsChanged, 80, flags: .maskShift))
        a.observe(event(.keyDown, 100, key: 16, flags: .maskShift)) // Y at the terminal
        a.observe(event(.keyDown, 250, key: 36)) // Return
        a.answered(at: at(260), inApp: false, countsBefore: false)
        let (_, rep) = a.observe(event(.keyDown, 700, key: 36, repeats: true))
        let (_, up) = a.observe(event(.keyUp, 720, key: 36))
        let (_, shiftUp) = a.observe(event(.flagsChanged, 730))
        #expect(rep == nil && up == nil && shiftUp == nil && !a.isLatched)
        let (_, after) = a.observe(event(.keyDown, 900, key: 0))
        #expect(after != nil && a.isLatched, "a new key after the answer is a takeover")
    }

    @Test func tapSyncMarkersAreOursAndNoted() {
        let a = InputArbiter()
        a.beginPrompt(at: at(0))
        let marker = EventTag.marker(7)
        #expect(marker != EventTag.value && EventTag.isMarker(marker) && !EventTag.isMarker(EventTag.value) && !EventTag.isMarker(0))
        let (cls, emitted) = a.observe(TapEvent(kind: .mouseMoved, location: CGPoint(x: 300, y: 300), userData: marker, at: at(10)))
        #expect(cls == .ours && emitted == nil && !a.isLatched)
        #expect(a.lastMarkerSeen == marker)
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
        let fromTicksOffset: Int64? = fromTicks.map { Int64(bitPattern: $0.nanoseconds &- ns) }
        #expect(fromTicksOffset.map { abs($0) < 100 } == true)
        // Intel: one unit.
        #expect(EventStamp.monotonic(ns, now: now, timebase: (1, 1)) == MonotonicInstant(nanoseconds: ns))
        // Not stamped, or far from now: the caller uses the callback time.
        #expect(EventStamp.monotonic(0, now: now) == nil)
        #expect(EventStamp.monotonic(now.nanoseconds + 50_000_000, now: now, timebase: (1, 1)) == nil, "not from the future")
        #expect(EventStamp.monotonic(now.nanoseconds - 60_000_000_000, now: now, timebase: (1, 1)) == nil, "not a minute old")
    }

    /// Review 3, item 8: in the first seconds after startup both readings fit on Apple
    /// Silicon; ticks read as nanoseconds would make the event look early. Use the callback time.
    @Test func nearStartupAStampThatFitsBothUnitsIsNotGuessed() {
        let appleSilicon: (UInt32, UInt32) = (125, 3)
        let now = MonotonicInstant(nanoseconds: 4_000_000_000) // 4 s after startup
        let ticks = UInt64(Double(now.nanoseconds - 5_000_000) * 3 / 125) // 5 ms ago, in ticks
        #expect(EventStamp.monotonic(ticks, now: now, timebase: appleSilicon) == nil, "both readings are plausible")
        #expect(EventStamp.monotonic(now.nanoseconds - 5_000_000, now: now, timebase: (1, 1)) == MonotonicInstant(nanoseconds: now.nanoseconds - 5_000_000),
                "ticks are nanoseconds: nothing to guess")
        let later = MonotonicInstant(nanoseconds: 60_000_000_000) // a minute up: one reading fits
        let laterTicks = UInt64(Double(later.nanoseconds - 5_000_000) * 3 / 125)
        let laterNs: UInt64 = later.nanoseconds - 5_000_000
        let laterOffset: Int64? = EventStamp.monotonic(laterTicks, now: later, timebase: appleSilicon).map { Int64(bitPattern: $0.nanoseconds &- laterNs) }
        #expect(laterOffset.map { abs($0) < 100 } == true)
    }

    @Test func thisMachinesTimebaseIsKnown() {
        let tb = EventStamp.machTimebase
        #expect(tb.numer > 0 && tb.denom > 0)
    }
}
