import CoreGraphics
import Testing
@testable import SecondHandCore

@Suite struct FrameIDTests {
    @Test func generatorIsMonotonic() {
        let gen = FrameIDGenerator()
        let a = gen.next(), b = gen.next()
        #expect(a < b)
        #expect(a.next == b)
        #expect(a.description == "f1")
    }
}

@Suite struct DisplayGeometryTests {
    let display = DisplayGeometry(displayID: 1, frame: CGRect(x: 100, y: 0, width: 1440, height: 900), scale: 2)

    @Test func imageToScreenRoundTrip() {
        let size = CGSize(width: 720, height: 450)
        let screen = display.screenPoint(fromImagePoint: CGPoint(x: 360, y: 225), imageSize: size)
        #expect(screen == CGPoint(x: 820, y: 450))
        #expect(display.imagePoint(fromScreenPoint: screen, imageSize: size) == CGPoint(x: 360, y: 225))
        #expect(display.contains(screenPoint: screen))
    }
}

@Suite struct ClockTests {
    @Test func manualClockAdvances() {
        let clock = ManualTimeSource()
        let t0 = clock.now()
        clock.advance(seconds: 0.25)
        #expect(clock.now().seconds(since: t0) == 0.25)
    }

    @Test func systemClockDoesNotGoBackwards() {
        let a = MonotonicInstant.now(), b = MonotonicInstant.now()
        #expect(a <= b)
    }
}
