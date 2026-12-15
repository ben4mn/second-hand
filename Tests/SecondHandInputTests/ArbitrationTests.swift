import CoreGraphics
import Foundation
import Testing
import SecondHandCore
@testable import SecondHandInput

/// Collects emitted interrupts.
final class InterruptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [UserInterrupt] = []
    var all: [UserInterrupt] { lock.withLock { items } }
    var kinds: [UserInterrupt.Kind] { all.map(\.kind) }
    func add(_ i: UserInterrupt) { lock.withLock { items.append(i) } }
}

@Suite struct ArbiterTests {
    let clock = VirtualClock()

    func arbiter(_ config: ArbiterConfiguration = ArbiterConfiguration()) -> (InputArbiter, InterruptLog) {
        let a = InputArbiter(configuration: config)
        let log = InterruptLog()
        a.setHandler { log.add($0) }
        return (a, log)
    }

    func ev(_ kind: TapEvent.Kind, _ p: CGPoint = CGPoint(x: 500, y: 500), key: Int64 = 0, flags: CGEventFlags = [],
            autorepeat: Bool = false, tagged: Bool = false) -> TapEvent {
        TapEvent(kind: kind, location: p, keyCode: key, flagsRaw: flags.rawValue, isAutorepeat: autorepeat,
                 userData: tagged ? EventTag.value : 0, at: clock.now())
    }

    @Test func taggedEventsNeverInterrupt() {
        let (a, log) = arbiter()
        a.engage()
        for kind: TapEvent.Kind in [.mouseMoved, .mouseDragged, .mouseDown, .mouseUp, .scroll, .keyDown, .keyUp, .flagsChanged, .other] {
            #expect(a.observe(ev(kind, CGPoint(x: 9999, y: 9999), key: 53, tagged: true)).0 == .ours)
        }
        // Even two tagged Escapes in a row are ours.
        #expect(log.all.isEmpty)
        #expect(a.gate(at: clock.now()) == .ok)
    }

    @Test func userEventsAlwaysInterruptWhenEngaged() {
        let cases: [(TapEvent.Kind, UserInterrupt.Kind)] = [
            (.mouseMoved, .mouse), (.mouseDragged, .mouse), (.mouseDown, .mouse), (.scroll, .mouse),
            (.keyDown, .keyboard), (.flagsChanged, .keyboard),
        ]
        for (kind, expected) in cases {
            let (a, log) = arbiter()
            a.engage()
            let g = a.generation
            let (cls, emitted) = a.observe(ev(kind, key: 0, flags: .maskShift))
            #expect(cls == .user(expected))
            #expect(emitted?.kind == expected)
            #expect(log.kinds == [expected])
            #expect(a.generation == g + 1)
            #expect(a.isLatched)
            #expect(a.gate(at: clock.now()) == .latched)
        }
    }

    @Test func upsDoNotEmitButCount() {
        let (a, log) = arbiter()
        a.engage()
        #expect(a.observe(ev(.keyUp)).0 == .user(.keyboard))
        #expect(a.observe(ev(.mouseUp)).0 == .user(.mouse))
        #expect(a.observe(ev(.other)).0 == .ignored)
        #expect(log.all.isEmpty)
        if case .quiet = a.gate(at: clock.now()) {} else { Issue.record("expected quiet") }
    }

    @Test func latchEmitsOnceUntilResume() {
        let (a, log) = arbiter()
        a.engage()
        a.observe(ev(.mouseMoved))
        a.observe(ev(.mouseMoved, CGPoint(x: 10, y: 10)))
        a.observe(ev(.keyDown, key: 4))
        #expect(log.kinds == [.mouse])
        a.resume()
        a.observe(ev(.keyDown, key: 4))
        #expect(log.kinds == [.mouse, .keyboard])
    }

    @Test func notEngagedRecordsQuietButDoesNotEmit() {
        let (a, log) = arbiter()
        #expect(!a.isEngaged)
        a.observe(ev(.mouseDown))
        a.observe(ev(.mouseUp))
        #expect(log.all.isEmpty)
        #expect(!a.isLatched)
        #expect(a.gate(at: clock.now()) == .quiet(until: MonotonicInstant(nanoseconds: clock.now().nanoseconds + 1_200_000_000)))
        a.engage()
        a.disengage()
        #expect(!a.isEngaged)
    }

