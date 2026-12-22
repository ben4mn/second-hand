import AppKit
import ApplicationServices

/// The app in front, read live: the Accessibility focused application (where keyboard input
/// goes, the same source as the keyboard focus), and only when that cannot be read the
/// workspace's frontmost app. The workspace's value is updated by notifications on the main
/// run loop, so in a command-line process it can lag for a long time or never change: live,
/// after `open-app` the focus was in the new app while that value still named the old one,
/// and every later command of the turn was held back.
public struct FrontAppReader: Sendable {
    /// The Accessibility focused application's pid; nil when it cannot be read.
    public var accessibility: @Sendable () -> pid_t?
    /// The workspace's frontmost app's pid (the fallback).
    public var workspace: @Sendable () -> pid_t?

    public init(accessibility: @escaping @Sendable () -> pid_t?, workspace: @escaping @Sendable () -> pid_t?) {
        self.accessibility = accessibility
        self.workspace = workspace
    }

    /// The reader on the live system.
    public static let live = FrontAppReader(accessibility: { focusedApplicationPID() },
                                            workspace: { NSWorkspace.shared.frontmostApplication?.processIdentifier })

    /// The app in front's pid: Accessibility's answer, else the workspace's.
    public func pid() -> pid_t? {
        if let p = accessibility(), p > 0 { return p }
        return workspace()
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
