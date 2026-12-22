import CoreGraphics
import Testing
import SecondHandCore
@testable import SecondHandInput

/// A desktop of windows (front to back) and an element per lookup, for the owner fields.
private struct WindowsAX: AXBackend {
    var front = "com.apple.TextEdit"
    var windows: [(owner: String, frame: CGRect)] = []
    var pointer: CGPoint?
    var atPoint: AXElementInfo?
    var focused: AXElementInfo?

    func frontmostBundleID() -> String? { front }
    func element(at point: CGPoint) -> AXElementInfo? { atPoint }
    func focusedElement() -> AXElementInfo? { focused }
    func pointerLocation() -> CGPoint? { pointer }
    func windowOwners(holding point: CGPoint?) -> [String] {
        windows.filter { point.map($0.frame.contains) ?? true }.map(\.owner)
    }
}

private let prompt = (owner: "com.apple.UserNotificationCenter", frame: CGRect(x: 100, y: 100, width: 200, height: 100))
private let editor = (owner: "com.apple.TextEdit", frame: CGRect(x: 0, y: 0, width: 800, height: 600))

@Suite struct PromptOwnerTests {
    @Test func aPointNamesEveryWindowThereAndTheElementsApp() async {
        let ax = WindowsAX(windows: [prompt, editor], atPoint: AXElementInfo(role: "AXButton", title: "Allow", ownerBundleID: "com.apple.UserNotificationCenter"))
        let over = await AXContextProvider(backend: ax).context(at: CGPoint(x: 150, y: 150))
        #expect(over.pointerOwnerBundleIDs == ["com.apple.UserNotificationCenter", "com.apple.TextEdit"], "each app once, front first")
        #expect(over.keyboardOwnerBundleIDs.isEmpty, "a point is a pointer lookup")
        let beside = await AXContextProvider(backend: WindowsAX(windows: [prompt, editor])).context(at: CGPoint(x: 500, y: 500))
        #expect(beside.pointerOwnerBundleIDs == ["com.apple.TextEdit"])
    }

    @Test func withoutAPointThePointerAndTheFocus() async {
        // Focus read: its app only. The pointer's windows are for a click without a point.
        let ax = WindowsAX(windows: [prompt, editor], pointer: CGPoint(x: 150, y: 150),
                           focused: AXElementInfo(role: "AXTextArea", ownerBundleID: "com.apple.TextEdit"))
        let c = await AXContextProvider(backend: ax).context(at: nil)
        #expect(c.keyboardOwnerBundleIDs == ["com.apple.TextEdit"])
        #expect(c.pointerOwnerBundleIDs == ["com.apple.UserNotificationCenter", "com.apple.TextEdit"])
        #expect(c.targetAXRole == "AXTextArea")
        // Focus unknown: any app with a window on screen could have it.
        var unknown = ax
        unknown.focused = nil
        unknown.pointer = nil
        let u = await AXContextProvider(backend: unknown).context(at: nil)
        #expect(u.keyboardOwnerBundleIDs == ["com.apple.UserNotificationCenter", "com.apple.TextEdit"])
        #expect(u.pointerOwnerBundleIDs.isEmpty)
    }

    /// M2: what the input reaches first: the element's app, then the app of the topmost window
    /// holding the point; windows further down are left out.
    @Test func theTargetsAreTheElementAndTheTopmostWindowOnly() async {
        let terminal = (owner: "com.apple.Terminal", frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let ax = WindowsAX(windows: [editor, terminal], atPoint: AXElementInfo(role: "AXTextArea", ownerBundleID: "com.apple.TextEdit"))
        let c = await AXContextProvider(backend: ax).context(at: CGPoint(x: 150, y: 150))
        #expect(c.pointerTargetBundleIDs == ["com.apple.TextEdit"], "the terminal under the editor does not count")
        #expect(c.pointerOwnerBundleIDs == ["com.apple.TextEdit", "com.apple.Terminal"], "the prompt rule still sees every window")
        var panel = ax
        panel.atPoint = AXElementInfo(role: "AXButton", ownerBundleID: "com.1password.1password")
        #expect(await AXContextProvider(backend: panel).context(at: CGPoint(x: 150, y: 150)).pointerTargetBundleIDs
            == ["com.1password.1password", "com.apple.TextEdit"], "the element's app first")
        // Without a point: the topmost window under the pointer, and the focused element's app.
        let noPoint = WindowsAX(windows: [terminal, editor], pointer: CGPoint(x: 10, y: 10),
                                focused: AXElementInfo(role: "AXTextArea", ownerBundleID: "com.apple.TextEdit"))
        let n = await AXContextProvider(backend: noPoint).context(at: nil)
        #expect(n.pointerTargetBundleIDs == ["com.apple.Terminal"])
        #expect(n.keyboardTargetBundleID == "com.apple.TextEdit")
        var unknown = noPoint
        unknown.focused = nil
        #expect(await AXContextProvider(backend: unknown).context(at: nil).keyboardTargetBundleID == nil, "not known: not guessed")
    }

    @Test func theSystemBackendReadsOwnersWithoutSideEffects() {
        // Reads the window list only; Second Hand's own windows never count.
        let ax = SystemAXBackend()
        _ = ax.windowOwners(holding: CGPoint(x: -100_000, y: -100_000))
        _ = ax.windowOwners(holding: nil)
        _ = ax.pointerLocation()
        #expect(SystemAXBackend.bundleID(of: 1) == nil, "launchd lies in no bundle")
        #expect(SystemAXBackend.bundleID(of: -1) == nil)
    }
}
