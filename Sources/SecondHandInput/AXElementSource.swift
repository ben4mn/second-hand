import AppKit
import ApplicationServices
import Foundation
import SecondHandCore
import Synchronization

/// Reads the element list from the Accessibility API: the frontmost app's focused window,
/// plus an open menu, sheet, dialog or popover of that app (docs/hands.md, "The element list").
///
/// - Off the main thread, on its own queue.
/// - A breadth-first walk (`ElementWalker`; the inside of long lists last) with batched reads
///   (`AXUIElementCopyMultipleAttributeValues`) and a messaging timeout of at most 0.15 s on
///   every element, so a slow app cannot hang it. It stops at the time budget or at twice the
///   element cap, cuts to the cap by rank (the focused element, places to type, controls, then
///   rows and long lists' content) and says the list is `truncated` when anything was left out;
///   it never makes a call after the budget is spent, so it blocks at most the budget plus one
///   call.
/// - It reads, and never reads a password field's value. One write, behind
///   `askAppsForAccessibility`: when a window shows a web area with fewer than 3 listed elements
///   inside it, it sets `AXManualAccessibility` on that app (once per app, after the snapshot is
///   returned), so a Chromium-based app builds its web tree for the next snapshot
///   (`WebTreeRequests`). It never sets `AXEnhancedUserInterface`.
public final class AXElementSource: ElementSource {
    /// Seconds an app may take to answer one call.
    public let messagingTimeout: Float
    /// Rows of lists and tables kept at most.
    public let maxRows: Int
    /// Which apps were asked for their web tree, and whether asking is on.
    public let webTree: WebTreeRequests
    /// The app whose window is listed: the app in front, read live (`FrontAppReader`).
    public let frontApp: FrontAppReader
    private let queue = DispatchQueue(label: "secondhand.elements", qos: .userInitiated)
    private let state = Mutex(State())

    private struct State {
        var serial: UInt64 = 0
        /// The elements of the newest snapshots, by id, for `locate`.
        var recent: [(serial: UInt64, refs: [ElementID: AXRef])] = []
    }

    /// Snapshots whose elements `locate` can still find.
    static let keptSnapshots = 4

    /// `askAppsForAccessibility` off: it never writes to another app (the `secondhand elements`
    /// command reads only).
    public init(messagingTimeout: Float = 0.15, maxRows: Int = ElementSnapshotDefaults.maxRows, askAppsForAccessibility: Bool = true,
                requester: any AccessibilityRequester = ManualAccessibilityRequester(), frontApp: FrontAppReader = .live) {
        self.frontApp = frontApp
        self.messagingTimeout = min(max(messagingTimeout, 0.01), 0.15)
        self.maxRows = maxRows
        webTree = WebTreeRequests(enabled: askAppsForAccessibility, requester: requester)
    }

    public func snapshot(budgetMs: Int, maxElements: Int) async -> ElementSnapshot? {
        await withCheckedContinuation { (c: CheckedContinuation<ElementSnapshot?, Never>) in
            queue.async {
                let (snapshot, ask) = self.read(budgetMs: budgetMs, maxElements: maxElements)
                c.resume(returning: snapshot)
                // After the snapshot is handed back, so the turn never waits for it.
                if let ask { self.webTree.ask(pid: ask) }
            }
        }
    }

    public func locate(_ id: ElementID, in snapshot: ElementSnapshot) async -> Result<CGRect, ElementMiss> {
        guard snapshot.element(id) != nil else { return .failure(.notListed) }
        let ref = state.withLock { s in s.recent.first { $0.serial == snapshot.serial }?.refs[id] }
        guard let ref else { return .failure(.gone) }
        return await withCheckedContinuation { (c: CheckedContinuation<Result<CGRect, ElementMiss>, Never>) in
            queue.async { c.resume(returning: self.find(ref.element)) }
        }
    }

    // MARK: Reading

    /// The snapshot, and the app to ask for its web tree afterwards, if any.
    private func read(budgetMs: Int, maxElements: Int) -> (ElementSnapshot?, ask: Int32?) {
        let start = MonotonicInstant.now()
        guard AXIsProcessTrusted(), let pid = frontApp.pid(), let front = NSRunningApplication(processIdentifier: pid) else { return (nil, nil) }
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return (nil, nil) }
        let tree = AXTree(timeout: messagingTimeout)
        let screens = Self.screens()
        let deadline = start.nanoseconds &+ UInt64(max(0, budgetMs)) * 1_000_000
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        guard let plan = Self.roots(app: app, tree: tree, screens: screens, deadline: deadline) else { return (nil, nil) }
        let roots = plan.roots

