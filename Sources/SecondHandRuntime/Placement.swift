import CoreGraphics

/// The display a run captures, so the command bar and the HUD open on the screen the
/// agent is looking at. That is not always the screen with keyboard focus.
public enum CapturedDisplay {
    /// The configured display, else the main display (the one with the menu bar),
    /// the same choice the capture stream makes.
    public static func id(configured: CGDirectDisplayID?) -> CGDirectDisplayID {
        configured ?? CGMainDisplayID()
    }

    /// The display a run with `configuration` captures.
    public static func id(for configuration: LiveConfiguration) -> CGDirectDisplayID {
        id(configured: configuration.capture.displayID)
    }

    /// The screen showing `target`, else the first screen.
    public static func pick<Screen>(_ screens: [Screen], target: CGDirectDisplayID, id: (Screen) -> CGDirectDisplayID?) -> Screen? {
        screens.first { id($0) == target } ?? screens.first
    }
}

/// Where the floating panels sit in a screen's visible frame (AppKit coordinates,
/// origin bottom left).
public enum PanelPlacement {
    /// The command bar: centered, its top 28% of the way down.
    public static func commandBar(in visible: CGRect, size: CGSize) -> CGPoint {
        CGPoint(x: visible.midX - size.width / 2, y: visible.maxY - visible.height * 0.28 - size.height)
    }

    /// The HUD pill: centered, just under the menu bar.
    public static func hud(in visible: CGRect, size: CGSize) -> CGPoint {
        CGPoint(x: visible.midX - size.width / 2, y: visible.maxY - 10 - size.height)
    }
}