    @Test func jitterRule() {
        let (a, log) = arbiter()
        a.engage()
        a.noteAgentPointer(CGPoint(x: 100, y: 100))
        #expect(a.observe(ev(.mouseMoved, CGPoint(x: 100, y: 100))).0 == .jitter)
        #expect(a.observe(ev(.mouseMoved, CGPoint(x: 101, y: 100))).0 == .jitter) // exactly 1 pt
        #expect(a.observe(ev(.mouseMoved, CGPoint(x: 100.7, y: 100.7))).0 == .jitter) // 0.99 pt
        #expect(log.all.isEmpty)
        #expect(a.gate(at: clock.now()) == .ok)
        #expect(a.observe(ev(.mouseMoved, CGPoint(x: 101.01, y: 100))).0 == .user(.mouse))
        #expect(log.kinds == [.mouse])
    }

    @Test func noAgentPointerMeansEveryMoveIsUser() {
        let (a, _) = arbiter()
        a.engage()
        a.noteAgentPointer(CGPoint(x: 1, y: 1))
        a.noteAgentPointer(nil)
        #expect(a.observe(ev(.mouseMoved, CGPoint(x: 1, y: 1))).0 == .user(.mouse))
    }

    @Test(arguments: [(0.99, true), (1.0, true), (1.01, false), (0.2, true), (3.0, false)])
    func doubleEscapeTiming(gap: Double, isDouble: Bool) {
        let (a, log) = arbiter()
        a.observe(ev(.keyDown, key: 53))
        a.observe(ev(.keyUp, key: 53))
        clock.advance(gap)
        let (_, emitted) = a.observe(ev(.keyDown, key: 53))
        #expect((emitted?.kind == .doubleEscape) == isDouble)
        #expect(log.kinds == (isDouble ? [.doubleEscape] : []))
    }

    @Test func singleEscapeWhileEngagedIsKeyboardThenDoubleIsStop() {
        let (a, log) = arbiter()
        a.engage()
        a.observe(ev(.keyDown, key: 53))
        clock.advance(0.3)
        a.observe(ev(.keyDown, key: 53))
        #expect(log.kinds == [.keyboard, .doubleEscape])
        // A third press starts a new pair.
        clock.advance(0.3)
        a.observe(ev(.keyDown, key: 53))
        #expect(log.kinds == [.keyboard, .doubleEscape])
    }

    @Test func autorepeatAndOtherKeysDoNotCountAsEscapes() {
        let (a, log) = arbiter()
        a.observe(ev(.keyDown, key: 53))
        clock.advance(0.1)
        a.observe(ev(.keyDown, key: 53, autorepeat: true))
        a.observe(ev(.keyDown, key: 12))
        #expect(log.all.isEmpty)
        clock.advance(0.1)
        a.observe(ev(.keyDown, key: 53))
        #expect(log.kinds == [.doubleEscape])
    }

    @Test func taggedEscapesDoNotCount() {
        let (a, log) = arbiter()
        a.observe(ev(.keyDown, key: 53, tagged: true))
        a.observe(ev(.keyDown, key: 53))
        clock.advance(0.5)
        a.observe(ev(.keyDown, key: 53, tagged: true))
        #expect(log.all.isEmpty)
    }

    @Test func quietPeriodsPerKind() {
        var config = ArbiterConfiguration()
        config.pointerQuietMs = 100
        config.clickQuietMs = 300
        config.keyboardQuietMs = 200
        for (kind, ms) in [(TapEvent.Kind.mouseMoved, 100), (.scroll, 100), (.mouseUp, 300), (.keyUp, 200)] {
            let (a, _) = arbiter(config)
            let t0 = clock.now()
            a.observe(ev(kind))
            #expect(a.gate(at: t0) == .quiet(until: MonotonicInstant(nanoseconds: t0.nanoseconds + UInt64(ms) * 1_000_000)))
            let justBefore = MonotonicInstant(nanoseconds: t0.nanoseconds + UInt64(ms) * 1_000_000 - 1)
            #expect(a.gate(at: justBefore) != .ok)
            #expect(a.gate(at: MonotonicInstant(nanoseconds: t0.nanoseconds + UInt64(ms) * 1_000_000)) == .ok)
        }
        // The longest pending quiet period wins.
        let (a, _) = arbiter(config)
        let t0 = clock.now()
        a.observe(ev(.mouseUp))
        a.observe(ev(.keyUp))
        #expect(a.gate(at: t0) == .quiet(until: MonotonicInstant(nanoseconds: t0.nanoseconds + 300_000_000)))
    }

