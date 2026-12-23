import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol

// Voice routing: what an utterance does depends on whether a task runs and on what
// the agent is doing. See docs/ears.md.

/// How voice behaves.
public struct VoiceOptions: Hashable, Sendable, Codable {
    /// Start the task when the user stops talking (nothing running). Off: the text waits
    /// in the command bar for Run.
    public var runWhenUserStopsTalking: Bool
    /// Start while the user is still talking ("Start while I'm still talking"): the words so far
    /// go to the session (`VoiceTarget.hear`), which may open the app they name and send the
    /// request's first model turn on a stable draft; a setup with a planner plans on it. For the
    /// first request only with `runWhenUserStopsTalking` (a request that waits for Run opens
    /// nothing); a stable draft then still plans.
    public var planAhead: Bool

    public init(runWhenUserStopsTalking: Bool = true, planAhead: Bool = true) {
        self.runWhenUserStopsTalking = runWhenUserStopsTalking
        self.planAhead = planAhead
    }
}

/// Where the session voice talks to stands.
public enum VoiceMode: Hashable, Sendable {
    /// No task runs (a warm session may be ready).
    case idle
    /// A task runs and the agent loop is in this state.
    case running(AgentState)
    /// A session that stays open after `done` (`AgentSettings.staysOpenAfterDone`) runs, with
    /// the agent loop in this state. Routed as `running`, except while it waits for the next
    /// request (`UserWait.nextRequest`) and after the user took over (see `VoiceRouting`).
    case conversation(AgentState)
    /// The session ended; voice forgets it.
    case over

    /// The agent loop's state while a session runs (`running` or `conversation`); nil otherwise.
    public var agentState: AgentState? {
        switch self {
        case .running(let s), .conversation(let s): s
        case .idle, .over: nil
        }
    }
}

/// One thing to do about a voice event.
public enum VoiceAction: Hashable, Sendable {
    /// Start a task with this text.
    case startTask(String)
    /// The user talks over the agent: stop its input and listen.
    case bargeIn
    /// The utterance the agent is listening to ended.
    case finishSpeech(Utterance)
    /// Answer the agent's question.
    case answer(String)
    /// Stop the task.
    case stopTask
    /// Plan ahead for this draft task (a setup with a planner; nothing else starts early).
    case planAhead(String)
    /// The words so far of the request being spoken (`stable`: a stable draft): the session may
    /// start on them (`VoiceTarget.hear`). With nothing running, a session is got ready first
    /// for a stable draft, or for words that begin with a verb that opens an app.
    case earlyWords(String, stable: Bool)
    /// Pass this event's raw audio to the live model session.
    case pushAudio
    /// "Stop" or "cancel" with no task: forget the draft.
    case cancelDraft
    /// The user started talking while the session waits for the next request: not a
    /// barge-in; the idle limit holds until the utterance ends.
    case listenForRequest
    /// A stop command or the end words while the session waits for the next request: the
    /// conversation ends, as done.
    case endConversation
    /// The user spoke after taking over (paused) in a session that stays open: resume with
    /// these words as the user's new instruction.
    case resumeWith(String)
}

