import CoreGraphics
import Foundation
import SecondHandCore

/// A listen-only `CGEventTap` on its own thread that feeds every mouse and keyboard
/// event to an `InputArbiter`. It never modifies or swallows events (a single Escape
/// passes through untouched). If the system disables the tap for being slow
/// (`tapDisabledByTimeout`) or by user input, it is re-enabled at once.
public final class InputMonitor: @unchecked Sendable {
    public let arbiter: InputArbiter
    private let clock: any TimeSource
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var reenableHook: (@Sendable () -> Void)?
    /// How many times the tap was re-enabled after the system disabled it.
    public private(set) var reenableCount = 0
    private var counts = TapCounts()

    /// How the arbiter classified every event the tap has seen (diagnostics, tests).
    public struct TapCounts: Hashable, Sendable {
        public var ours = 0
        public var jitter = 0
        public var user = 0
        public var ignored = 0
    }

    /// Running totals of tap classifications since `start`.
    public var tapCounts: TapCounts { lock.withLock { counts } }

    /// Events the tap listens to.
    public static let eventMask: CGEventMask = {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
            .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel,
            .keyDown, .keyUp, .flagsChanged,
        ]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
    }()

    public init(arbiter: InputArbiter, clock: any TimeSource = SystemTimeSource()) {
        self.arbiter = arbiter
        self.clock = clock
    }

    deinit { stop() }

    public var isRunning: Bool { lock.withLock { tap != nil } }

    /// Creates the tap and starts its thread. Throws `inputMonitoringNotGranted` if
    /// Input Monitoring is off, `eventTapUnavailable` if the tap still cannot be made.
    public func start(permissions: any HandsPermissionChecking = SystemHandsPermissions()) throws(HandsError) {
        if isRunning { return }
        guard permissions.inputMonitoringGranted else { throw .inputMonitoringNotGranted }
        let ready = DispatchSemaphore(value: 0)
        let box = ResultBox()
        let t = Thread { [self] in
            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                               eventsOfInterest: Self.eventMask, callback: inputMonitorCallback,
                                               userInfo: userInfo) else {
                box.ok = false
                ready.signal()
                return
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            self.lock.withLock {
                self.tap = port
                self.runLoop = rl
            }
            box.ok = true
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "SecondHand.InputMonitor"
        t.qualityOfService = .userInteractive
        lock.withLock { thread = t }
        t.start()
        ready.wait()
        guard box.ok else {
            Log.input.error("event tap creation failed")
            throw .eventTapUnavailable
        }
    }

    /// Stops and removes the tap. Safe to call repeatedly.
    public func stop() {
        let (port, rl) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            defer {
                tap = nil
                runLoop = nil
                thread = nil
            }
            return (tap, runLoop)
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl { CFRunLoopStop(rl) }
    }

    /// Test hook: called instead of `CGEvent.tapEnable` when the tap is re-enabled.
    public func onReenable(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { reenableHook = hook }
    }

    /// Handles one tap callback. Internal so tests can drive it with synthetic events.
    func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let (port, hook) = lock.withLock { () -> (CFMachPort?, (@Sendable () -> Void)?) in
                reenableCount += 1
                return (tap, reenableHook)
            }
            Log.input.notice("event tap disabled (\(type.rawValue)); re-enabling")
            if let hook { hook() } else if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        let now = clock.now()
        let (cls, _) = arbiter.observe(TapEvent(event, type: type, at: EventStamp.monotonic(event.timestamp, now: now) ?? now))
        lock.withLock {
            switch cls {
            case .ours: counts.ours += 1
            case .jitter: counts.jitter += 1
            case .user: counts.user += 1
            case .ignored: counts.ignored += 1
            }
        }
    }
}

private final class ResultBox: @unchecked Sendable {
    var ok = false
}

private func inputMonitorCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                  userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if let userInfo {
        Unmanaged<InputMonitor>.fromOpaque(userInfo).takeUnretainedValue().handle(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}

/// Reads a `CGEvent` timestamp on the agent's clock (`MonotonicInstant`, CLOCK_UPTIME_RAW
/// nanoseconds), so an event is judged by when it happened, not by when the tap callback
/// ran.
///
/// The stamp is documented as nanoseconds since startup, but on Apple Silicon it has been
/// seen in mach_absolute_time ticks. Both readings are tried; a reading is plausible if it
/// is no more than `maxAge` before `now` and not after it. Exactly one plausible reading is
/// used. Where ticks are nanoseconds (timebase 1/1) there is nothing to guess. Nil (the
/// caller uses the callback time) when neither reading is plausible (0 for an event built
/// in code, which the system has not stamped) and when both are: on Apple Silicon both fit
/// only in the first seconds after startup, where taking ticks for nanoseconds would make
/// an event look earlier than it was (the unsafe direction: input during a prompt could
/// look like input before it).
public enum EventStamp {
    public static let maxAge: UInt64 = 10_000_000_000

    public static func monotonic(_ stamp: UInt64, now: MonotonicInstant, timebase: (numer: UInt32, denom: UInt32) = machTimebase) -> MonotonicInstant? {
        guard stamp > 0 else { return nil }
        func plausible(_ ns: UInt64) -> MonotonicInstant? {
            let age = Int64(bitPattern: now.nanoseconds &- ns) // negative: after `now`
            return age >= -1_000_000 && age <= Int64(maxAge) ? MonotonicInstant(nanoseconds: min(ns, now.nanoseconds)) : nil
        }
        guard timebase.denom != 0, timebase.numer != timebase.denom else { return plausible(stamp) }
        let ticks = UInt64((Double(stamp) * Double(timebase.numer) / Double(timebase.denom)).rounded())
        switch (plausible(stamp), plausible(ticks)) {
        case (let ns?, nil): return ns
        case (nil, let fromTicks?): return fromTicks
        default: return nil
        }
    }

    public static let machTimebase: (numer: UInt32, denom: UInt32) = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return (tb.numer, tb.denom)
    }()
}