    @Test func userHoldingBlocksUntilReleaseOrExpiry() {
        let (a, _) = arbiter()
        a.observe(ev(.keyDown, key: 4))
        #expect(a.gate(at: clock.now()) == .userHolding)
        a.observe(ev(.keyUp, key: 4))
        clock.advance(1)
        #expect(a.gate(at: clock.now()) == .ok)

        a.observe(ev(.mouseDown))
        clock.advance(5)
        #expect(a.gate(at: clock.now()) == .userHolding)
        clock.advance(6) // expiry: 10 s
        #expect(a.gate(at: clock.now()) == .ok)

        a.observe(ev(.flagsChanged, key: 56, flags: .maskShift))
        #expect(a.gate(at: clock.now()) == .userHolding)
        a.observe(ev(.flagsChanged, key: 56, flags: []))
        clock.advance(1)
        #expect(a.gate(at: clock.now()) == .ok)
        // Caps Lock is a toggle, not a held key.
        a.observe(ev(.flagsChanged, key: 57, flags: .maskAlphaShift))
        clock.advance(1)
        #expect(a.gate(at: clock.now()) == .ok)
    }

    @Test func tapEventFromCGEvent() {
        let f = EventFactory()
        let ours = TapEvent(f.mouse(.leftMouseDown, at: CGPoint(x: 3, y: 4), button: .left, clickState: 1, flags: [])!,
                            type: .leftMouseDown, at: clock.now())
        #expect(ours.kind == .mouseDown && ours.userData == EventTag.value && ours.location == CGPoint(x: 3, y: 4))
        let user = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)!
        user.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        let t = TapEvent(user, type: .keyDown, at: clock.now())
        #expect(t.kind == .keyDown && t.keyCode == 53 && t.isAutorepeat && t.userData != EventTag.value)
        let map: [(CGEventType, TapEvent.Kind)] = [
            (.mouseMoved, .mouseMoved), (.leftMouseDragged, .mouseDragged), (.rightMouseDragged, .mouseDragged),
            (.otherMouseDragged, .mouseDragged), (.rightMouseDown, .mouseDown), (.otherMouseDown, .mouseDown),
            (.leftMouseUp, .mouseUp), (.rightMouseUp, .mouseUp), (.otherMouseUp, .mouseUp), (.scrollWheel, .scroll),
            (.keyUp, .keyUp), (.flagsChanged, .flagsChanged), (.tapDisabledByTimeout, .other),
        ]
        for (type, kind) in map { #expect(TapEvent(user, type: type, at: clock.now()).kind == kind) }
    }
}

@Suite struct MonitorTests {
    @Test func handleFeedsArbiterAndReenables() {
        let arbiter = InputArbiter()
        let log = InterruptLog()
        arbiter.setHandler { log.add($0) }
        let monitor = InputMonitor(arbiter: arbiter, clock: VirtualClock())
        #expect(!monitor.isRunning)
        let reenabled = InterruptLog()
        monitor.onReenable { reenabled.add(UserInterrupt(kind: .mouse, at: .now())) }
        let dummy = CGEvent(source: nil)!
        monitor.handle(type: .tapDisabledByTimeout, event: dummy)
        monitor.handle(type: .tapDisabledByUserInput, event: dummy)
        #expect(monitor.reenableCount == 2)
        #expect(reenabled.all.count == 2)
        monitor.onReenable(nil)
        monitor.handle(type: .tapDisabledByTimeout, event: dummy) // no tap: nothing to re-enable, no crash
        #expect(monitor.reenableCount == 3)

        arbiter.engage()
        let ours = EventFactory().key(4, down: true, flags: [])!
        monitor.handle(type: .keyDown, event: ours)
        #expect(log.all.isEmpty)
        let user = CGEvent(keyboardEventSource: nil, virtualKey: 4, keyDown: true)!
        user.setIntegerValueField(.eventSourceUserData, value: 0)
        monitor.handle(type: .keyDown, event: user)
        #expect(log.kinds == [.keyboard])
        #expect(monitor.tapCounts == InputMonitor.TapCounts(ours: 1, jitter: 0, user: 1, ignored: 0))
        monitor.stop()
        monitor.stop()
    }