/// The routing rules, as a pure function.
public enum VoiceRouting {
    /// - No task: an utterance starts one (if `runWhenUserStopsTalking`); "stop" or
    ///   "cancel" forgets the draft; with `planAhead` the words so far and a stable draft go to
    ///   the session ready for it (`earlyWords`), and without `runWhenUserStopsTalking` a stable
    ///   draft only plans ahead.
    /// - A task runs: speech while the agent thinks or acts barges in, and the
    ///   utterance goes to the agent (noise included, so it resumes); an utterance
    ///   answers a question; confirmations are never given by voice; "stop" or "cancel"
    ///   stops the task in any state.
    /// - A live model session that takes audio hears the microphone itself: raw audio
    ///   goes to it and transcripts are captions only, apart from the local stop command.
    /// - A session that stays open after `done` (`conversation`), waiting for the next
    ///   request: speech start holds the idle limit (no barge-in); the end of an utterance
    ///   goes to the loop, which takes text as the next request and nothing as nothing said
    ///   (its idle limit starts again); a stop command or the end words ("that's all", "that
    ///   is all", "all done") end the conversation. With `planAhead`, the words so far and a
    ///   stable draft go to it (`earlyWords`), except in a live audio session. This also holds for a live audio session,
    ///   which is not in a turn then. Paused after the user took over: an utterance with words
    ///   resumes the run with them. Otherwise as `running`. Voice never approves a
    ///   confirmation.
    public static func actions(for event: VoiceEvent, mode: VoiceMode, liveAudio: Bool, options: VoiceOptions) -> [VoiceAction] {
        if case .conversation(let s) = mode {
            return conversationActions(for: event, state: s, liveAudio: liveAudio, options: options)
        }
        switch (event, mode) {
        case (.audio, .running):
            return liveAudio ? [.pushAudio] : []
        case (.speechStarted, .running(let s)):
            return !liveAudio && s.isActive ? [.bargeIn] : []
        case (.draft(let d), .idle), (.draft(let d), .over):
            return options.planAhead && options.runWhenUserStopsTalking && !d.isEmpty ? [.earlyWords(d.text, stable: false)] : []
        case (.stableDraft(let text), .idle), (.stableDraft(let text), .over):
            guard options.planAhead else { return [] }
            return options.runWhenUserStopsTalking ? [.earlyWords(text, stable: true)] : [.planAhead(text)]
        case (.utteranceEnded(let u), .idle), (.utteranceEnded(let u), .over):
            if u.isStopCommand { return [.cancelDraft] }
            if u.isEmpty || !options.runWhenUserStopsTalking { return [] }
            return [.startTask(u.text.trimmingCharacters(in: .whitespacesAndNewlines))]
        case (.utteranceEnded(let u), .running(let s)):
            if u.isStopCommand { return [.stopTask] }
            if liveAudio { return [] }
            switch s {
            case .thinking, .acting, .waitingForUser(.speech):
                return [.finishSpeech(u)]
            case .waitingForUser(.question):
                return u.isEmpty ? [] : [.answer(u.text.trimmingCharacters(in: .whitespacesAndNewlines))]
            case .waitingForUser(.confirmation), .waitingForUser(.nextRequest), .paused, .idle:
                return []
            }
        default:
            return []
        }
    }

    /// The rules for a session that stays open after `done` (`VoiceMode.conversation`).
    static func conversationActions(for event: VoiceEvent, state: AgentState, liveAudio: Bool, options: VoiceOptions) -> [VoiceAction] {
        switch (event, state) {
        case (.speechStarted, .waitingForUser(.nextRequest)):
            return [.listenForRequest]
        case (.draft(let d), .waitingForUser(.nextRequest)):
            return options.planAhead && !liveAudio && !d.isEmpty ? [.earlyWords(d.text, stable: false)] : []
        case (.stableDraft(let text), .waitingForUser(.nextRequest)):
            return options.planAhead && !liveAudio ? [.earlyWords(text, stable: true)] : []
        case (.utteranceEnded(let u), .waitingForUser(.nextRequest)):
            return AgentLoop.endsConversation(u) ? [.endConversation] : [.finishSpeech(u)]
        case (.utteranceEnded(let u), .paused(.userInterrupt(.mouse))), (.utteranceEnded(let u), .paused(.userInterrupt(.keyboard))):
            if u.isStopCommand { return [.stopTask] }
            return u.isEmpty || liveAudio ? [] : [.resumeWith(u.text.trimmingCharacters(in: .whitespacesAndNewlines))]
        default:
            return actions(for: event, mode: .running(state), liveAudio: liveAudio, options: options)
        }
    }
}

