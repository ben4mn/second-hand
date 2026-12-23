import SecondHandCore
import SecondHandProtocol
import SecondHandSafety

/// One step of a scripted model turn: an event emitted after a delay.
public struct ScriptStep: Sendable {
    public let event: ModelEvent
    public let delay: Duration

    public init(_ event: ModelEvent, after delay: Duration = .zero) {
        self.event = event
        self.delay = delay
    }

    public static func action(_ text: String, after delay: Duration = .zero) -> ScriptStep {
        ScriptStep(.actionText(text), after: delay)
    }

    public static func text(_ text: String, after delay: Duration = .zero) -> ScriptStep {
        ScriptStep(.textDelta(text), after: delay)
    }

    /// Splits `text` into `actionText` chunks of `size` characters, each `delay` apart.
    public static func chunked(_ text: String, size: Int, delay: Duration) -> [ScriptStep] {
        var steps: [ScriptStep] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            steps.append(.action(String(rest.prefix(size)), after: delay))
            rest = rest.dropFirst(size)
        }
        return steps
    }
}

/// A `ModelSession` that replays canned turns. Each `send` plays the next turn's
/// steps, then emits `.turnFinished`. Records everything it was sent, and what its history
/// holds after turns taken back (`TurnRetracting`).
public actor ScriptedModelSession: LiveModelSession, TurnRetracting {
    public nonisolated let capabilities: ProviderCapabilities
    public nonisolated let events: AsyncStream<ModelEvent>
    private let continuation: AsyncStream<ModelEvent>.Continuation

    private var turns: [[ScriptStep]]
    private var playback: Task<Void, Never>?
    public private(set) var config: SessionConfig?
    public private(set) var sentInputs: [TurnInput] = []
    public private(set) var pushedFrames: [SentFrame] = []
    public private(set) var pushedAudio: [AudioChunk] = []
    /// When each `.turnFinished` was emitted.
    public private(set) var turnFinishedAt: [MonotonicInstant] = []
    public private(set) var interruptCount = 0
    public private(set) var isClosed = false
    /// The inputs of the turns the session remembers: every `send` but those taken back.
    public private(set) var history: [TurnInput] = []
    /// Turns taken back (`retractTurn` with a turn to take back).
    public private(set) var retractCount = 0
    private var retractable = false
    private var turnOpen = false

    public enum ScriptError: Error, Hashable, Sendable { case notStarted, closed }

    public init(turns: [[ScriptStep]], capabilities: ProviderCapabilities = ProviderCapabilities()) {
        self.turns = turns
        self.capabilities = capabilities
        (events, continuation) = AsyncStream.makeStream()
    }

    public func start(_ config: SessionConfig) async throws {
        guard !isClosed else { throw ScriptError.closed }
        self.config = config
    }

    public func send(_ input: TurnInput) async throws {
        guard !isClosed else { throw ScriptError.closed }
        guard config != nil else { throw ScriptError.notStarted }
        sentInputs.append(input)
        history.append(input)
        retractable = true
        turnOpen = true
        let steps = turns.isEmpty ? [] : turns.removeFirst()
        playback = Task { await self.play(steps) }
    }

    private func play(_ steps: [ScriptStep]) async {
        var outputChars = 0
        for step in steps {
            if step.delay > .zero { try? await Task.sleep(for: step.delay) }
            if Task.isCancelled { return }
            if case .actionText(let t) = step.event { outputChars += t.count }
            continuation.yield(step.event)
        }
        finishTurn(.completed, outputTokens: outputChars / 4)
    }

    private func finishTurn(_ reason: StopReason, outputTokens: Int) {
        turnOpen = false
        turnFinishedAt.append(.now())
        continuation.yield(.turnFinished(TokenUsage(inputTokens: 0, outputTokens: outputTokens), reason))
    }

    /// Waits until the current turn's playback ends.
    public func waitForPlayback() async { await playback?.value }

    public func interrupt() async {
        interruptCount += 1
        guard let p = playback else { return }
        playback = nil
        p.cancel()
        finishTurn(.interrupted, outputTokens: 0)
    }

    /// Takes back the newest turn: an open one ends as interrupted, and its input leaves
    /// `history`. Nothing to take back: nothing happens.
    public func retractTurn() async {
        guard retractable else { return }
        retractable = false
        retractCount += 1
        history.removeLast()
        if turnOpen, let p = playback {
            playback = nil
            p.cancel()
            finishTurn(.interrupted, outputTokens: 0)
        }
    }

    public func close() async {
        playback?.cancel()
        playback = nil
        isClosed = true
        continuation.finish()
    }

    public func pushFrame(_ frame: SentFrame) async { pushedFrames.append(frame) }
    public func pushAudio(_ pcm: AudioChunk) async { pushedAudio.append(pcm) }
}

/// A `SafetyPolicy` that allows everything. Tests only.
public struct AllowAllPolicy: SafetyPolicy {
    public init() {}
    public func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict { .allow }
}
