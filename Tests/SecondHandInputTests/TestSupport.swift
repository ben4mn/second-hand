import CoreGraphics
import Foundation
import SecondHandCore
@testable import SecondHandInput

/// A clock whose `sleep` advances virtual time instantly.
final class VirtualClock: InputClock, TimeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var ns: UInt64
    private(set) var sleeps: [Double] = []

    init(start: UInt64 = 1_000_000_000_000) { ns = start }

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(nanoseconds: ns) } }

    func advance(_ seconds: Double) {
        lock.withLock { ns &+= UInt64((seconds * 1_000_000_000).rounded()) }
    }

    func sleep(seconds: Double) async {
        lock.withLock {
            sleeps.append(seconds)
            ns &+= UInt64((max(0, seconds) * 1_000_000_000).rounded())
        }
        await Task.yield()
    }

    var totalSlept: Double { lock.withLock { sleeps.reduce(0, +) } }
}

/// Records lookups and returns a fixed context.
final class FakeContextProvider: ActionContextProvider, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var points: [CGPoint?] = []
    let result: ActionContext
    init(_ result: ActionContext = ActionContext(frontmostBundleID: "com.example.app")) { self.result = result }
    func context(at screenPoint: CGPoint?) async -> ActionContext {
        lock.withLock { points.append(screenPoint) }
        return result
    }
}

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A 1:1 mapper on a plain 1000x800 display at the origin.
let plainDisplay = DisplayGeometry(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800), scale: 1)
let plainMapper = CoordinateMapper(geometry: plainDisplay, pictureSize: CGSize(width: 1000, height: 800))

func parsed(_ c: Command, seq: Int = 1, streamed: Bool = false) -> ParsedCommand {
    ParsedCommand(seq: seq, frame: FrameID(1), sourceLine: "", command: c, textAlreadyStreamed: streamed)
}

/// An executor wired to a recording sink and a virtual clock.
struct Rig {
    let sink: RecordingEventSink
    let clock: VirtualClock
    let arbiter: InputArbiter
    let executor: InputExecutor

    init(config: InputExecutor.Configuration = .instant, arbiter: ArbiterConfiguration = ArbiterConfiguration(),
         pointer: CGPoint = .zero, gate: InputGate? = nil, context: (any ActionContextProvider)? = nil,
         handoff: (VirtualClock) -> ContextHandoff? = { _ in nil }, layout: any KeyboardLayout = USKeyboardLayout(),
         layouts: (any KeyboardLayoutProviding)? = nil) {
        clock = VirtualClock()
        sink = RecordingEventSink(clock: clock)
        self.arbiter = InputArbiter(configuration: arbiter)
        self.handoff = handoff(clock)
        executor = InputExecutor(sink: sink, arbiter: self.arbiter, clock: clock, layouts: layouts ?? FixedKeyboardLayoutProvider(layout),
                                 pointer: FixedPointerLocator(pointer), gate: gate, contextProvider: context,
                                 contextHandoff: self.handoff, configuration: config)
    }

    /// The handoff the executor's gate may reuse the agent's lookups from.
    let handoff: ContextHandoff?

    @discardableResult
    func run(_ c: Command, mapper: CoordinateMapper = plainMapper, seq: Int = 1) async -> Receipt {
        await executor.execute(parsed(c, seq: seq), mapper: mapper)
    }

    var events: [EventSnapshot] { sink.events }
    func types() -> [CGEventType] { sink.events.map(\.type) }

    /// A real user event as the tap would see it (untagged).
    func user(_ kind: TapEvent.Kind, at p: CGPoint = CGPoint(x: 500, y: 500), key: Int64 = 0, flags: CGEventFlags = [],
              autorepeat: Bool = false) -> TapEvent {
        TapEvent(kind: kind, location: p, keyCode: key, flagsRaw: flags.rawValue, isAutorepeat: autorepeat, userData: 0, at: clock.now())
    }
}

extension InputExecutor.Configuration {
    /// No glides or pauses: easy event lists.
    static var instant: Self {
        var c = Self()
        c.defaultSpeed = .instant
        c.pressDuration = 0
        c.clickInterval = 0
        c.settleBeforePress = 0
        c.dragHold = 0
        c.scrollInterval = 0
        c.typingInterval = 0
        c.typingKeyInterval = 0
        c.chordInterval = 0
        return c
    }
}

/// Maps a recorded event back to what the tap would report.
func tapEvent(_ s: EventSnapshot, at: MonotonicInstant) -> TapEvent {
    let kind: TapEvent.Kind = switch s.type {
    case .mouseMoved: .mouseMoved
    case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: .mouseDragged
    case .leftMouseDown, .rightMouseDown, .otherMouseDown: .mouseDown
    case .leftMouseUp, .rightMouseUp, .otherMouseUp: .mouseUp
    case .scrollWheel: .scroll
    case .keyDown: .keyDown
    case .keyUp: .keyUp
    case .flagsChanged: .flagsChanged
    default: .other
    }
    return TapEvent(kind: kind, location: s.location, keyCode: s.keyCode, button: s.mouseButton, flagsRaw: s.flagsRaw,
                    userData: s.userData, at: at)
}

/// Checks that every down has an up and no modifier is left set. Returns problems.
func balanceProblems(_ events: [EventSnapshot]) -> [String] {
    var keys: [Int64: Int] = [:]
    var buttons: [CGEventType: Int] = [:]
    var mods: Set<Int64> = []
    let modMask: [Int64: UInt64] = [55: CGEventFlags.maskCommand.rawValue, 56: CGEventFlags.maskShift.rawValue,
                                    58: CGEventFlags.maskAlternate.rawValue, 59: CGEventFlags.maskControl.rawValue,
                                    63: CGEventFlags.maskSecondaryFn.rawValue]
    for e in events {
        switch e.type {
        case .keyDown: keys[e.keyCode, default: 0] += 1
        case .keyUp: keys[e.keyCode, default: 0] -= 1
        case .leftMouseDown: buttons[.leftMouseDown, default: 0] += 1
        case .leftMouseUp: buttons[.leftMouseDown, default: 0] -= 1
        case .rightMouseDown: buttons[.rightMouseDown, default: 0] += 1
        case .rightMouseUp: buttons[.rightMouseDown, default: 0] -= 1
        case .otherMouseDown: buttons[.otherMouseDown, default: 0] += 1
        case .otherMouseUp: buttons[.otherMouseDown, default: 0] -= 1
        case .flagsChanged:
            if let m = modMask[e.keyCode] {
                if e.flagsRaw & m != 0 { mods.insert(e.keyCode) } else { mods.remove(e.keyCode) }
            }
        default: break
        }
    }
    var out: [String] = []
    for (k, v) in keys where v != 0 { out.append("key \(k) balance \(v)") }
    for (b, v) in buttons where v != 0 { out.append("button \(b.name) balance \(v)") }
    if !mods.isEmpty { out.append("modifiers still down: \(mods.sorted())") }
    return out
}
