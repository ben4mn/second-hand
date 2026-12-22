import CoreGraphics
import Foundation
import SecondHandCore

/// Hands: runs pointer and keyboard commands with synthetic `CGEvent`s.
///
/// Every event goes through `EventSink` and carries `EventTag.value`. Real user input
/// (seen by `InputMonitor` and classified by `InputArbiter`) always wins: the in-flight
/// command stops, queued commands are dropped, everything held is released, a
/// `UserInterrupt` is published, and commands return `.interrupted` until the agent
/// calls `abortAll` (or `resume`), then wait out the quiet period.
public actor InputExecutor: ActionExecutor {
    public struct Configuration: Hashable, Sendable {
        /// Speed for `move` without a speed, and the approach before click/drag/scroll.
        public var defaultSpeed: MoveSpeed = .fast
        public var motion = MotionProfile()
        /// Mouse down to up, key down to up.
        public var pressDuration: Double = 0.012
        /// Between the clicks of a multi-click (well under the double-click interval).
        public var clickInterval: Double = 0.05
        /// After the approach move, before the button goes down.
        public var settleBeforePress: Double = 0.01
        /// After a drag's button goes down, before the pointer moves (lets apps arm the drag).
        public var dragHold: Double = 0.06
        /// Speed of a drag's travel. `instant` still uses `motion.minSteps` steps.
        public var dragSpeed: MoveSpeed = .fast
        public var scrollMode: ScrollMode = .pixels(pointsPerNotch: 40)
        public var scrollInterval: Double = 0.012
        /// Notches beyond this are dropped (garbage protection).
        public var maxScrollNotches = 200
        /// Between typed chunks.
        public var typingInterval: Double = 0.002
        /// Between one typed key's up and the next key's down (each held `pressDuration`). With
        /// 12 ms down and 8 ms between, a key every 20 ms (50 a second): every press is a
        /// separate down and up, and each key goes down more than one 60 Hz frame after the
        /// last, so an app that reads keys once per frame or per run-loop pass still sees each one.
        public var typingKeyInterval: Double = 0.008
        /// Between chords of one `key` command.
        public var chordInterval: Double = 0.02
        /// Longest wait for the user's quiet period before giving up with `.interrupted`.
        public var maxQuietWait: Double = 3
        /// Longest wait for the tap to report a sync marker (`syncWithTap`).
        public var tapSyncTimeout: Double = 0.2

        public init() {}
    }

    public nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private nonisolated let interruptContinuation: AsyncStream<UserInterrupt>.Continuation
    public nonisolated let arbiter: InputArbiter
    public let configuration: Configuration

    private let sink: any EventSink
    private let factory = EventFactory()
    private let clock: any InputClock
    private let layouts: any KeyboardLayoutProviding
    private let locator: any PointerLocator
    private let gate: InputGate?
    private let contextProvider: (any ActionContextProvider)?
    private let contextHandoff: ContextHandoff?
    private var monitor: InputMonitor?

    /// What Hands holds down right now.
    public private(set) var held = HeldState()
    private var pointer: CGPoint?
    /// When Hands last posted an event (its own input), on `clock`.
    public private(set) var lastPostedAt: MonotonicInstant?
    private var abortEpoch: UInt64 = 0
    private var markers: UInt64 = 0
    /// Checks the next keyboard command's focus (`armFocusGuard`).
    private var focusGuard: (@Sendable () async -> Bool)?
    private var isShutOff = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        sink: any EventSink,
        arbiter: InputArbiter = InputArbiter(),
        clock: any InputClock = SystemInputClock(),
        layouts: any KeyboardLayoutProviding = FixedKeyboardLayoutProvider(),
        pointer: any PointerLocator = SystemPointerLocator(),
        gate: InputGate? = nil,
        contextProvider: (any ActionContextProvider)? = nil,
        contextHandoff: ContextHandoff? = nil,
        configuration: Configuration = Configuration()
    ) {
        self.sink = sink
        self.arbiter = arbiter
        self.clock = clock
        self.layouts = layouts
        self.locator = pointer
        self.gate = gate
        self.contextProvider = contextProvider
        self.contextHandoff = contextHandoff
        self.configuration = configuration
        (userInterrupts, interruptContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        let cont = interruptContinuation
        arbiter.setHandler { [weak self] interrupt in
            cont.yield(interrupt)
            guard let self else { return }
            Task { await self.userTookOver() }
        }
    }

    /// The real thing: posts to the HID stream, watches the user with an event tap,
    /// reads the system keyboard layout. Throws (never silently degrades) if
    /// Accessibility or Input Monitoring is missing or the tap cannot be created.
    /// With `contextHandoff` the gate may reuse the agent's lookup for a command.
    public static func live(
        gate: InputGate? = nil,
        contextProvider: (any ActionContextProvider)? = nil,
        contextHandoff: ContextHandoff? = nil,
        configuration: Configuration = Configuration(),
        arbiterConfiguration: ArbiterConfiguration = ArbiterConfiguration(),
        permissions: any HandsPermissionChecking = SystemHandsPermissions()
    ) async throws(HandsError) -> InputExecutor {
        do {
            try permissions.verify()
        } catch {
            Log.input.error("Hands unavailable: \(error.description, privacy: .public)")
            throw error
        }
        let arbiter = InputArbiter(configuration: arbiterConfiguration)
        let monitor = InputMonitor(arbiter: arbiter)
        try monitor.start(permissions: permissions)
        let executor = InputExecutor(sink: SystemEventSink(), arbiter: arbiter, layouts: SystemKeyboardLayoutProvider(),
                                     gate: gate, contextProvider: contextProvider, contextHandoff: contextHandoff,
                                     configuration: configuration)
        await executor.attach(monitor)
        return executor
    }

    private func attach(_ m: InputMonitor) { monitor = m }

    /// The live event tap's classification totals (nil without a tap).
    public var tapCounts: InputMonitor.TapCounts? { monitor?.tapCounts }

    /// Stops the event tap (live executors). The executor then fails closed:
    /// nothing will notice the user, so call this only when tearing down.
    public func shutdown() async {
        isShutOff = true
        monitor?.stop()
        monitor = nil
        await releaseAll()
        interruptContinuation.finish()
    }

    // MARK: ActionExecutor

    public func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        await execute(command, mapper: mapper, restoring: false)
    }

    /// Presses a held key again after a wait for the user (`hold` replayed). Unlike
    /// `execute` it does not count as the next command: the pre-command window stays open,
    /// so if the person then acts, this is released with everything else.
    public func restoreHold(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        await execute(command, mapper: mapper, restoring: true)
    }

    private func execute(_ command: ParsedCommand, mapper: CoordinateMapper, restoring: Bool) async -> Receipt {
        let start = clock.now()
        let focusCheck: (@Sendable () async -> Bool)? = switch command.command {
        case .type, .typeDelta, .key: focusGuard
        default: nil
        }
        focusGuard = nil
        let epoch = abortEpoch
        let generation = arbiter.generation
        await acquire()
        let outcome: ReceiptOutcome
        if isShutOff || abortEpoch != epoch {
            outcome = .failed(reason: "aborted")
        } else if arbiter.generation != generation {
            outcome = .interrupted
        } else {
            outcome = await run(command, mapper: mapper, epoch: epoch, restoring: restoring, focusCheck: focusCheck)
        }
        releaseLock()
        if case .failed(let r) = outcome { Log.input.error("#\(command.seq) failed: \(r, privacy: .public)") }
        return Receipt(seq: command.seq, outcome: outcome, startedAt: start, finishedAt: clock.now())
    }

    public func abortAll(reason: String) async {
        abortEpoch &+= 1
        await releaseAll()
        arbiter.resume()
        arbiter.disengage()
        pointer = nil
    }

    public func shutOff(reason: String) async {
        isShutOff = true
        await abortAll(reason: reason)
    }

    /// Clears an interrupt without dropping anything (the agent handled it).
    public func resume() {
        arbiter.resume()
    }

    /// The agent is in control and waits for the user: real input from now on counts
    /// (it latches and is reported), even before the next command. Nothing is released.
    public func watchForUserInput() {
        arbiter.engage()
    }

    /// A prompt is shown (`InputArbiter.beginPrompt`). False: refused, because the last
    /// answer's window is open and the person acted in it.
    public func promptShown(at: MonotonicInstant) -> Bool {
        arbiter.beginPrompt(at: at)
    }

    /// The answer was received at `at` (`InputArbiter.answered`). An answer in the app is
    /// judged only after the tap has caught up (`syncWithTap`); if it does not in time, the
    /// person counts as having acted.
    public func answered(at: MonotonicInstant, inApp: Bool, countsBefore: Bool) async -> PromptAnswer {
        let synced = inApp ? await syncWithTap() : true
        return arbiter.answered(at: at, inApp: inApp, countsBefore: countsBefore, synced: synced)
    }

    /// An answer at `at` was refused as too soon: after syncing with the tap, the press that
    /// gave it is excused (`InputArbiter.refuseAnswer`).
    public func refuseAnswer(at: MonotonicInstant) async {
        _ = await syncWithTap()
        arbiter.refuseAnswer(at: at)
    }

    /// The receipt reason when the focus guard stops a keyboard command.
    public static let focusMovedReason = "Focus moved, so I looked again."

    /// The receipt reason for a `click eN` that reaches Hands as it was written: the agent loop
    /// resolves it to `click x,y` at the element's center first, so this only happens to a
    /// caller that skips the loop. Nothing is posted.
    public static let unresolvedElementClick = "unsupported: the agent loop clicks an element by id at the point it finds"

    /// The next command is checked with `guard` (if it is a keyboard command): after the
    /// gate's lookup and the quiet wait, right before its first post, and before each chunk of
    /// typed text. False stops it with `failed: Focus moved, so I looked again.`, so at most
    /// the chunk in flight goes out after the focus changed.
    public func armFocusGuard(_ guard: (@Sendable () async -> Bool)?) {
        focusGuard = `guard`
    }

    /// Waits until the tap has classified every event that came before now. Posts a marker
    /// (a pointer move to where the pointer already is, `EventTag.marker`) and waits until
    /// the tap reports it: the tap delivers in order, so everything earlier has then been
    /// classified. False if it did not within `tapSyncTimeout`, or if the marker could not
    /// be posted. The marker is not Hands' input (`lastPostedAt` stays).
    public func syncWithTap() async -> Bool {
        markers &+= 1
        let value = EventTag.marker(markers)
        guard let e = factory.marker(value, at: locator.current(), flags: held.flags), sink.post(e) else { return false }
        let start = clock.now()
        while arbiter.lastMarkerSeen != value {
            if isShutOff || Task.isCancelled || clock.now().seconds(since: start) >= configuration.tapSyncTimeout { return false }
            await clock.sleep(seconds: 0.002)
        }
        return true
    }

    /// A pre-command window with nothing excused (`InputArbiter.openWindow`).
    public func openWindow(at: MonotonicInstant) {
        arbiter.openWindow(at: at)
    }

    /// Ends any prompt and window (`InputArbiter.closePrompt`).
    public func closePrompt() {
        arbiter.closePrompt()
    }

    /// In the window: whether the person acted. Nil when no window is open.
    public var windowActed: Bool? { arbiter.windowActed }

    /// True while Hands holds any key or button.
    public var isHolding: Bool { !held.isEmpty }

    /// Waits until the user has been quiet for the quiet periods. False if they were not
    /// within `maxQuietWait`, or if Hands is aborted, shut off or the task cancelled (a
    /// stop ends the wait within one 50 ms step).
    public func waitForUserQuiet() async -> Bool {
        let start = clock.now()
        let epoch = abortEpoch
        while true {
            if isShutOff || abortEpoch != epoch || Task.isCancelled { return false }
            switch arbiter.gate(at: clock.now()) {
            case .ok: return true
            case .latched: return false
            case .quiet(let until):
                if clock.now().seconds(since: start) >= configuration.maxQuietWait { return false }
                await clock.sleep(seconds: min(max(until.seconds(since: clock.now()), 0.001), 0.05))
            case .userHolding:
                if clock.now().seconds(since: start) >= configuration.maxQuietWait { return false }
                await clock.sleep(seconds: 0.05)
            }
        }
    }

    /// The receipt reason of a command refused because the person used the Mac.
    public static let usedTheMacReason = "not run: the user clicked, typed or scrolled while the prompt was open or after answering"

    /// Releases every key and button Hands holds. Always leaves `held` empty, even if
    /// posting fails, and never waits on arbitration (it must run during an interrupt).
    public func releaseAll() async {
        let p = currentPointer()
        for b in held.buttons.reversed() {
            if let e = factory.mouse(EventFactory.type(b, .up), at: p, button: b, clickState: 1, flags: held.flags) {
                _ = send(e)
            }
            held.release(button: b)
        }
        for code in held.keys.reversed() {
            if let e = factory.key(code, down: false, flags: held.flags) { _ = send(e) }
            held.release(key: code)
        }
        for m in held.modifiers.reversed() {
            held.release(modifier: m)
            if let e = factory.modifier(m, flags: held.flags) { _ = send(e) }
        }
        held = HeldState()
    }

    // MARK: Interrupts

    private func userTookOver() async {
        pointer = nil
        arbiter.noteAgentPointer(nil)
        await releaseAll()
    }

    // MARK: Serial execution

    /// Commands waiting behind the one in flight.
    public var pendingCount: Int { waiters.count }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func releaseLock() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    // MARK: Running one command

    private struct Interrupted: Error {}
    private struct FocusMoved: Error {}

    /// `epoch` is from when the command arrived: an abort during any wait in here (the
    /// context lookup, the quiet period) must drop it.
    private func run(_ parsed: ParsedCommand, mapper: CoordinateMapper, epoch: UInt64, restoring: Bool,
                     focusCheck: (@Sendable () async -> Bool)? = nil) async -> ReceiptOutcome {
        let command = parsed.command
        switch command {
        case .ask, .confirm:
            return .needsUser
        case .wait, .waitChange:
            return .failed(reason: "unsupported: the agent loop runs wait and wait-change")
        case .say, .done, .frame:
            return .failed(reason: "unsupported: handled by the agent loop")
        case .point, .circle, .arrow, .box, .label, .clear:
            return .failed(reason: "unsupported: overlay commands go to the OverlayRenderer")
        case .clickElement:
            // The agent loop finds the element and sends a `click` at its center instead. Hands
            // has no element list: one that reaches it is never posted (it has no point).
            return .failed(reason: Self.unresolvedElementClick)
        case .type where parsed.textAlreadyStreamed:
            return .ok
        default:
            break
        }

        if let gate {
            let anchor = command.anchor.map { mapper.screenPoint($0) }
            let context: ActionContext
            if let reused = contextHandoff?.take(at: anchor, userInputAt: arbiter.lastUserInputAt, agentInputAt: lastPostedAt) {
                context = reused // the agent looked this up for this command just now
            } else {
                context = await (contextProvider ?? contextHandoff?.provider)?.context(at: anchor) ?? ActionContext()
            }
            switch gate(parsed, context) {
            case .allow: break
            case .block(let reason): return .blocked(reason: reason)
            case .confirm: return .needsUser
            }
        }

        guard abortEpoch == epoch else { return .failed(reason: "aborted") }
        // In the pre-command window the person's input only delays the command: wait for
        // quiet without watching, then begin the command in one locked step that refuses if
        // they acted (`InputArbiter.beginCommand`). Otherwise watch first, so any input
        // during the quiet period is a takeover.
        let inWindow = arbiter.isInWindow
        if !inWindow { arbiter.engage() }
        let waitStart = clock.now()
        while true {
            guard abortEpoch == epoch else { return .failed(reason: "aborted") }
            switch arbiter.gate(at: clock.now()) {
            case .ok:
                break
            case .latched:
                return .interrupted
            case .quiet(let until):
                if clock.now().seconds(since: waitStart) >= configuration.maxQuietWait { return .interrupted }
                await clock.sleep(seconds: min(max(until.seconds(since: clock.now()), 0.001), 0.05))
                continue
            case .userHolding:
                if clock.now().seconds(since: waitStart) >= configuration.maxQuietWait { return .interrupted }
                await clock.sleep(seconds: 0.05)
                continue
            }
            break
        }
        if inWindow {
            if restoring {
                // A held key pressed again is not the next command: the window stays open.
                if arbiter.windowActed == true { return .failed(reason: Self.usedTheMacReason) }
            } else if !arbiter.beginCommand() {
                return .failed(reason: Self.usedTheMacReason)
            }
        }

        // After the slow steps (the lookup, the quiet wait): the focus is still the expected one.
        if let focusCheck, await !focusCheck() { return .failed(reason: Self.focusMovedReason) }
        let generation = arbiter.generation
        do {
            try await perform(command, mapper: mapper, token: (generation, epoch), focusCheck: focusCheck)
            return .ok
        } catch is FocusMoved {
            await releaseAll()
            return .failed(reason: Self.focusMovedReason)
        } catch is Interrupted {
            await releaseAll()
            return abortEpoch != epoch ? .failed(reason: "aborted") : .interrupted
        } catch let e as HandsError {
            await releaseAll()
            return .failed(reason: e.description)
        } catch {
            await releaseAll()
            return .failed(reason: "\(error)")
        }
    }

    private typealias Token = (generation: UInt64, epoch: UInt64)

    private func checkpoint(_ t: Token) throws {
        if arbiter.generation != t.generation || abortEpoch != t.epoch || arbiter.isLatched { throw Interrupted() }
    }

    private func post(_ event: CGEvent?, _ t: Token) throws {
        try checkpoint(t)
        guard let event else { throw HandsError.eventCreationFailed }
        guard send(event) else { throw HandsError.postFailed }
    }

    private func pause(_ seconds: Double, _ t: Token) async throws {
        try checkpoint(t)
        if seconds > 0 { await clock.sleep(seconds: seconds) }
        try checkpoint(t)
    }

    private func currentPointer() -> CGPoint { pointer ?? locator.current() }

    /// Posts one synthetic event and notes when (`lastPostedAt`).
    private func send(_ event: CGEvent) -> Bool {
        guard sink.post(event) else { return false }
        lastPostedAt = clock.now()
        return true
    }

    private func perform(_ command: Command, mapper: CoordinateMapper, token t: Token, focusCheck: (@Sendable () async -> Bool)? = nil) async throws {
        switch command {
        case let .move(to, speed):
            try await glide(to: mapper.screenPoint(to), speed: speed ?? configuration.defaultSpeed, t)

        case let .click(at, button, count):
            if held.isHolding(button: button) { throw HandsError.buttonHeld(button) }
            if let at {
                try await glide(to: mapper.screenPoint(at), speed: configuration.defaultSpeed, t)
                try await pause(configuration.settleBeforePress, t)
            }
            let n = min(max(count, 1), 10)
            for i in 1...n {
                try await press(button, clickState: i, t)
                if i < n { try await pause(configuration.clickInterval, t) }
            }

        case let .drag(from, to):
            if held.isHolding(button: .left) { throw HandsError.buttonHeld(.left) }
            try await glide(to: mapper.screenPoint(from), speed: configuration.defaultSpeed, t)
            try await pause(configuration.settleBeforePress, t)
            try buttonDown(.left, clickState: 1, t)
            try await pause(configuration.dragHold, t)
            var speed = configuration.dragSpeed
            if speed == .instant { speed = .fast }
            try await glide(to: mapper.screenPoint(to), speed: speed, t)
            try await pause(configuration.settleBeforePress, t)
            try buttonUp(.left, clickState: 1, t)

        case let .scroll(dy, dx, at):
            if let at {
                try await glide(to: mapper.screenPoint(at), speed: configuration.defaultSpeed, t)
            }
            try await scroll(dy: dy, dx: dx, t)

        case .type(let text), .typeDelta(let text):
            try await typeText(text, t, focusCheck: focusCheck)

        case .key(let chords):
            let layout = await layouts.layout()
            for (i, chord) in chords.enumerated() {
                if i > 0 { try await pause(configuration.chordInterval, t) }
                let steps = try ChordPlanner.plan(chord, held: held.modifierSet, layout: layout)
                try await run(steps, t)
            }

        case .hold(let target):
            switch target {
            case .mouse(let b):
                if !held.isHolding(button: b) { try buttonDown(b, clickState: 1, t) }
            case .key(let key):
                try await holdKey(key, t)
            }

        case .release(let target):
            switch target {
            case .all:
                await releaseAll()
            case .mouse(let b):
                if held.isHolding(button: b) { try buttonUp(b, clickState: 1, t) }
            case .key(let key):
                try await releaseKey(key, t)
            }

        default:
            break
        }
    }

    // MARK: Pointer

    private func glide(to target: CGPoint, speed: MoveSpeed, _ t: Token) async throws {
        let from = currentPointer()
        let steps = configuration.motion.steps(from: from, to: target, speed: speed)
        var elapsed = 0.0
        for step in steps {
            if step.at > elapsed {
                try await pause(step.at - elapsed, t)
                elapsed = step.at
            }
            try checkpoint(t)
            arbiter.noteAgentPointer(step.point)
            pointer = step.point
            try post(factory.move(to: step.point, dragging: held.dragButton, flags: held.flags), t)
        }
    }

    private func press(_ b: MouseButton, clickState: Int, _ t: Token) async throws {
        try buttonDown(b, clickState: clickState, t)
        try await pause(configuration.pressDuration, t)
        try buttonUp(b, clickState: clickState, t)
    }

    private func buttonDown(_ b: MouseButton, clickState: Int, _ t: Token) throws {
        let p = currentPointer()
        arbiter.noteAgentPointer(p)
        pointer = p
        try post(factory.mouse(EventFactory.type(b, .down), at: p, button: b, clickState: clickState, flags: held.flags), t)
        held.press(button: b)
    }

    private func buttonUp(_ b: MouseButton, clickState: Int, _ t: Token) throws {
        let p = currentPointer()
        try post(factory.mouse(EventFactory.type(b, .up), at: p, button: b, clickState: clickState, flags: held.flags), t)
        held.release(button: b)
    }

    private func scroll(dy: Int, dx: Int, _ t: Token) async throws {
        let cap = configuration.maxScrollNotches
        let ny = min(abs(dy), cap), nx = min(abs(dx), cap)
        let sy = Int32(dy.signum()), sx = Int32(dx.signum())
        let p = currentPointer()
        for i in 0..<max(ny, nx) {
            if i > 0 { try await pause(configuration.scrollInterval, t) }
            // CGEvent wheel deltas are positive toward the top/left; the language's
            // positive dy/dx reveal content below/right, so the signs flip.
            let y: Int32 = i < ny ? -sy : 0
            let x: Int32 = i < nx ? -sx : 0
            switch configuration.scrollMode {
            case .lines:
                try post(factory.scroll(wheel1: y, wheel2: x, lines: true, at: p, flags: held.flags), t)
            case .pixels(let per):
                try post(factory.scroll(wheel1: y * Int32(per), wheel2: x * Int32(per), lines: false, at: p, flags: held.flags), t)
            }
        }
    }

    // MARK: Keyboard

    /// Types as a person does (`TypingPlanner`): the characters the current layout makes with
    /// one key press as those keys, the rest as Unicode-only events. While Hands itself holds a
    /// modifier (`hold shift`), everything goes as Unicode, as before: keys would come out
    /// shifted or as shortcuts.
    private func typeText(_ text: String, _ t: Token, focusCheck: (@Sendable () async -> Bool)? = nil) async throws {
        let asKeys = held.modifierSet.isEmpty
        let layout: (any KeyboardLayout)? = asKeys ? await layouts.typingLayout() : nil
        let capsLock = asKeys ? await layouts.capsLockIsOn() : false
        for (i, piece) in TextChunker.pieces(text).enumerated() {
            if i > 0 {
                try await pause(configuration.typingInterval, t)
                if let focusCheck, await !focusCheck() { throw FocusMoved() } // right before each chunk
            }
            switch piece {
            case .text(let s) where layout != nil:
                try await typeKeys(TypingPlanner.steps(s, layout: layout!, capsLock: capsLock), t, focusCheck: focusCheck)
            case .text(let s):
                // The pair is posted back to back with no checkpoint between, so an
                // interrupt can never leave a Unicode key down.
                try checkpoint(t)
                guard let down = factory.unicode(s, down: true), let up = factory.unicode(s, down: false) else {
                    throw HandsError.eventCreationFailed
                }
                guard send(down) else { throw HandsError.postFailed }
                guard send(up) else { throw HandsError.postFailed }
            case .key(let k):
                let code = KeyCodes.code(for: k)
                try keyDown(code, flags: held.flags, t)
                try post(factory.key(code, down: false, flags: held.flags), t)
                held.release(key: code)
            }
        }
    }

    /// One chunk's keys. Shift and Option go down (`flagsChanged`) before the first key that
    /// needs them and up before the first that does not, and all are up at the end. Every key
    /// and modifier is in `held`, so an interrupt (`releaseAll`) leaves nothing down. A chunk
    /// of keys takes about half a second, so the focus is checked before every key, not only
    /// before the chunk: at most the key in flight goes to a new place.
    private func typeKeys(_ steps: [TypingPlanner.Step], _ t: Token, focusCheck: (@Sendable () async -> Bool)?) async throws {
        var mods: KeyModifiers = []
        for (i, step) in steps.enumerated() {
            if i > 0 {
                try await pause(configuration.typingKeyInterval, t)
                if let focusCheck, await !focusCheck() {
                    try setTypingModifiers([], &mods, t)
                    throw FocusMoved()
                }
            }
            switch step {
            case .unicode(let s):
                try setTypingModifiers([], &mods, t)
                try checkpoint(t)
                guard let down = factory.unicode(s, down: true), let up = factory.unicode(s, down: false) else {
                    throw HandsError.eventCreationFailed
                }
                guard send(down) else { throw HandsError.postFailed }
                guard send(up) else { throw HandsError.postFailed }
            case .stroke(let c, let stroke):
                try setTypingModifiers(stroke.modifiers, &mods, t)
                let flags = KeyCodes.flags(for: mods), text = String(c)
                if held.isHolding(key: stroke.keyCode) {
                    try post(factory.typed(stroke.keyCode, text: text, down: false, flags: flags), t)
                    held.release(key: stroke.keyCode)
                }
                try post(factory.typed(stroke.keyCode, text: text, down: true, flags: flags), t)
                held.press(key: stroke.keyCode)
                try await pause(configuration.pressDuration, t)
                try post(factory.typed(stroke.keyCode, text: text, down: false, flags: flags), t)
                held.release(key: stroke.keyCode)
            }
        }
        try setTypingModifiers([], &mods, t)
    }

    /// Moves the modifiers typing holds from `have` to `want`: ups first, then downs.
    private func setTypingModifiers(_ want: KeyModifiers, _ have: inout KeyModifiers, _ t: Token) throws {
        for (flag, name) in KeyCodes.modifierKeys.reversed() where have.contains(flag) && !want.contains(flag) {
            have.remove(flag)
            try post(factory.modifier(name, flags: KeyCodes.flags(for: have)), t)
            held.release(modifier: name)
        }
        for (flag, name) in KeyCodes.modifierKeys where want.contains(flag) && !have.contains(flag) {
            have.insert(flag)
            try post(factory.modifier(name, flags: KeyCodes.flags(for: have)), t)
            held.press(modifier: name)
        }
    }

    private func run(_ steps: [KeyStep], _ t: Token) async throws {
        for step in steps {
            switch step {
            case let .modifier(k, down, flags):
                try post(factory.modifier(k, flags: flags), t)
                if down { held.press(modifier: k) } else { held.release(modifier: k) }
            case let .key(code, down, flags):
                if down {
                    try keyDown(code, flags: flags, t)
                } else {
                    try await pause(configuration.pressDuration, t)
                    try post(factory.key(code, down: false, flags: flags), t)
                    held.release(key: code)
                }
            case .text(let s):
                try await typeText(s, t)
            }
        }
    }

    /// Presses a key. If `hold` already holds it, it is let up first, so every down
    /// keeps exactly one matching up.
    private func keyDown(_ code: CGKeyCode, flags: CGEventFlags, _ t: Token) throws {
        if held.isHolding(key: code) {
            try post(factory.key(code, down: false, flags: flags), t)
            held.release(key: code)
        }
        try post(factory.key(code, down: true, flags: flags), t)
        held.press(key: code)
    }

    private func holdKey(_ key: Key, _ t: Token) async throws {
        switch key {
        case .named(let k) where k.modifier != nil:
            guard !held.isHolding(modifier: k) else { return }
            var mods = held.modifierSet
            mods.insert(k.modifier!)
            try post(factory.modifier(k, flags: KeyCodes.flags(for: mods)), t)
            held.press(modifier: k)
        default:
            let (code, extra) = try await keyCode(for: key)
            guard !held.isHolding(key: code) else { return }
            try post(factory.key(code, down: true, flags: held.flags.union(extra)), t)
            held.press(key: code)
        }
    }

    private func releaseKey(_ key: Key, _ t: Token) async throws {
        switch key {
        case .named(let k) where k.modifier != nil:
            guard held.isHolding(modifier: k) else { return }
            held.release(modifier: k)
            try post(factory.modifier(k, flags: held.flags), t)
        default:
            let (code, extra) = try await keyCode(for: key)
            guard held.isHolding(key: code) else { return }
            try post(factory.key(code, down: false, flags: held.flags.union(extra)), t)
            held.release(key: code)
        }
    }

    private func keyCode(for key: Key) async throws -> (CGKeyCode, CGEventFlags) {
        switch key {
        case .named(let k):
            return (KeyCodes.code(for: k), KeyCodes.implicitFlags(for: k))
        case .character(let c):
            guard let s = await layouts.layout().stroke(for: c) else { throw HandsError.unmappableKey(String(c)) }
            return (s.keyCode, [])
        }
    }
}