    @Test func startFailsLoudlyWithoutInputMonitoring() {
        let monitor = InputMonitor(arbiter: InputArbiter())
        #expect(throws: HandsError.inputMonitoringNotGranted) {
            try monitor.start(permissions: StaticHandsPermissions(accessibility: true, inputMonitoring: false))
        }
        #expect(!monitor.isRunning)
        #expect(InputMonitor.eventMask & (1 << CGEventType.keyDown.rawValue) != 0)
        #expect(InputMonitor.eventMask & (1 << CGEventType.scrollWheel.rawValue) != 0)
    }

    @Test func permissionsVerify() throws {
        try StaticHandsPermissions(accessibility: true, inputMonitoring: true).verify()
        #expect(throws: HandsError.accessibilityNotGranted) {
            try StaticHandsPermissions(accessibility: false, inputMonitoring: false).verify()
        }
    }
}

@Suite struct InterruptTests {
    @Test func ownEventsFedBackNeverInterrupt() async {
        let rig = Rig(config: InputExecutor.Configuration())
        // Every event we post is echoed into the arbiter as the tap would see it.
        rig.sink.onPost { [arbiter = rig.arbiter, clock = rig.clock] s in arbiter.observe(tapEvent(s, at: clock.now())) }
        let cmds: [Command] = [
            .move(to: ActionPoint(700, 500), speed: .smooth), .click(at: ActionPoint(10, 10), button: .left, count: 3),
            .drag(from: ActionPoint(1, 1), to: ActionPoint(900, 700)), .scroll(dy: 4, dx: 2, at: ActionPoint(5, 5)),
            .type("hello 👋\nworld"), .key([KeyChord([.cmd, .shift], .character("t")), KeyChord([], .named(.escape)), KeyChord([], .named(.escape))]),
            .hold(.key(.named(.opt))), .hold(.mouse(.right)), .release(.all),
        ]
        for (i, c) in cmds.enumerated() {
            #expect(await rig.run(c, seq: i + 1).outcome == .ok, "\(c)")
        }
        #expect(!rig.arbiter.isLatched)
        #expect(rig.arbiter.gate(at: rig.clock.now()) == .ok)
        #expect(rig.events.allSatisfy { $0.isTagged })
    }

    @Test func abortMidDragReleasesTheButton() async throws {
        let rig = Rig(config: InputExecutor.Configuration())
        var stream = rig.executor.userInterrupts.makeAsyncIterator()
        let counter = InterruptLog()
        rig.sink.onPost { [arbiter = rig.arbiter, clock = rig.clock] s in
            guard s.type == .leftMouseDragged else { return }
            counter.add(UserInterrupt(kind: .mouse, at: .now()))
            if counter.all.count == 3 {
                // The user grabs the mouse far from where we put it.
                arbiter.observe(TapEvent(kind: .mouseMoved, location: CGPoint(x: 5, y: 900), at: clock.now()))
                counter.add(UserInterrupt(kind: .mouse, at: clock.now()))
            }
        }
        let r = await rig.run(.drag(from: ActionPoint(100, 100), to: ActionPoint(800, 600)))
        #expect(r.outcome == .interrupted)
        let t = rig.types()
        #expect(t.filter { $0 == .leftMouseDragged }.count == 3)
        #expect(t.last == .leftMouseUp)
        #expect(t.filter { $0 == .leftMouseDown }.count == 1)
        #expect(t.filter { $0 == .leftMouseUp }.count == 1)
        #expect(await rig.executor.held.isEmpty)
        let first = await stream.next()
        #expect(first?.kind == .mouse)

        // Until the agent handles it, everything is interrupted and nothing posts.
        let before = rig.events.count
        #expect(await rig.run(.click(at: nil, button: .left, count: 1)).outcome == .interrupted)
        #expect(rig.events.count == before)

        // After abortAll the quiet period is waited out, then input flows again.
        await rig.executor.abortAll(reason: "user took over")
        let interruptedAt = counter.all[3].at
        #expect(await rig.run(.click(at: ActionPoint(1, 1), button: .left, count: 1)).outcome == .ok)
        let firstNew = rig.events[before]
        let pointerQuiet = Double(ArbiterConfiguration().pointerQuietMs) / 1000
        #expect(Double(firstNew.time - interruptedAt.nanoseconds) / 1e9 >= pointerQuiet - 1e-9)
    }

