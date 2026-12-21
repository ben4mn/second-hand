import AppKit
import SecondHandRuntime

/// The one place the app refuses the agent's own input. Capture leaves this app's
/// windows out, so the model never sees the HUD, the command bar or Settings, but its
/// clicks, keys and scrolls would still land on them. Every event the agent posted
/// (it carries Hands' tag) is dropped here, before any window, menu or key equivalent
/// sees it. `FloatingPanel.sendEvent` applies the same rule as a second layer.
@MainActor
final class AgentInputGuard {
    static let shared = AgentInputGuard()

    /// Mouse moves, drags and presses delivered to this app, and whether the agent
    /// posted them (the HUD pill decides from these whether to take the mouse).
    var onPointer: ((_ isOurs: Bool) -> Void)?

    private var monitor: Any?

    static let inputEvents: NSEvent.EventTypeMask = [
        .keyDown, .keyUp, .flagsChanged, .scrollWheel, .mouseMoved,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]

    static let pointerEvents: Set<NSEvent.EventType> = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .rightMouseDown, .otherMouseDown,
    ]

    /// Installs the monitor. Call first at launch, before any other event monitor.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: Self.inputEvents) { [weak self] event in
            let ours = SyntheticInput.refuses(event.cgEvent)
            if Self.pointerEvents.contains(event.type) { self?.onPointer?(ours) }
            return ours ? nil : event
        }
    }
}
