import AppKit
import ApplicationServices

/// The app in front, read live: the Accessibility focused application (where keyboard input
/// goes, the same source as the keyboard focus), and only when that cannot be read the
/// workspace's frontmost app. The workspace's value is updated by notifications on the main
/// run loop, so in a command-line process it can lag for a long time or never change: live,
/// after `open-app` the focus was in the new app while that value still named the old one,
/// and every later command of the turn was held back.
///
/// Second Hand's own process is not the app in front while the workspace names another: a
/// non-activating panel (the command bar, the HUD) can hold key focus while another app is in
/// front, and the safety policy must see that app (System Settings, say), not us. In the app
/// the workspace's value is current there, because its main run loop runs.
public struct FrontAppReader: Sendable {
    /// The Accessibility focused application's pid; nil when it cannot be read.
    public var accessibility: @Sendable () -> pid_t?
    /// The workspace's frontmost app's pid (the fallback).
    public var workspace: @Sendable () -> pid_t?
    /// This process.
    public var ownPID: pid_t

    public init(accessibility: @escaping @Sendable () -> pid_t?, workspace: @escaping @Sendable () -> pid_t?,
                ownPID: pid_t = ProcessInfo.processInfo.processIdentifier) {
        self.accessibility = accessibility
        self.workspace = workspace
        self.ownPID = ownPID
    }

    /// The reader on the live system.
    public static let live = FrontAppReader(accessibility: { focusedApplicationPID() },
                                            workspace: { NSWorkspace.shared.frontmostApplication?.processIdentifier })

    /// The app in front's pid: Accessibility's answer, else the workspace's. When
    /// Accessibility names this process, the workspace's answer if it names another app; this
    /// process only when both name it.
    public func pid() -> pid_t? {
        let ax = accessibility().flatMap { $0 > 0 ? $0 : nil }
        if let ax, ax != ownPID { return ax }
        let ws = workspace().flatMap { $0 > 0 ? $0 : nil }
        if let ws, ws != ownPID { return ws }
        return ax ?? ws
    }

    /// The running app in front.
    public func app() -> NSRunningApplication? { pid().flatMap { NSRunningApplication(processIdentifier: $0) } }

    /// The system-wide focused application (`kAXFocusedApplicationAttribute`), within 0.25 s.
    public static func focusedApplicationPID() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        // swiftlint:disable:next force_cast (checked by type id)
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }
}
