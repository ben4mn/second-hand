import CoreGraphics
import Testing
import SecondHandCore
@testable import SecondHandInput

@Suite struct PointerTests {
    @Test func instantMovePostsOneTaggedMove() async {
        let rig = Rig()
        let r = await rig.run(.move(to: ActionPoint(300, 200), speed: .instant), seq: 7)
        #expect(r.outcome == .ok)
        #expect(r.seq == 7)
        #expect(rig.types() == [.mouseMoved])
        #expect(rig.events[0].location == CGPoint(x: 300, y: 200))
        #expect(rig.events.allSatisfy { $0.isTagged })
    }

    @Test func defaultSpeedComesFromConfiguration() async {
        var config = InputExecutor.Configuration.instant
        config.defaultSpeed = .smooth
        let rig = Rig(config: config)
        await rig.run(.move(to: ActionPoint(600, 0), speed: nil))
        let expected = MotionProfile().steps(from: .zero, to: CGPoint(x: 600, y: 0), speed: .smooth)
        #expect(rig.events.count == expected.count)
        #expect(rig.events.last?.location == CGPoint(x: 600, y: 0))
    }

    @Test func leftClickSequence() async {
        let rig = Rig()
        let r = await rig.run(.click(at: ActionPoint(10, 20), button: .left, count: 1))
        #expect(r.outcome == .ok)
        #expect(rig.types() == [.mouseMoved, .leftMouseDown, .leftMouseUp])
        let down = rig.events[1], up = rig.events[2]
        #expect(down.location == CGPoint(x: 10, y: 20))
        #expect(up.location == CGPoint(x: 10, y: 20))
        #expect(down.clickState == 1 && up.clickState == 1)
        #expect(down.mouseButton == 0)
    }

    @Test(arguments: [1, 2, 3, 10])
    func multiClickClickStates(count: Int) async {
        let rig = Rig()
        await rig.run(.click(at: nil, button: .left, count: count))
        let states = rig.events.map(\.clickState)
        let expected = (1...count).flatMap { [Int64($0), Int64($0)] }
        #expect(states == expected)
        #expect(rig.types() == Array(repeating: [CGEventType.leftMouseDown, .leftMouseUp], count: count).flatMap { $0 })
    }

    @Test func clickCountIsClamped() async {
        let rig = Rig()
        await rig.run(.click(at: nil, button: .left, count: 0))
        #expect(rig.events.count == 2)
        let rig2 = Rig()
        await rig2.run(.click(at: nil, button: .left, count: 50))
        #expect(rig2.events.count == 20)
    }

    @Test func rightAndMiddleButtons() async {
        let rig = Rig()
        await rig.run(.click(at: nil, button: .right, count: 1))
        await rig.run(.click(at: nil, button: .middle, count: 2))
        #expect(rig.types() == [.rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .otherMouseDown, .otherMouseUp])
        #expect(rig.events[0].mouseButton == 1)
        #expect(rig.events[2].mouseButton == 2)
        #expect(rig.events[4].clickState == 2)
    }

    @Test func clickWithoutPointUsesCurrentPointer() async {
        let rig = Rig(pointer: CGPoint(x: 42, y: 24))
        await rig.run(.click(at: nil, button: .left, count: 1))
        #expect(rig.events[0].location == CGPoint(x: 42, y: 24))
    }

    @Test func dragDownMovesUp() async {
        var config = InputExecutor.Configuration.instant
        config.dragSpeed = .instant // still glides with min steps
        let rig = Rig(config: config)
        let r = await rig.run(.drag(from: ActionPoint(100, 100), to: ActionPoint(400, 300)))
        #expect(r.outcome == .ok)
        let t = rig.types()
        #expect(t.first == .mouseMoved)
        #expect(t[1] == .leftMouseDown)
        #expect(t.last == .leftMouseUp)
        let drags = t.filter { $0 == .leftMouseDragged }
        #expect(drags.count >= MotionProfile().minSteps)
        #expect(t.count == 3 + drags.count)
        #expect(rig.events[1].location == CGPoint(x: 100, y: 100))
        #expect(rig.events.last?.location == CGPoint(x: 400, y: 300))
        #expect(rig.events[rig.events.count - 2].location == CGPoint(x: 400, y: 300))
        let held = await rig.executor.held
        #expect(held.isEmpty)
    }