/// What voice drives: a session (running, or warm and waiting for its task).
/// `Session` implements it; tests fake it.
public protocol VoiceTarget: AnyObject, Sendable {
    func voiceMode() async -> VoiceMode
    /// True if the actor is a live session that takes microphone audio.
    func takesLiveAudio() async -> Bool
    func pushAudio(_ chunk: AudioChunk) async
    func userStartedSpeaking() async
    func userFinishedSpeaking(_ utterance: Utterance) async
    /// Plan ahead for a draft task (a warm session only).
    func prepare(draft: String) async
    /// The words so far of a request still being spoken (`stable`: a stable draft), before it
    /// starts: a warm session's first request, or the next request of a session waiting for it.
    /// The session may start on them (`AgentLoop.hearDraft`); a stable draft also plans ahead.
    func hear(draft: String, stable: Bool) async
    /// The question waiting for an answer now, nil when none is (a confirmation is
    /// never one: voice never approves).
    func pendingQuestionID() async -> PromptID?
    /// Answers the question `id`; ignored unless that question is the one pending
    /// (`AnswerResult.notPending`). Voice passes `.voice`.
    @discardableResult
    func answer(id: PromptID, text: String, source: AnswerSource) async -> AnswerResult
    /// Answers whatever question is pending. Kept for older callers; the controller
    /// answers by id.
    func answer(_ text: String) async
    func stop() async
    /// Ends a warm session that never ran.
    func discard() async
    /// Shows a voice event in the session's events (the HUD).
    func noteVoice(_ event: VoiceEvent) async
    /// Ends a conversation that waits for the next request (`VoiceAction.endConversation`).
    func endConversation() async
    /// Resumes a run paused after the user took over, with the user's words as the new
    /// instruction (`VoiceAction.resumeWith`).
    func resume(withSpeech text: String) async
}

extension VoiceTarget {
    /// A target that cannot start early: a stable draft plans ahead, and nothing else happens.
    public func hear(draft: String, stable: Bool) async {
        if stable { await prepare(draft: draft) }
    }

    /// A target without conversations: the end words stop it, as "stop" does.
    public func endConversation() async { await stop() }
    /// A target without conversations: nothing resumes by voice.
    public func resume(withSpeech text: String) async {}
}

/// What the app does for voice when no task runs.
public struct VoiceHooks: Sendable {
    /// The user finished an utterance: start a task with it.
    public var commit: @Sendable (String) async -> Void
    /// The same, with the utterance (its timing, for the timing log): used instead of `commit`
    /// when set.
    public var commitSpoken: (@Sendable (String, Utterance) async -> Void)?
    /// A session built ahead (components up, not running) to start in while the user
    /// talks, or nil (the setting is off, or the setup cannot run).
    public var warm: @Sendable () async -> (any VoiceTarget)?
    /// "Stop" or "cancel" with no task: clear the draft.
    public var cancelDraft: @Sendable () async -> Void

    public init(commit: @escaping @Sendable (String) async -> Void = { _ in },
                commitSpoken: (@Sendable (String, Utterance) async -> Void)? = nil,
                warm: @escaping @Sendable () async -> (any VoiceTarget)? = { nil },
                cancelDraft: @escaping @Sendable () async -> Void = {}) {
        self.commit = commit
        self.commitSpoken = commitSpoken
        self.warm = warm
        self.cancelDraft = cancelDraft
    }
}