    @Test func executeWaitsOutQuietPeriod() async {
        var arbiterConfig = ArbiterConfiguration()
        arbiterConfig.pointerQuietMs = 600
        let rig = Rig(arbiter: arbiterConfig)
        let t0 = rig.clock.now()
        rig.arbiter.observe(rig.user(.mouseMoved)) // not engaged yet: no interrupt, but quiet
        #expect(await rig.run(.click(at: nil, button: .left, count: 1)).outcome == .ok)
        let first = rig.events.first!
        #expect(Double(first.time - t0.nanoseconds) / 1e9 >= 0.6 - 1e-9)
    }

    @Test func userHoldingTooLongGivesUp() async {
        let rig = Rig()
        rig.arbiter.observe(rig.user(.keyDown, key: 4))
        #expect(await rig.run(.click(at: nil, button: .left, count: 1)).outcome == .interrupted)
        #expect(rig.events.isEmpty)
        #expect(rig.clock.totalSlept >= InputExecutor.Configuration().maxQuietWait - 0.01)
    }

    @Test func continuousUserActivityGivesUp() async {
        let rig = Rig()
        // Quiet keeps getting extended: user moves (not engaged) on every sleep.
        rig.arbiter.observe(rig.user(.mouseMoved))
        let r = await rig.executor.execute(parsed(.wait(ms: 1)), mapper: plainMapper)
        #expect(r.outcome != .ok) // timing is unsupported, returns immediately
        var arbiterConfig = ArbiterConfiguration()
        arbiterConfig.pointerQuietMs = 10_000
        let rig2 = Rig(arbiter: arbiterConfig)
        rig2.arbiter.observe(rig2.user(.scroll))
        #expect(await rig2.run(.move(to: ActionPoint(1, 1), speed: .instant)).outcome == .interrupted)
    }

