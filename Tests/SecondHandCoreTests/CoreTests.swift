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

@Suite struct CoordinateMapperTests {
    // Second display to the left of the main one, Retina, 1512x982 points.
    let geometry = DisplayGeometry(displayID: 2, frame: CGRect(x: -1512, y: 0, width: 1512, height: 982), scale: 2)

    @Test func pixelsOfDownscaledPicture() {
        // Captured at 3024x1964, sent to the model at 1512x982.
        let m = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 1512, height: 982))
        #expect(m.screenPoint(ActionPoint(0, 0)) == CGPoint(x: -1512, y: 0))
        #expect(m.screenPoint(ActionPoint(756, 491)) == CGPoint(x: -756, y: 491))
        let half = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 756, height: 491))
        #expect(half.screenPoint(ActionPoint(378, 100)) == CGPoint(x: -756, y: 200))
        #expect(half.screenLength(10) == 20)
        #expect(half.screenRect(ActionRect(x: 0, y: 0, width: 378, height: 10)) == CGRect(x: -1512, y: 0, width: 756, height: 20))
    }

    @Test func norm1000IgnoresPictureSize() {
        let a = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 800, height: 520), space: .norm1000)
        let b = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 3024, height: 1964), space: .norm1000)
        for pt in [ActionPoint(0, 0), ActionPoint(500, 500), ActionPoint(250, 900)] {
            #expect(a.screenPoint(pt) == b.screenPoint(pt))
        }
        #expect(a.screenPoint(ActionPoint(500, 500)) == CGPoint(x: -756, y: 491))
        #expect(a.coordinateExtent == CGSize(width: 1000, height: 1000))
    }

    @Test func clampsToDisplay() {
        let m = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 1000, height: 1000), space: .norm1000)
        let far = m.screenPoint(ActionPoint(1000, 1000))
        #expect(far == CGPoint(x: -0.5, y: 981.5)) // last physical pixel
        #expect(m.screenPoint(ActionPoint(-50, 2000)) == CGPoint(x: -1512, y: 981.5))
        #expect(m.unclampedScreenPoint(ActionPoint(-50, 0)).x < -1512)
        #expect(!m.contains(ActionPoint(-1, 0)))
        #expect(m.contains(ActionPoint(1000, 1000)))
    }

    @Test func inverseRoundTrip() {
        let m = CoordinateMapper(geometry: geometry, pictureSize: CGSize(width: 1512, height: 982))
        for pt in [ActionPoint(0, 0), ActionPoint(123, 456), ActionPoint(1511, 981)] {
            #expect(m.actionPoint(fromScreen: m.screenPoint(pt)) == pt)
        }
    }
}

@Suite struct CommandTests {
    @Test func categoriesAndAnchors() {
        #expect(Command.click(at: ActionPoint(1, 2), button: .left, count: 1).category == .pointer)
        #expect(Command.typeDelta("x").category == .keyboard)
        #expect(Command.hold(.mouse(.left)).category == .pointer)
        #expect(Command.release(.all).category == .pointer)
        #expect(Command.waitChange(timeoutMs: nil).category == .timing)
        #expect(Command.circle(center: ActionPoint(1, 1), radius: 2).category == .overlay)
        #expect(Command.frame(FrameID(1)).category == .binding)
        #expect(Command.openApp("Calculator").category == .app && !Command.openApp("Calculator").isInput && Command.openApp("x").keyword == "open-app")
        #expect(Command.drag(from: ActionPoint(3, 4), to: ActionPoint(5, 6)).anchor == ActionPoint(3, 4))
        #expect(Command.type("x").anchor == nil)
        #expect(Command.typeDelta("x").keyword == "type")
    }
}