    @Test func dragTimelineHoldsBeforeMoving() async {
        let rig = Rig(config: InputExecutor.Configuration())
        await rig.run(.drag(from: ActionPoint(0, 0), to: ActionPoint(600, 0)))
        let down = rig.events.first { $0.type == .leftMouseDown }!
        let firstDrag = rig.events.first { $0.type == .leftMouseDragged }!
        #expect(Double(firstDrag.time - down.time) / 1e9 >= InputExecutor.Configuration().dragHold)
        let times = rig.events.map(\.time)
        #expect(times == times.sorted())
    }

    @Test func scrollPixelsFlipsSigns() async {
        let rig = Rig()
        let r = await rig.run(.scroll(dy: 3, dx: -2, at: ActionPoint(50, 60)))
        #expect(r.outcome == .ok)
        #expect(rig.types() == [.mouseMoved, .scrollWheel, .scrollWheel, .scrollWheel])
        let wheels = rig.events.dropFirst()
        #expect(wheels.map(\.scrollPoints.y) == [-40, -40, -40])
        #expect(wheels.map(\.scrollPoints.x) == [40, 40, 0])
        #expect(wheels.allSatisfy { $0.location == CGPoint(x: 50, y: 60) })
        #expect(wheels.allSatisfy { $0.scrollIsContinuous })
    }

    @Test func scrollLines() async {
        var config = InputExecutor.Configuration.instant
        config.scrollMode = .lines
        let rig = Rig(config: config)
        await rig.run(.scroll(dy: -2, dx: 0, at: nil))
        #expect(rig.types() == [.scrollWheel, .scrollWheel])
        #expect(rig.events.map(\.scrollLines.y) == [1, 1])
        #expect(rig.events.allSatisfy { !$0.scrollIsContinuous })
    }

    @Test func scrollIsCapped() async {
        let rig = Rig()
        await rig.run(.scroll(dy: 1_000_000, dx: 0, at: nil))
        #expect(rig.events.count == InputExecutor.Configuration().maxScrollNotches)
    }

    @Test func heldModifierFlagsGoOnMouseEvents() async {
        let rig = Rig()
        await rig.run(.hold(.key(.named(.cmd))))
        await rig.run(.click(at: nil, button: .left, count: 1))
        await rig.run(.release(.key(.named(.cmd))))
        #expect(rig.types() == [.flagsChanged, .leftMouseDown, .leftMouseUp, .flagsChanged])
        #expect(rig.events[1].flags.contains(.maskCommand))
        #expect(!rig.events[3].flags.contains(.maskCommand))
    }

    @Test func holdMouseThenMoveDrags() async {
        let rig = Rig()
        await rig.run(.hold(.mouse(.left)))
        await rig.run(.move(to: ActionPoint(5, 5), speed: .instant))
        await rig.run(.release(.mouse(.left)))
        #expect(rig.types() == [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        // Holding twice is a no-op; clicking a held button is refused.
        await rig.run(.hold(.mouse(.right)))
        await rig.run(.hold(.mouse(.right)))
        let r = await rig.run(.click(at: nil, button: .right, count: 1))
        #expect(r.outcome == .failed(reason: HandsError.buttonHeld(.right).description))
        let held = await rig.executor.held
        #expect(held.isEmpty) // failure releases everything
    }

    @Test func dragWhileLeftHeldFails() async {
        let rig = Rig()
        await rig.run(.hold(.mouse(.left)))
        let r = await rig.run(.drag(from: ActionPoint(0, 0), to: ActionPoint(1, 1)))
        #expect(r.outcome == .failed(reason: HandsError.buttonHeld(.left).description))
    }

    @Test func releaseOfNothingIsOk() async {
        let rig = Rig()
        #expect(await rig.run(.release(.mouse(.left))).outcome == .ok)
        #expect(await rig.run(.release(.key(.named(.shift)))).outcome == .ok)
        #expect(await rig.run(.release(.key(.character("a")))).outcome == .ok)
        #expect(await rig.run(.release(.all)).outcome == .ok)
        #expect(rig.events.isEmpty)
    }
}

