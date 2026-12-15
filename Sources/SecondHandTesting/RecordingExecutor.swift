import SecondHandCore

/// An `ActionExecutor` that records every command instead of posting input.
/// Can simulate the user taking over.
public actor RecordingExecutor: ActionExecutor {
    /// One `execute` call.
    public struct Record: Hashable, Sendable {
        public let command: ParsedCommand
        public let mapper: CoordinateMapper
        public let receipt: Receipt
    }

    public nonisolated let userInterrupts: AsyncStream<UserInterrupt>
    private let interruptContinuation: AsyncStream<UserInterrupt>.Continuation
    private let clock: any TimeSource
    private let delay: Duration

    public private(set) var records: [Record] = []
    public private(set) var abortReasons: [String] = []
    /// True between `simulateInterrupt` and `clearInterrupt`: every command returns `.interrupted`.
    public private(set) var isInterrupted = false
    private var outcomes: [Int: ReceiptOutcome] = [:]
    private var interruptAtSeq: (Int, UserInterrupt.Kind)?

    /// - Parameter delay: simulated time each command takes.
    public init(clock: any TimeSource = SystemTimeSource(), delay: Duration = .zero) {
        self.clock = clock
        self.delay = delay
        (userInterrupts, interruptContinuation) = AsyncStream.makeStream()
    }

    /// The commands executed, in order.
    public var commands: [ParsedCommand] { records.map(\.command) }

    /// Forces the outcome for a sequence number.
    public func setOutcome(_ outcome: ReceiptOutcome, forSeq seq: Int) { outcomes[seq] = outcome }

    /// The user "takes over" now: publishes a `UserInterrupt` and fails later commands.
    public func simulateInterrupt(_ kind: UserInterrupt.Kind = .mouse) {
        isInterrupted = true
        interruptContinuation.yield(UserInterrupt(kind: kind, at: clock.now()))
    }

    /// Simulates the user taking over just before the command with `seq` runs.
    public func interrupt(beforeSeq seq: Int, kind: UserInterrupt.Kind = .mouse) {
        interruptAtSeq = (seq, kind)
    }

    /// Lets commands run again after an interrupt.
    public func clearInterrupt() { isInterrupted = false }

    public func execute(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        let start = clock.now()
        if let (seq, kind) = interruptAtSeq, seq == command.seq {
            interruptAtSeq = nil
            simulateInterrupt(kind)
        }
        var outcome = outcomes[command.seq] ?? .ok
        if isInterrupted {
            outcome = .interrupted
        } else if delay > .zero {
            try? await Task.sleep(for: delay)
        }
        let receipt = Receipt(seq: command.seq, outcome: outcome, startedAt: start, finishedAt: clock.now())
        records.append(Record(command: command, mapper: mapper, receipt: receipt))
        return receipt
    }

    public func abortAll(reason: String) async {
        abortReasons.append(reason)
    }
}

/// An `OverlayRenderer` that records what it was asked to draw.
public actor RecordingOverlay: OverlayRenderer {
    public private(set) var drawn: [ParsedCommand] = []
    public private(set) var intents: [ParsedCommand] = []
    public private(set) var clearCount = 0

    public init() {}

    public func draw(_ command: ParsedCommand, mapper: CoordinateMapper) async -> Receipt {
        drawn.append(command)
        let now = MonotonicInstant.now()
        return Receipt(seq: command.seq, outcome: .ok, startedAt: now, finishedAt: now)
    }

    public func showIntent(_ command: ParsedCommand, mapper: CoordinateMapper) async {
        intents.append(command)
    }

    public func clear() async { clearCount += 1 }
}