    @Test func interruptWhileIdleReleasesHeldKeys() async {
        let rig = Rig()
        await rig.run(.hold(.key(.named(.shift))))
        await rig.run(.hold(.mouse(.left)))
        var stream = rig.executor.userInterrupts.makeAsyncIterator()
        rig.arbiter.observe(rig.user(.keyDown, key: 12))
        #expect(await stream.next()?.kind == .keyboard)
        for _ in 0..<1000 {
            if await rig.executor.held.isEmpty { break }
            await Task.yield()
        }
        #expect(await rig.executor.held.isEmpty)
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func doubleEscapeIsPublished() async {
        let rig = Rig()
        await rig.run(.move(to: ActionPoint(1, 1), speed: .instant))
        var stream = rig.executor.userInterrupts.makeAsyncIterator()
        rig.arbiter.observe(rig.user(.keyDown, key: 53))
        rig.clock.advance(0.4)
        rig.arbiter.observe(rig.user(.keyDown, key: 53))
        #expect(await stream.next()?.kind == .keyboard)
        #expect(await stream.next()?.kind == .doubleEscape)
    }

    @Test func resumeClearsLatch() async {
        let rig = Rig(arbiter: { var c = ArbiterConfiguration(); c.keyboardQuietMs = 0; return c }())
        await rig.run(.move(to: ActionPoint(1, 1), speed: .instant))
        rig.arbiter.observe(rig.user(.keyDown, key: 12))
        rig.arbiter.observe(rig.user(.keyUp, key: 12))
        #expect(await rig.run(.move(to: ActionPoint(2, 2), speed: .instant)).outcome == .interrupted)
        await rig.executor.resume()
        #expect(await rig.run(.move(to: ActionPoint(2, 2), speed: .instant)).outcome == .ok)
    }

    /// Real-time test: a slow move is in flight and a second command is queued when
    /// the user takes over. Both stop.
    @Test func interruptDropsInFlightAndQueued() async throws {
        let sink = RecordingEventSink()
        let arbiter = InputArbiter()
        let executor = InputExecutor(sink: sink, arbiter: arbiter, pointer: FixedPointerLocator(.zero))
        let first = Task { await executor.execute(parsed(.move(to: ActionPoint(4000, 3000), speed: .smooth), seq: 1), mapper: wideMapper) }
        try await waitUntil { sink.events.count >= 2 }
        let second = Task { await executor.execute(parsed(.click(at: nil, button: .left, count: 1), seq: 2), mapper: wideMapper) }
        try await waitUntil { await executor.pendingCount == 1 }
        arbiter.observe(TapEvent(kind: .mouseDown, location: CGPoint(x: 9, y: 9), at: .now()))
        #expect(await first.value.outcome == .interrupted)
        #expect(await second.value.outcome == .interrupted)
        #expect(!sink.events.contains { $0.type == .leftMouseDown })
    }

    @Test func abortAllDropsInFlightAndQueued() async throws {
        let sink = RecordingEventSink()
        let executor = InputExecutor(sink: sink, pointer: FixedPointerLocator(.zero))
        let first = Task { await executor.execute(parsed(.move(to: ActionPoint(4000, 3000), speed: .smooth), seq: 1), mapper: wideMapper) }
        try await waitUntil { sink.events.count >= 2 }
        let second = Task { await executor.execute(parsed(.type("never"), seq: 2), mapper: wideMapper) }
        try await waitUntil { await executor.pendingCount == 1 }
        await executor.abortAll(reason: "stop")
        #expect(await first.value.outcome == .failed(reason: "aborted"))
        #expect(await second.value.outcome == .failed(reason: "aborted"))
        #expect(!sink.events.contains { $0.type == .keyDown })
    }

    /// An abort used to miss a command that had arrived but was still looking up its
    /// target: it took the new epoch and ran in full.
    @Test func abortDuringTheContextLookupDropsTheCommand() async throws {
        let sink = RecordingEventSink()
        let slow = HeldContextProvider()
        let executor = InputExecutor(sink: sink, pointer: FixedPointerLocator(.zero), gate: { _, _ in .allow }, contextProvider: slow)
        let run = Task { await executor.execute(parsed(.click(at: ActionPoint(5, 5), button: .left, count: 1), seq: 1), mapper: wideMapper) }
        try await waitUntil { await slow.isWaiting }
        await executor.abortAll(reason: "stop")
        await slow.release()
        #expect(await run.value.outcome == .failed(reason: "aborted"))
        #expect(sink.events.isEmpty)
    }

    @Test func abortDuringTheQuietPeriodDropsTheCommand() async throws {
        let sink = RecordingEventSink()
        var config = ArbiterConfiguration()
        config.pointerQuietMs = 600_000 // only the abort can end the wait, however slow the machine
        let arbiter = InputArbiter(configuration: config)
        let lookup = HeldContextProvider()
        var limits = InputExecutor.Configuration()
        limits.maxQuietWait = 600
        let executor = InputExecutor(sink: sink, arbiter: arbiter, pointer: FixedPointerLocator(.zero),
                                     gate: { _, _ in .allow }, contextProvider: lookup, configuration: limits)
        arbiter.observe(TapEvent(kind: .mouseMoved, location: CGPoint(x: 9, y: 9), at: .now())) // quiet period starts
        let run = Task { await executor.execute(parsed(.type("never"), seq: 1), mapper: wideMapper) }
        try await waitUntil { await lookup.isWaiting } // the command has arrived
        await lookup.release()
        try await Task.sleep(for: .milliseconds(100)) // let it reach the quiet period
        await executor.abortAll(reason: "stop")
        #expect(await run.value.outcome == .failed(reason: "aborted"))
        #expect(sink.events.isEmpty)
    }

    @Test func nothingRunsAfterShutOff() async {
        let sink = RecordingEventSink()
        let executor = InputExecutor(sink: sink, pointer: FixedPointerLocator(.zero))
        #expect(await executor.execute(parsed(.hold(.mouse(.left)), seq: 1), mapper: wideMapper).outcome == .ok)
        await executor.shutOff(reason: "stopped")
        #expect(sink.events.last?.type == .leftMouseUp, "held input is released")
        let posted = sink.events.count
        // A command that was already on its way when the stop landed.
        #expect(await executor.execute(parsed(.type("never"), seq: 2), mapper: wideMapper).outcome == .failed(reason: "aborted"))
        #expect(sink.events.count == posted)
    }
}

/// A context lookup that hangs until released (an unresponsive app).
actor HeldContextProvider: ActionContextProvider {
    private var waiting: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { waiting != nil }
    func context(at point: CGPoint?) async -> ActionContext {
        await withCheckedContinuation { waiting = $0 }
        return ActionContext()
    }
    func release() { waiting?.resume(); waiting = nil }
}

let wideMapper = CoordinateMapper(
    geometry: DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 5000, height: 4000), scale: 1),
    pictureSize: CGSize(width: 5000, height: 4000))

