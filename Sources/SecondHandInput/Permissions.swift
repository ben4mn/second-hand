import ApplicationServices
import CoreGraphics
import SecondHandCore

/// Errors Hands reports. Permission problems are always surfaced, never swallowed.
public enum HandsError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Posting events and reading the AX tree need Accessibility.
    case accessibilityNotGranted
    /// The listen-only event tap needs Input Monitoring.
    case inputMonitoringNotGranted
    /// The event tap could not be created even though permission looks granted.
    case eventTapUnavailable
    /// A chord character has no key on the current layout.
    case unmappableKey(String)
    /// `CGEvent` creation returned nil.
    case eventCreationFailed
    /// The sink refused an event.
    case postFailed
    /// A mouse button is already held by `hold mouse`.
    case buttonHeld(MouseButton)

    public var description: String {
        switch self {
        case .accessibilityNotGranted:
            "Accessibility permission is not granted: Second Hand cannot send input. Enable it in System Settings > Privacy & Security > Accessibility."
        case .inputMonitoringNotGranted:
            "Input Monitoring permission is not granted: Second Hand cannot see your input, so it cannot stop when you take over. Enable it in System Settings > Privacy & Security > Input Monitoring."
        case .eventTapUnavailable: "the input event tap could not be created"
        case .unmappableKey(let k): "no key for \"\(k)\" on the current keyboard layout"
        case .eventCreationFailed: "could not create the input event"
        case .postFailed: "could not post the input event"
        case .buttonHeld(let b): "the \(b.rawValue) mouse button is held; release it first"
        }
    }
}

/// What Hands needs from the system's privacy settings.
public protocol HandsPermissionChecking: Sendable {
    /// Accessibility (post events, read AX).
    var accessibilityGranted: Bool { get }
    /// Input Monitoring (listen-only event tap).
    var inputMonitoringGranted: Bool { get }
}

/// Reads the real permission state. Read-only: never prompts.
public struct SystemHandsPermissions: HandsPermissionChecking {
    public init() {}
    public var accessibilityGranted: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }
    public var inputMonitoringGranted: Bool { CGPreflightListenEventAccess() }
}

/// Fixed answers, for tests.
public struct StaticHandsPermissions: HandsPermissionChecking {
    public var accessibilityGranted: Bool
    public var inputMonitoringGranted: Bool
    public init(accessibility: Bool, inputMonitoring: Bool) {
        accessibilityGranted = accessibility
        inputMonitoringGranted = inputMonitoring
    }
}

extension HandsPermissionChecking {
    /// Throws the first missing permission.
    public func verify() throws(HandsError) {
        guard accessibilityGranted else { throw .accessibilityNotGranted }
        guard inputMonitoringGranted else { throw .inputMonitoringNotGranted }
    }
}