/// Owns the voice source (microphone, transcriber, utterance tracker) and routes what
/// the user says: a new task when nothing runs, barge-in while the agent works, the words
/// of a request still being spoken to the session that will run it (an early start, a plan
/// ahead), raw audio to a live model session. Never logs audio or text.
public actor VoiceController {
    /// Voice events for the UI (everything but audio). Single consumer.
    public nonisolated let updates: AsyncStream<VoiceEvent>
    private nonisolated let updatesContinuation: AsyncStream<VoiceEvent>.Continuation
    public nonisolated let source: any VoiceSource
    public private(set) var options: VoiceOptions
    private let hooks: VoiceHooks
    private var target: (any VoiceTarget)?
    private var consumer: Task<Void, Never>?
    private var rawAudio = false
    /// The question that was waiting when the user started to speak: the utterance
    /// answers that one and no other (a question that replaced it is not answered).
    private var questionAtSpeechStart: PromptID?
    /// True while the microphone is on.
    public private(set) var isListening = false
    /// Events handled so far.
    public private(set) var handledCount = 0

    public init(source: any VoiceSource, options: VoiceOptions = VoiceOptions(), hooks: VoiceHooks = VoiceHooks()) {
        self.source = source
        self.options = options
        self.hooks = hooks
        (updates, updatesContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    public func setOptions(_ options: VoiceOptions) { self.options = options }

    /// The session voice talks to (the running task), or nil.
    public func attach(_ target: (any VoiceTarget)?) async {
        startConsuming()
        self.target = target
        await refreshRawAudio()
    }

    public func checkAvailability() async -> VoiceAvailability {
        await source.checkAvailability()
    }

    /// Turns the microphone on (downloading the speech model first if needed).
    public func startListening() async {
        startConsuming()
        await source.startListening(rawAudio: rawAudio)
    }

    /// Turns the microphone off; an utterance in progress ends now.
    public func stopListening() async {
        await source.stopListening()
    }

    /// Stops listening, ends the source and `updates`.
    public func close() async {
        await source.close()
        await consumer?.value
        consumer = nil
        updatesContinuation.finish()
    }

    // MARK: - Routing

    private func startConsuming() {
        guard consumer == nil else { return }
        let events = source.events
        consumer = Task { [weak self] in
            for await e in events { await self?.handle(e) }
        }
    }

    private func handle(_ event: VoiceEvent) async {
        if !event.isAudio { updatesContinuation.yield(event) }
        if case .listening(let on) = event { isListening = on }
        var mode = VoiceMode.idle
        var live = false
        if let t = target {
            switch await t.voiceMode() {
            case .over:
                target = nil
                await refreshRawAudio()
            case let m:
                mode = m
                live = await t.takesLiveAudio()
            }
        }
        if mode.agentState != nil, !event.isAudio { await target?.noteVoice(event) }
        if case .speechStarted = event {
            if case .waitingForUser(.question)? = mode.agentState {
                questionAtSpeechStart = await target?.pendingQuestionID()
            } else {
                questionAtSpeechStart = nil
            }
        }
        for action in VoiceRouting.actions(for: event, mode: mode, liveAudio: live, options: options) {
            await apply(action, event)
        }
        handledCount += 1
    }

    private func apply(_ action: VoiceAction, _ event: VoiceEvent) async {
        switch action {
        case .pushAudio:
            if case .audio(let chunk) = event { await target?.pushAudio(chunk) }
        case .bargeIn, .listenForRequest:
            await target?.userStartedSpeaking()
        case .endConversation:
            await target?.endConversation()
        case .resumeWith(let text):
            await target?.resume(withSpeech: text)
        case .finishSpeech(let u):
            await target?.userFinishedSpeaking(u)
        case .answer(let text):
            // Only the question on screen when the user began to speak; never a confirmation.
            guard let id = questionAtSpeechStart else { break }
            questionAtSpeechStart = nil
            await target?.answer(id: id, text: text, source: .voice)
        case .stopTask:
            await target?.stop()
        case .planAhead(let draft):
            if target == nil, let warm = await hooks.warm() {
                target = warm
                await refreshRawAudio()
            }
            await target?.prepare(draft: draft)
        case .earlyWords(let text, let stable):
            if target == nil {
                // A session is got ready for a pause, or for words that will name an app to open.
                guard stable || EarlyStart.mayOpenApp(text), let warm = await hooks.warm() else { break }
                target = warm
                await refreshRawAudio()
            }
            await target?.hear(draft: text, stable: stable)
        case .startTask(let text):
            if let spoken = hooks.commitSpoken, case .utteranceEnded(let u) = event {
                await spoken(text, u)
            } else {
                await hooks.commit(text)
            }
        case .cancelDraft:
            if let t = target, await t.voiceMode() == .idle {
                target = nil
                await t.discard()
                await refreshRawAudio()
            }
            await hooks.cancelDraft()
        }
    }

    /// Raw PCM flows only while the session voice talks to takes live audio.
    private func refreshRawAudio() async {
        let want = await target?.takesLiveAudio() ?? false
        guard want != rawAudio else { return }
        rawAudio = want
        await source.setRawAudio(want)
    }
}