struct Timeout: Error {}

func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0..<2000 {
        if await condition() { return }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
    throw Timeout()
}

@Suite struct PropertyTests {
    /// 1000 random sequences of input commands, with random user interrupts, followed
    /// by `releaseAll`: nothing is ever left held, and every down has its up.
    @Test func releaseAllAlwaysLeavesACleanState() async {
        var rng = SplitMix64(seed: 0x2D4A_4D2D)
        let keys: [Key] = NamedKey.allCases.map { .named($0) } + "abcxyz1;/".map { .character($0) }
        let buttons = MouseButton.allCases
        for sequence in 0..<1000 {
            let rig = Rig()
            let interruptAt = Int.random(in: 0..<60, using: &rng)
            let counter = InterruptLog()
            if sequence % 3 == 0 {
                rig.sink.onPost { [arbiter = rig.arbiter, clock = rig.clock] _ in
                    counter.add(UserInterrupt(kind: .mouse, at: .now()))
                    if counter.all.count == interruptAt {
                        arbiter.observe(TapEvent(kind: .keyDown, keyCode: 12, at: clock.now()))
                        arbiter.observe(TapEvent(kind: .keyUp, keyCode: 12, at: clock.now()))
                    }
                }
            }
            for _ in 0..<Int.random(in: 1...12, using: &rng) {
                let c: Command
                switch Int.random(in: 0..<9, using: &rng) {
                case 0: c = .hold(.key(keys.randomElement(using: &rng)!))
                case 1: c = .hold(.mouse(buttons.randomElement(using: &rng)!))
                case 2: c = .release(.key(keys.randomElement(using: &rng)!))
                case 3: c = .release(.mouse(buttons.randomElement(using: &rng)!))
                case 4: c = .click(at: ActionPoint(Int.random(in: 0..<1000, using: &rng), 5), button: buttons.randomElement(using: &rng)!,
                                   count: Int.random(in: 1...3, using: &rng))
                case 5:
                    let mods = KeyModifiers(rawValue: UInt8.random(in: 0..<32, using: &rng))
                    c = .key([KeyChord(mods, keys.randomElement(using: &rng)!)])
                case 6: c = .type(["hi", "👋\n", "a\tb"].randomElement(using: &rng)!)
                case 7: c = .drag(from: ActionPoint(1, 1), to: ActionPoint(Int.random(in: 0..<1000, using: &rng), 9))
                default: c = .move(to: ActionPoint(Int.random(in: 0..<1000, using: &rng), 7), speed: .fast)
                }
                let r = await rig.run(c)
                if r.outcome == .interrupted { await rig.executor.abortAll(reason: "user") }
            }
            await rig.executor.releaseAll()
            let held = await rig.executor.held
            #expect(held.isEmpty, "sequence \(sequence)")
            let problems = balanceProblems(rig.events)
            #expect(problems.isEmpty, "sequence \(sequence): \(problems)")
            #expect(rig.events.allSatisfy { $0.isTagged })
            if !held.isEmpty || !problems.isEmpty { break }
        }
    }
}
