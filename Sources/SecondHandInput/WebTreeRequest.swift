import ApplicationServices
import SecondHandCore
import Synchronization

// Chromium-based apps (browsers, Electron apps) often build the accessibility tree of their
// web content only when an assistive app asks for it. The element list asks them once per run
// (docs/hands.md, "The element list", "Web content").

/// Asks an app to build its full accessibility tree. The live one sets `AXManualAccessibility`
/// on the app's application element; tests fake it.
public protocol AccessibilityRequester: Sendable {
    func requestAccessibility(pid: Int32)
}

/// Sets `AXManualAccessibility` to true on the application element of process `pid`: the
/// switch Chromium-based apps read to build their web content's tree for an assistive app.
/// Apps that do not know it ignore it. It never sets `AXEnhancedUserInterface`, which also
/// changes how some apps animate and lay out their windows.
public struct ManualAccessibilityRequester: AccessibilityRequester {
    public static let attribute = "AXManualAccessibility"
    /// Seconds the app may take to answer.
    public let messagingTimeout: Float

    public init(messagingTimeout: Float = 0.15) {
        self.messagingTimeout = messagingTimeout
    }

    public func requestAccessibility(pid: Int32) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        _ = AXUIElementSetAttributeValue(app, Self.attribute as CFString, kCFBooleanTrue)
    }
}

/// When the element list asks an app for its web tree, and that it asks each app once. One per
/// element source, so once per pid per run.
public final class WebTreeRequests: Sendable {
    /// Fewer listed elements than this inside a web area: its tree was not built yet.
    public static let fewWebElements = 3

    /// `askAppsForAccessibility`: off, no app is ever asked.
    public let enabled: Bool
    private let requester: any AccessibilityRequester
    private let asked = Mutex(Set<Int32>())

    public init(enabled: Bool = true, requester: any AccessibilityRequester = ManualAccessibilityRequester()) {
        self.enabled = enabled
        self.requester = requester
    }

    /// True when a snapshot of app `pid` should lead to a request: asking is on, the walk read
    /// a web area and listed fewer than `fewWebElements` elements inside it, and the app was not
    /// asked before. A true answer marks the app asked.
    public func shouldAsk(pid: Int32, sawWebArea: Bool, webElements: Int) -> Bool {
        guard enabled, pid > 0, sawWebArea, webElements < Self.fewWebElements else { return false }
        return asked.withLock { $0.insert(pid).inserted }
    }

    /// Asks app `pid` (after `shouldAsk` said so) and logs it, with the pid only.
    public func ask(pid: Int32) {
        requester.requestAccessibility(pid: pid)
        Log.input.info("asked app \(pid) to build its web accessibility tree")
    }

    /// The apps asked so far.
    public var askedPIDs: Set<Int32> { asked.withLock { $0 } }
}