        var walker = ElementWalker(tree: tree, screens: screens, now: { MonotonicInstant.now().nanoseconds }, deadline: deadline,
                                   maxElements: max(0, maxElements), maxRows: maxRows)
        walker.focused = plan.focused
        let walk = walker.run(roots)
        let (found, truncated) = (walk.found, walk.truncated)
        let ask = webTree.shouldAsk(pid: pid, sawWebArea: walk.sawWebArea, webElements: walk.webElements) ? pid : nil
        // Roots in order (an open menu, a dialog or popover, then the window), each in reading order.
        var ordered: [ElementWalker<AXTree>.Found] = []
        for r in roots.indices {
            let mine = found.filter { $0.root == r }
            ordered += ElementRules.readingOrder(mine.map(\.frame)).map { mine[$0] }
        }
        var refs: [ElementID: AXRef] = [:]
        let elements = ordered.enumerated().map { n, f in
            let id = ElementID(n + 1)
            refs[id] = AXRef(f.node)
            return ScreenElement(id: id, role: f.role, label: f.label, frame: f.frame, enabled: f.enabled)
        }
        let serial = state.withLock { s in
            s.serial &+= 1
            s.recent.append((s.serial, refs))
            if s.recent.count > Self.keptSnapshots { s.recent.removeFirst(s.recent.count - Self.keptSnapshots) }
            return s.serial
        }
        let name = front.localizedName ?? front.bundleIdentifier ?? "the app"
        let elapsed = MonotonicInstant.now().seconds(since: start) * 1000
        return (ElementSnapshot(serial: serial, pid: pid, appName: name, windowTitle: plan.windowTitle, elements: elements, truncated: truncated,
                                elapsedMs: elapsed, dropped: walk.dropped), ask)
    }

    /// What to walk: an open menu of the app alone (a click elsewhere only closes it); else
    /// the app's dialogs and popovers, then its focused window (or main window). Also the
    /// element with keyboard focus, read in the same call. Nil: no window.
    private static func roots(app: AXUIElement, tree: AXTree, screens: [CGRect], deadline: UInt64)
        -> (roots: [ElementWalker<AXTree>.Root], windowTitle: String?, focused: AXUIElement?)? {
        let attrs = [kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXChildrenAttribute, kAXMenuBarAttribute,
                     kAXFocusedUIElementAttribute] as [String]
        let v = AXTree.batch(app, attrs)
        guard let window = AXTree.element(v[0]) ?? AXTree.element(v[1]) else { return nil }
        let focused = AXTree.element(v[4])
        let windowFacts = tree.facts(window)
        let all = screens.reduce(CGRect.null) { $0.union($1) }
        func clip(_ f: ElementNodeFacts?) -> CGRect {
            guard let fr = f?.frame, fr.width > 0, fr.height > 0 else { return all }
            return fr
        }
        var menus: [ElementWalker<AXTree>.Root] = []
        var floating: [ElementWalker<AXTree>.Root] = []
        let menuBar = AXTree.element(v[3])
        // Open context menus and the app's other windows: dialogs and popovers.
        for child in AXTree.elements(v[2]).prefix(12) where !CFEqual(child, window) && !(menuBar.map { CFEqual(child, $0) } ?? false) {
            guard MonotonicInstant.now().nanoseconds < deadline, let f = tree.facts(child) else { continue }
            if f.role == "AXMenu" {
                menus.append(.init(node: child, clip: clip(f)))
            } else if f.role == "AXPopover" || ["AXDialog", "AXSystemDialog"].contains(f.subrole ?? "") {
                floating.append(.init(node: child, clip: clip(f)))
            }
        }
        // A menu open from the menu bar.
        if menus.isEmpty, let bar = menuBar, MonotonicInstant.now().nanoseconds < deadline {
            AXUIElementSetMessagingTimeout(bar, tree.timeout)
            for item in AXTree.elements(AXTree.batch(bar, [kAXSelectedChildrenAttribute])[0]).prefix(2) {
                guard MonotonicInstant.now().nanoseconds < deadline else { break }
                for m in tree.children(item, role: nil).prefix(2) where MonotonicInstant.now().nanoseconds < deadline {
                    if let f = tree.facts(m), f.role == "AXMenu" { menus.append(.init(node: m, clip: clip(f))) }
                }
            }
        }
        let title = ElementRules.clean(windowFacts?.title).map { ElementRules.capped($0, 80) }
        if !menus.isEmpty { return (menus, title, focused) }
        return (floating + [.init(node: window, clip: clip(windowFacts))], title, focused)
    }

    // MARK: Finding again

    private func find(_ element: AXUIElement) -> Result<CGRect, ElementMiss> {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var values: CFArray?
        let attrs = [kAXRoleAttribute, kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute] as [String]
        guard AXUIElementCopyMultipleAttributeValues(element, attrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let v = AXTree.array(values), v.count == attrs.count, AXTree.string(v[0]) != nil else { return .failure(.gone) }
        if AXTree.bool(v[1]) == false { return .failure(.disabled) }
        guard let frame = AXTree.frame(position: v[2], size: v[3]) else { return .failure(.gone) }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard frame.width >= ElementRules.minSize, frame.height >= ElementRules.minSize,
              Self.screens().contains(where: { $0.contains(center) }) else { return .failure(.offScreen) }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, messagingTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(center.x), Float(center.y), &hit) == .success, let hit,
              related(hit, element) else { return .failure(.covered) }
        return .success(frame)
    }

    /// The same element, one of its descendants or one of its ancestors (same app).
    private func related(_ hit: AXUIElement, _ target: AXUIElement) -> Bool {
        if CFEqual(hit, target) { return true }
        var a: pid_t = 0, b: pid_t = 0
        guard AXUIElementGetPid(hit, &a) == .success, AXUIElementGetPid(target, &b) == .success, a == b else { return false }
        return isAncestor(target, of: hit) || isAncestor(hit, of: target)
    }

    private func isAncestor(_ ancestor: AXUIElement, of e: AXUIElement) -> Bool {
        var current = e
        for _ in 0..<16 {
            AXUIElementSetMessagingTimeout(current, messagingTimeout)
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let p = AXTree.element(parent) else { return false }
            if CFEqual(p, ancestor) { return true }
            current = p
        }
        return false
    }

    /// The active displays' bounds in global points (top-left origin, as Accessibility uses).
    static func screens() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }
}

