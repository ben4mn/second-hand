import SecondHandCore
import SecondHandProtocol
import SecondHandSafety

/// A model session for one role plus the config to start it with.
public struct RoleSession: Sendable {
    public var session: any ModelSession
    public var config: SessionConfig

    public init(session: any ModelSession, config: SessionConfig) {
        self.session = session
        self.config = config
    }
}

/// Start and shutdown hooks for the concrete components. Every hook may throw; the
/// session records the error and carries on with the rest of the teardown.
public struct ComponentLifecycle: Sendable {
    /// Starts the screen stream.
    public var startCapture: @Sendable () async throws -> Void
    /// Releases every held key and button and stops watching the user's input.
    public var releaseInput: @Sendable () async throws -> Void
    /// Hides the overlay (cursor and marks).
    public var hideOverlay: @Sendable () async throws -> Void
    /// Stops the screen stream.
    public var stopCapture: @Sendable () async throws -> Void
    /// Flushes and closes the audit log.
    public var closeAudit: @Sendable () async throws -> Void

    public init(startCapture: @escaping @Sendable () async throws -> Void = {},
                releaseInput: @escaping @Sendable () async throws -> Void = {},
                hideOverlay: @escaping @Sendable () async throws -> Void = {},
                stopCapture: @escaping @Sendable () async throws -> Void = {},
                closeAudit: @escaping @Sendable () async throws -> Void = {}) {
        self.startCapture = startCapture
        self.releaseInput = releaseInput
        self.hideOverlay = hideOverlay
        self.stopCapture = stopCapture
        self.closeAudit = closeAudit
    }
}

/// Everything one run needs. `LiveEnvironment` builds the real thing (ScreenCaptureKit,
/// CGEvents, the overlay, provider clients); tests build it from fakes.
public struct SessionComponents: Sendable {
    public var frames: any FrameSource
    public var executor: any ActionExecutor
    public var overlay: any OverlayRenderer
    public var context: (any ActionContextProvider)?
    public var safety: any SafetyPolicy
    public var audit: (any AuditSink)?
    public var clock: any TimeSource
    /// `.actor` is required. Other roles are optional; a missing role falls back to the actor.
    public var sessions: [ModelRole: RoleSession]
    public var lifecycle: ComponentLifecycle
    /// The real screen and input (`LiveEnvironment`): such a run must have a source of
    /// element identities (`TargetIdentifying`) to compare keyboard focus with, or it does
    /// not start. Scripted and test runs leave it false.
    public var live = false
    /// The name of the running app with a bundle id, nil when none runs (or for Second
    /// Hand itself). A pause because another app came to the front names the app the agent
    /// was working in with it. Nil: the pause says "the app the agent was working in".
    public var appName: (@Sendable (String) -> String?)?
    /// The element list of the front window, for the actor's turns and `click eN`
    /// (`AXElementSource` in a live run). Nil: no list, and a click by id is not run.
    public var elements: (any ElementSource)?

    public init(frames: any FrameSource, executor: any ActionExecutor, overlay: any OverlayRenderer,
                context: (any ActionContextProvider)? = nil, safety: any SafetyPolicy, audit: (any AuditSink)? = nil,
                clock: any TimeSource = SystemTimeSource(), sessions: [ModelRole: RoleSession],
                lifecycle: ComponentLifecycle = ComponentLifecycle(), elements: (any ElementSource)? = nil) {
        self.frames = frames
        self.executor = executor
        self.overlay = overlay
        self.context = context
        self.safety = safety
        self.audit = audit
        self.clock = clock
        self.sessions = sessions
        self.lifecycle = lifecycle
        self.elements = elements
    }
}

/// Builds the components for a run. Called once per `Session.run`, after the
/// readiness gate, so a blocked setup never touches the screen or the keyboard.
public protocol SessionEnvironment: Sendable {
    func makeComponents(for setup: ModelSetup) async throws -> SessionComponents
}

/// An error with a message meant for the user.
public struct RuntimeError: Error, Hashable, Sendable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}