@Suite struct MappingTests {
    @Test func retinaDownscaledPicture() async {
        let g = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2)
        let m = CoordinateMapper(geometry: g, pictureSize: CGSize(width: 756, height: 491))
        let rig = Rig()
        await rig.run(.click(at: ActionPoint(378, 245), button: .left, count: 1), mapper: m)
        #expect(rig.events[1].location == CGPoint(x: 756, y: 490))
        // Far edge clamps to the last physical pixel (half a point on Retina).
        await rig.run(.move(to: ActionPoint(756, 491), speed: .instant), mapper: m)
        #expect(rig.events.last?.location == CGPoint(x: 1511.5, y: 981.5))
    }

    @Test func secondaryDisplayWithNegativeOrigin() async {
        let g = DisplayGeometry(displayID: 2, frame: CGRect(x: -1920, y: -200, width: 1920, height: 1080), scale: 1)
        let m = CoordinateMapper(geometry: g, pictureSize: CGSize(width: 1280, height: 720))
        let rig = Rig()
        await rig.run(.move(to: ActionPoint(0, 0), speed: .instant), mapper: m)
        await rig.run(.move(to: ActionPoint(640, 360), speed: .instant), mapper: m)
        await rig.run(.move(to: ActionPoint(5000, -50), speed: .instant), mapper: m)
        #expect(rig.events.map(\.location) == [CGPoint(x: -1920, y: -200), CGPoint(x: -960, y: 340), CGPoint(x: -1, y: -200)])
    }

    @Test func displayAboveMainAndNorm1000() async {
        let g = DisplayGeometry(displayID: 3, frame: CGRect(x: 1512, y: -1440, width: 2560, height: 1440), scale: 2)
        let m = CoordinateMapper(geometry: g, pictureSize: CGSize(width: 1280, height: 720), space: .norm1000)
        let rig = Rig()
        await rig.run(.drag(from: ActionPoint(500, 500), to: ActionPoint(1000, 0)), mapper: m)
        let down = rig.events.first { $0.type == .leftMouseDown }!
        let up = rig.events.last!
        #expect(down.location == CGPoint(x: 1512 + 1280, y: -720))
        #expect(up.location == CGPoint(x: 1512 + 2560 - 0.5, y: -1440))
    }

    @Test func scrollAtMapsPoint() async {
        let g = DisplayGeometry(displayID: 2, frame: CGRect(x: -1000, y: 0, width: 1000, height: 1000), scale: 1)
        let m = CoordinateMapper(geometry: g, pictureSize: CGSize(width: 500, height: 500))
        let rig = Rig()
        await rig.run(.scroll(dy: 1, dx: 0, at: ActionPoint(250, 250)), mapper: m)
        #expect(rig.events.allSatisfy { $0.location == CGPoint(x: -500, y: 500) })
    }
}

@Suite struct KeyboardTests {
    @Test func typeSendsUnicodeChunksWithoutATypingLayout() async {
        let rig = Rig(layouts: TestLayouts(chords: USKeyboardLayout(), typing: TableKeyboardLayout([:]), capsLock: false))
        let r = await rig.run(.type("hello"))
        #expect(r.outcome == .ok)
        #expect(rig.types() == [.keyDown, .keyUp])
        #expect(rig.events.map(\.unicode) == ["hello", "hello"])
        #expect(rig.events.allSatisfy { $0.isTagged })
    }

    @Test func typePressesTheLayoutsKeys() async {
        let rig = Rig()
        #expect(await rig.run(.type("hello")).outcome == .ok)
        #expect(rig.types() == Array(repeating: [CGEventType.keyDown, .keyUp], count: 5).flatMap { $0 })
        #expect(rig.events.filter { $0.type == .keyDown }.map(\.keyCode) == [4, 14, 37, 37, 31])
        #expect(rig.events.allSatisfy { $0.isTagged })
    }