/// The live tree: one Accessibility call per method, each with the messaging timeout set.
struct AXTree: ElementTree {
    let timeout: Float
    /// Children read at most from one element.
    var maxChildren = 400

    static let factAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, "AXPlaceholderValue",
        kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ] as [String]

    func facts(_ e: AXUIElement) -> ElementNodeFacts? {
        AXUIElementSetMessagingTimeout(e, timeout)
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, Self.factAttributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let v = Self.array(values), v.count == Self.factAttributes.count else { return nil }
        guard let role = Self.string(v[0]) else { return nil }
        return ElementNodeFacts(role: role, subrole: Self.string(v[1]), title: Self.string(v[2]), description: Self.string(v[3]),
                                help: Self.string(v[4]), placeholder: Self.string(v[5]), enabled: Self.bool(v[6]),
                                frame: Self.frame(position: v[7], size: v[8]))
    }

    func value(_ e: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(e, timeout)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success, let v else { return nil }
        return Self.string(v)
    }

    func same(_ a: AXUIElement, _ b: AXUIElement) -> Bool { CFEqual(a, b) }

    func children(_ e: AXUIElement, role: String?) -> [AXUIElement] {
        AXUIElementSetMessagingTimeout(e, timeout)
        if role == "AXTable" || role == "AXOutline" {
            var rows: CFArray?
            if AXUIElementCopyAttributeValues(e, kAXVisibleRowsAttribute as CFString, 0, maxChildren, &rows) == .success {
                return Self.elements(array: rows)
            }
        }
        var kids: CFArray?
        guard AXUIElementCopyAttributeValues(e, kAXChildrenAttribute as CFString, 0, maxChildren, &kids) == .success else { return [] }
        return Self.elements(array: kids)
    }

    // MARK: Values

    /// One batched read; a slot the element does not have is nil.
    static func batch(_ e: AXUIElement, _ attributes: [String]) -> [AnyObject?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let v = array(values), v.count == attributes.count else { return attributes.map { _ in nil } }
        return v.map { isError($0) ? nil : $0 }
    }

    static func isError(_ v: AnyObject) -> Bool {
        CFGetTypeID(v) == AXValueGetTypeID() && AXValueGetType(v as! AXValue) == .axError // swiftlint:disable:this force_cast (checked by type id)
    }

    static func string(_ v: AnyObject?) -> String? {
        guard let v, CFGetTypeID(v) == CFStringGetTypeID() else { return nil }
        return v as? String
    }

    static func bool(_ v: AnyObject?) -> Bool? {
        guard let v, CFGetTypeID(v) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue((v as! CFBoolean)) // swiftlint:disable:this force_cast (checked by type id)
    }

    static func element(_ v: AnyObject?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement) // swiftlint:disable:this force_cast (checked by type id)
    }

    static func elements(_ v: AnyObject?) -> [AXUIElement] {
        guard let v, CFGetTypeID(v) == CFArrayGetTypeID(), let items = v as? [AnyObject] else { return [] }
        return items.compactMap { element($0) }
    }

    static func elements(array v: CFArray?) -> [AXUIElement] {
        (array(v) ?? []).compactMap { element($0) }
    }

    static func array(_ v: CFArray?) -> [AnyObject]? {
        guard let v else { return nil }
        return v as [AnyObject]
    }

    static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        // swiftlint:disable force_cast (checked by type id)
        guard AXValueGetValue(position as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        // swiftlint:enable force_cast
        return CGRect(origin: p, size: s)
    }
}