    @Test func typeNewlinesAndTabsPressKeys() async {
        let rig = Rig()
        await rig.run(.type("a\nb\tc"))
        #expect(rig.events.map(\.keyCode).enumerated().filter { $0.offset % 2 == 0 }.map(\.element)[1] == 36)
        let downs = rig.events.filter { $0.type == .keyDown }
        #expect(downs.count == 5)
        #expect(downs[1].keyCode == 36)
        #expect(downs[3].keyCode == 48)
        #expect(downs[0].unicode == "a" && downs[2].unicode == "b" && downs[4].unicode == "c")
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func typeTenThousandCharacters() async {
        let text = String(repeating: "abcdefghij", count: 1000)
        let rig = Rig()
        let r = await rig.run(.type(text))
        #expect(r.outcome == .ok)
        let downs = rig.events.filter { $0.type == .keyDown }
        #expect(downs.count == 10_000, "one key each")
        #expect(downs.map(\.unicode).joined() == text)
        #expect(rig.events.count == 20_000)
        #expect(rig.events.allSatisfy { $0.isTagged })
    }

    @Test func typeEmojiAndCombining() async {
        let text = "👨‍👩‍👧‍👦 e\u{301} 🇺🇸 日本語 " + String(repeating: "🙂", count: 30)
        let rig = Rig()
        await rig.run(.type(text))
        let downs = rig.events.filter { $0.type == .keyDown }
        #expect(downs.map(\.unicode).joined() == text)
        #expect(downs.allSatisfy { $0.unicode.utf16.count <= TextChunker.maxUnitsPerEvent })
    }

    @Test func typeDeltaTypesAndStreamedTypeDoesNot() async {
        let rig = Rig()
        await rig.run(.typeDelta("ab"))
        let r = await rig.executor.execute(parsed(.type("ab"), streamed: true), mapper: plainMapper)
        #expect(r.outcome == .ok)
        #expect(rig.events.map(\.unicode) == ["a", "a", "b", "b"], "the delta typed once, as keys; the streamed line not again")
    }

    @Test func chordCmdShiftT() async {
        let rig = Rig()
        let r = await rig.run(.key([KeyChord([.cmd, .shift], .character("t"))]))
        #expect(r.outcome == .ok)
        #expect(rig.types() == [.flagsChanged, .flagsChanged, .keyDown, .keyUp, .flagsChanged, .flagsChanged])
        #expect(rig.events.map(\.keyCode) == [55, 56, 17, 17, 56, 55])
        let f = rig.events.map(\.flags)
        #expect(f[0].contains(.maskCommand) && !f[0].contains(.maskShift))
        #expect(f[2].contains([.maskCommand, .maskShift]))
        #expect(f[4].contains(.maskCommand) && !f[4].contains(.maskShift))
        #expect(!f[5].contains(.maskCommand))
        #expect(rig.events.allSatisfy { $0.isTagged })
    }

    @Test func multipleChordsAndArrowFlags() async {
        let rig = Rig()
        await rig.run(.key([KeyChord([], .named(.down)), KeyChord([.cmd], .character("a"))]))
        #expect(rig.events[0].keyCode == 125)
        #expect(rig.events[0].flags.contains([.maskNumericPad, .maskSecondaryFn]))
        #expect(rig.events.count == 6)
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func unmappableChordFails() async {
        let rig = Rig()
        let r = await rig.run(.key([KeyChord([.cmd], .character("é"))]))
        #expect(r.outcome == .failed(reason: HandsError.unmappableKey("é").description))
        #expect(rig.events.isEmpty)
        // Without modifiers it is typed instead.
        await rig.run(.key([KeyChord([], .character("é"))]))
        #expect(rig.events.map(\.unicode) == ["é", "é"])
    }

    @Test func holdAndReleaseKeys() async {
        let rig = Rig()
        await rig.run(.hold(.key(.named(.shift))))
        await rig.run(.hold(.key(.named(.shift)))) // no-op
        await rig.run(.hold(.key(.character("a"))))
        await rig.run(.hold(.key(.character("a")))) // no-op
        await rig.run(.hold(.key(.named(.left))))
        var held = await rig.executor.held
        #expect(held.modifiers == [.shift])
        #expect(held.keys == [0, 123])
        await rig.run(.key([KeyChord([.shift], .character("b"))])) // shift already held: not re-pressed
        #expect(rig.events.filter { $0.type == .flagsChanged }.count == 1)
        await rig.run(.release(.key(.character("a"))))
        await rig.run(.release(.key(.named(.left))))
        await rig.run(.release(.key(.named(.shift))))
        held = await rig.executor.held
        #expect(held.isEmpty)
        #expect(balanceProblems(rig.events).isEmpty)
        let r = await rig.run(.hold(.key(.character("ß"))))
        #expect(r.outcome == .failed(reason: HandsError.unmappableKey("ß").description))
    }

    @Test func releaseAllCommandReleasesEverything() async {
        let rig = Rig()
        await rig.run(.hold(.key(.named(.cmd))))
        await rig.run(.hold(.key(.named(.opt))))
        await rig.run(.hold(.key(.character("x"))))
        await rig.run(.hold(.mouse(.left)))
        await rig.run(.hold(.mouse(.middle)))
        await rig.run(.release(.all))
        #expect(await rig.executor.held.isEmpty)
        #expect(balanceProblems(rig.events).isEmpty)
        // The last event leaves no modifier flags.
        #expect(rig.events.last?.flags.intersection([.maskCommand, .maskAlternate]).isEmpty == true)
    }
}

@Suite struct ExecutorRoutingTests {
    @Test func nonInputCommands() async {
        let rig = Rig()
        #expect(await rig.run(.ask("?")).outcome == .needsUser)
        #expect(await rig.run(.confirm(reason: "pay", at: nil)).outcome == .needsUser)
        for c: Command in [.wait(ms: 5), .waitChange(timeoutMs: nil)] {
            guard case .failed(let r) = await rig.run(c).outcome else { Issue.record("expected failure"); continue }
            #expect(r.contains("agent loop"))
        }
        for c: Command in [.say("hi"), .done("x"), .frame(FrameID(2)), .clear, .box(ActionRect(x: 0, y: 0, width: 1, height: 1))] {
            guard case .failed(let r) = await rig.run(c).outcome else { Issue.record("expected failure"); continue }
            #expect(r.hasPrefix("unsupported"))
        }
        #expect(rig.events.isEmpty)
    }

    @Test func receiptTimings() async {
        let rig = Rig(config: InputExecutor.Configuration())
        let r = await rig.run(.click(at: ActionPoint(600, 0), button: .left, count: 2))
        #expect(r.finishedAt > r.startedAt)
        #expect(r.description == "#1 ok")
    }

    @Test func gateBlocksAndConfirms() async {
        let ctx = FakeContextProvider(ActionContext(frontmostBundleID: "com.bank", targetAXTitle: "Pay"))
        let gate: InputGate = { cmd, context in
            if context.targetAXTitle == "Pay", case .click = cmd.command { return .block(reason: "payment button") }
            if case .type = cmd.command { return .confirm(reason: "typing") }
            return .allow
        }
        let rig = Rig(gate: gate, context: ctx)
        let blocked = await rig.run(.click(at: ActionPoint(10, 10), button: .left, count: 1))
        #expect(blocked.outcome == .blocked(reason: "payment button"))
        #expect(await rig.run(.type("x")).outcome == .needsUser)
        #expect(await rig.run(.move(to: ActionPoint(3, 4), speed: .instant)).outcome == .ok)
        #expect(ctx.points == [CGPoint(x: 10, y: 10), nil, CGPoint(x: 3, y: 4)])
        #expect(rig.types() == [.mouseMoved])
    }

    @Test func gateWithoutProviderGetsEmptyContext() async {
        let rig = Rig(gate: { _, ctx in ctx == ActionContext() ? .allow : .block(reason: "x") })
        #expect(await rig.run(.click(at: nil, button: .left, count: 1)).outcome == .ok)
    }

    @Test func postFailureFailsAndReleases() async {
        let rig = Rig()
        rig.sink.failNextPosts(0)
        await rig.run(.hold(.key(.named(.shift))))
        // Fail the mouse up of a click: the button must still be released afterwards.
        rig.sink.onPost { s in if s.type == .leftMouseDown { rig.sink.failNextPosts(1) } }
        let r = await rig.run(.click(at: nil, button: .left, count: 1))
        #expect(r.outcome == .failed(reason: HandsError.postFailed.description))
        #expect(await rig.executor.held.isEmpty)
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func liveFailsLoudlyWithoutPermissions() async {
        do {
            _ = try await InputExecutor.live(permissions: StaticHandsPermissions(accessibility: false, inputMonitoring: true))
            Issue.record("expected throw")
        } catch {
            #expect(error == .accessibilityNotGranted)
        }
        do {
            _ = try await InputExecutor.live(permissions: StaticHandsPermissions(accessibility: true, inputMonitoring: false))
            Issue.record("expected throw")
        } catch {
            #expect(error == .inputMonitoringNotGranted)
        }
    }

    @Test func errorDescriptionsAreClear() {
        #expect(HandsError.accessibilityNotGranted.description.contains("Accessibility"))
        #expect(HandsError.inputMonitoringNotGranted.description.contains("Input Monitoring"))
        for e: HandsError in [.eventTapUnavailable, .eventCreationFailed, .postFailed, .unmappableKey("x"), .buttonHeld(.left)] {
            #expect(!e.description.isEmpty)
        }
        let p = SystemHandsPermissions()
        _ = p.accessibilityGranted
        _ = p.inputMonitoringGranted
    }

    @Test func shutdownReleasesAndFinishesStream() async {
        let rig = Rig()
        await rig.run(.hold(.mouse(.left)))
        await rig.executor.shutdown()
        #expect(await rig.executor.held.isEmpty)
        var it = rig.executor.userInterrupts.makeAsyncIterator()
        #expect(await it.next() == nil)
    }
}
