import AppKit
import ApplicationServices
import SecondHandCore

/// Raw accessibility facts about one element.
public struct AXElementInfo: Hashable, Sendable {
    public var role: String?
    public var subrole: String?
    public var title: String?
    public var description: String?
    /// Nil if the element is secure; the backend must not read secure values.
    public var value: String?
    /// The bundle id of the app the element belongs to. Nil if unknown.
    public var ownerBundleID: String?

    public init(role: String? = nil, subrole: String? = nil, title: String? = nil, description: String? = nil, value: String? = nil,
                ownerBundleID: String? = nil) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.value = value
        self.ownerBundleID = ownerBundleID
    }

    /// True for password fields (`AXSecureTextField` as role or subrole).
    public var isSecure: Bool {
        role == AXContextProvider.secureTextField || subrole == AXContextProvider.secureTextField
    }
}

/// An Accessibility element, compared by identity (`CFEqual`), never by its text.
public struct AXRef: Hashable, @unchecked Sendable {
    public let element: AXUIElement
    public init(_ element: AXUIElement) { self.element = element }
}

/// Where input would go, by identity: the element under a point (or with keyboard focus),
/// its window and its app, and the frontmost app. For the agent's last-moment check.
public struct AXTarget: Hashable, Sendable {
    /// The app the element belongs to.
    public var pid: Int32?
    public var frontmostPID: Int32?
    public var element: AXRef?
    public var window: AXRef?
    /// The element belongs to this process (Second Hand's own window or panel).
    public var isOwnProcess: Bool
    /// For people and the model: the element's app, its role description ("text area")
    /// and its title (or description). Never its value.
    public var appName: String?
    public var roleDescription: String?
    public var title: String?
    /// The window from the window list (its number) when Accessibility names none: the
    /// window under the point, or the app's front window.
    public var windowNumber: Int?
    public var bundleID: String?
    /// The element's AX role (`AXTextArea`) and subrole (`AXSearchField`), and its frame in
    /// screen points.
    public var role: String?
    public var subrole: String?
    public var frame: CGRect?
    /// The text an empty field shows, and the window's title (for the send rule).
    public var placeholder: String?
    public var windowTitle: String?
    /// The element's parent element.
    public var parent: AXRef?
    /// The element takes typed text: a text field, text area, search field or combo box, or an
    /// element with a settable value and a selected-text range. Nil if unknown.
    public var takesText: Bool?

    public init(pid: Int32? = nil, frontmostPID: Int32? = nil, element: AXRef? = nil, window: AXRef? = nil, isOwnProcess: Bool = false,
                appName: String? = nil, roleDescription: String? = nil, title: String? = nil, windowNumber: Int? = nil,
                bundleID: String? = nil, role: String? = nil, subrole: String? = nil, frame: CGRect? = nil, placeholder: String? = nil,
                windowTitle: String? = nil, parent: AXRef? = nil, takesText: Bool? = nil) {
        self.pid = pid
        self.frontmostPID = frontmostPID
        self.element = element
        self.window = window
        self.isOwnProcess = isOwnProcess
        self.appName = appName
        self.roleDescription = roleDescription
        self.title = title
        self.windowNumber = windowNumber
        self.bundleID = bundleID
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.placeholder = placeholder
        self.windowTitle = windowTitle
        self.parent = parent
        self.takesText = takesText
    }
}

/// One app, as the near-miss check of a click reads it (the agent's `AppFacts`).
public struct AXAppFacts: Hashable, Sendable {
    /// The name people see.
    public var name: String?
    /// It has a Dock icon (activation policy regular); false for system UI processes and agents.
    public var isRegular: Bool?
    /// Its focused window's frame in screen points (top-left origin). Nil: none, or unreadable.
    public var focusedWindowFrame: CGRect?

    public init(name: String? = nil, isRegular: Bool? = nil, focusedWindowFrame: CGRect? = nil) {
        self.name = name
        self.isRegular = isRegular
        self.focusedWindowFrame = focusedWindowFrame
    }
}

/// Where AX facts come from. The system backend reads the live AX tree; tests fake it.
public protocol AXBackend: Sendable {
    func frontmostBundleID() -> String?
    func element(at point: CGPoint) -> AXElementInfo?
    /// The element with keyboard focus (what typing goes into). Nil if unknown.
    func focusedElement() -> AXElementInfo?
    /// The element under `point` (nil: the one with keyboard focus) by identity. Nil if unknown.
    func target(at point: CGPoint?) -> AXTarget?
    /// True if one element is the other or one of its ancestors; nil if that cannot be read.
    func related(_ a: AXRef, _ b: AXRef) -> Bool?
    /// The bundle ids of the apps whose on-screen windows hold `point` (any layer; Second
    /// Hand's own and fully transparent windows left out), front to back, each once; with
    /// nil, of every on-screen window. Empty if unknown.
    func windowOwners(holding point: CGPoint?) -> [String]
    /// Where the pointer is now, in screen points. Nil if unknown.
    func pointerLocation() -> CGPoint?
    /// The running app with process id `pid`: its name, whether it is a regular app, and its
    /// focused window's frame. Nil when no app runs with that pid (or it cannot be read).
    func app(pid: Int32) -> AXAppFacts?
}

extension AXBackend {
    public func focusedElement() -> AXElementInfo? { nil }
    public func target(at point: CGPoint?) -> AXTarget? { nil }
    public func related(_ a: AXRef, _ b: AXRef) -> Bool? { nil }
    public func windowOwners(holding point: CGPoint?) -> [String] { [] }
    public func pointerLocation() -> CGPoint? { nil }
    public func app(pid: Int32) -> AXAppFacts? { nil }
}

/// Looks up `AXTarget`s (the agent's last-moment check, through the runtime).
public struct AXTargetLookup: Sendable {
    public let backend: any AXBackend
    public init(backend: any AXBackend = SystemAXBackend()) { self.backend = backend }
    public func target(at point: CGPoint?) async -> AXTarget? { backend.target(at: point) }
    public func related(_ a: AXRef, _ b: AXRef) async -> Bool? { backend.related(a, b) }
    /// The facts the near-miss check of a click reads about app `pid`.
    public func app(pid: Int32) async -> AXAppFacts? { backend.app(pid: pid) }
}

/// Fills `ActionContext` from the Accessibility API: the frontmost app's bundle id
/// and the element under the point (role, title, description, value, secure flag); with
/// no point (keyboard commands), the element with keyboard focus. Also who owns what the
/// input would reach, from the window list (`pointerOwnerBundleIDs`,
/// `keyboardOwnerBundleIDs`), for the system-prompt rule.
/// Text is trimmed, whitespace runs collapsed, and capped at `maxLength` characters.
/// Values of secure text fields are never read.
public struct AXContextProvider: ActionContextProvider {
    public static let secureTextField = "AXSecureTextField"
    public let backend: any AXBackend
    public let maxLength: Int

    public init(backend: any AXBackend = SystemAXBackend(), maxLength: Int = 160) {
        self.backend = backend
        self.maxLength = maxLength
    }

    public func context(at screenPoint: CGPoint?) async -> ActionContext {
        var ctx = ActionContext(frontmostBundleID: backend.frontmostBundleID())
        let found = screenPoint.map({ backend.element(at: $0) }) ?? backend.focusedElement()
        if let p = screenPoint {
            let windows = backend.windowOwners(holding: p)
            ctx.pointerOwnerBundleIDs = Self.once(windows + [found?.ownerBundleID].compactMap { $0 })
            // What the input reaches first: the element there, and the topmost window holding it.
            ctx.pointerTargetBundleIDs = Self.once([found?.ownerBundleID, windows.first].compactMap { $0 })
        } else {
            // A click, scroll or held button without a point acts under the pointer; keys go to
            // the focus, and when it cannot be read any app with a window could have it.
            ctx.pointerOwnerBundleIDs = backend.pointerLocation().map { backend.windowOwners(holding: $0) } ?? []
            ctx.pointerTargetBundleIDs = Array(ctx.pointerOwnerBundleIDs.prefix(1))
            ctx.keyboardOwnerBundleIDs = found?.ownerBundleID.map { [$0] } ?? backend.windowOwners(holding: nil)
            ctx.keyboardTargetBundleID = found?.ownerBundleID
        }
        guard let info = found else { return ctx }
        let secure = info.isSecure
        ctx.targetAXRole = clean(info.role)
        ctx.targetAXTitle = clean(info.title)
        ctx.targetAXDescription = clean(info.description)
        ctx.targetAXValue = secure ? nil : clean(info.value)
        ctx.targetIsSecureTextField = secure
        return ctx
    }

    /// `ids` with each one kept once, in order.
    static func once(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// Trims, collapses whitespace (including newlines) to single spaces, and caps the
    /// length with a trailing ellipsis. Empty results become nil.
    public func clean(_ s: String?) -> String? {
        guard let s else { return nil }
        let collapsed = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(0, maxLength - 1))) + "…"
    }
}

/// Reads the live AX tree. Every call is bounded by a short messaging timeout so a
/// hung app cannot stall the agent.
public struct SystemAXBackend: AXBackend {
    public let timeout: Float
    /// Where the app in front comes from: Accessibility first, live (`FrontAppReader`).
    public let frontApp: FrontAppReader

    public init(timeout: Float = 0.25, frontApp: FrontAppReader = .live) {
        self.timeout = timeout
        self.frontApp = frontApp
    }

    /// The app in front's pid, read live (`FrontAppReader`).
    public func frontmostPID() -> Int32? { frontApp.pid() }

    /// The app in front's bundle id, read live: the safety policy's protected-app and
    /// system-prompt rules, and the audit, use it.
    public func frontmostBundleID() -> String? {
        frontApp.app()?.bundleIdentifier
    }

    public func element(at point: CGPoint) -> AXElementInfo? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        return info(element)
    }

    public func focusedElement() -> AXElementInfo? {
        focused().flatMap(info)
    }

    public func target(at point: CGPoint?) -> AXTarget? {
        let front = frontApp.app()
        let frontmost = front?.processIdentifier ?? frontApp.pid()
        let own = ProcessInfo.processInfo.processIdentifier
        let found: AXUIElement?
        if let point {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, timeout)
            var element: AXUIElement?
            found = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success ? element : nil
        } else {
            found = focused()
        }
        guard let element = found else {
            // No element data: the app and its window from the window list.
            if let point, let w = Self.listedWindow(at: point) {
                let app = NSRunningApplication(processIdentifier: w.pid)
                return AXTarget(pid: w.pid, frontmostPID: frontmost, isOwnProcess: w.pid == own, appName: app?.localizedName,
                                windowNumber: w.number, bundleID: app?.bundleIdentifier)
            }
            guard let fp = frontmost else { return nil }
            return AXTarget(pid: fp, frontmostPID: fp, isOwnProcess: fp == own, appName: front?.localizedName,
                            windowNumber: Self.frontWindowNumber(of: fp), bundleID: front?.bundleIdentifier)
        }
        AXUIElementSetMessagingTimeout(element, timeout)
        var pid: pid_t = 0
        let owner: Int32? = AXUIElementGetPid(element, &pid) == .success ? pid : nil
        let running = owner.flatMap { NSRunningApplication(processIdentifier: $0) }
        let app = running?.localizedName ?? front?.localizedName
        let title = string(element, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? string(element, kAXDescriptionAttribute)
        let window = self.element(element, kAXWindowAttribute)
        let role = string(element, kAXRoleAttribute)
        return AXTarget(pid: owner, frontmostPID: frontmost, element: AXRef(element), window: window.map(AXRef.init),
                        isOwnProcess: owner == own, appName: app,
                        roleDescription: string(element, kAXRoleDescriptionAttribute), title: title.map { String($0.prefix(80)) },
                        windowNumber: window == nil ? owner.flatMap(Self.frontWindowNumber) : nil,
                        bundleID: running?.bundleIdentifier ?? owner.flatMap(Self.bundleID(of:)) ?? (owner == frontmost ? front?.bundleIdentifier : nil),
                        role: role, subrole: string(element, kAXSubroleAttribute), frame: frame(element),
                        placeholder: string(element, "AXPlaceholderValue").map { String($0.prefix(80)) },
                        windowTitle: window.flatMap { string($0, kAXTitleAttribute) }.map { String($0.prefix(80)) },
                        parent: self.element(element, kAXParentAttribute).map(AXRef.init), takesText: takesText(element, role: role))
    }

    /// A text field, text area, search field or combo box, or an element with a settable value
    /// and a selected-text range.
    private func takesText(_ e: AXUIElement, role: String?) -> Bool {
        if let role, ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"].contains(role) { return true }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        var range: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, kAXSelectedTextRangeAttribute as CFString, &range) == .success && range != nil
    }

    public func related(_ a: AXRef, _ b: AXRef) -> Bool? {
        guard let up = ancestors(a.element), let down = ancestors(b.element) else { return nil }
        return up.contains { CFEqual($0, b.element) } || down.contains { CFEqual($0, a.element) }
    }

    /// The element and its ancestors up to its app; nil if the chain breaks before the app.
    private func ancestors(_ e: AXUIElement) -> [AXUIElement]? {
        var out = [e]
        var current = e
        for _ in 0..<40 {
            guard let parent = element(current, kAXParentAttribute) else {
                return string(current, kAXRoleAttribute) == (kAXApplicationRole as String) ? out : nil
            }
            out.append(parent)
            current = parent
        }
        return nil
    }

    private func frame(_ e: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        // swiftlint:disable force_cast (checked by type id)
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        // swiftlint:enable force_cast
        return CGRect(origin: p, size: s)
    }

    /// On-screen, normal-layer windows front to back: owner pid, number, bounds.
    private static func listedWindows() -> [(pid: Int32, number: Int, bounds: CGRect)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return info.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0, let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let number = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Any], let rect = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            return (pid, number, rect)
        }
    }

    public func windowOwners(holding point: CGPoint?) -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var pids: [Int32] = []
        for w in info {
            // Every layer: a consent prompt floats above normal windows.
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != own, !pids.contains(pid),
                  (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0 else { continue }
            if let point {
                guard let b = w[kCGWindowBounds as String] as? [String: Any], let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                      rect.contains(point) else { continue }
            }
            pids.append(pid)
        }
        return pids.compactMap(Self.bundleID(of:))
    }

    public func pointerLocation() -> CGPoint? { CGEvent(source: nil)?.location }

    /// The name and activation policy from the workspace's running app; the focused window's
    /// frame from Accessibility (one call for the window, one for its position and size), read
    /// only for a regular app: the near-miss check needs no frame of any other.
    public func app(pid: Int32) -> AXAppFacts? {
        guard pid > 0, let running = NSRunningApplication(processIdentifier: pid) else { return nil }
        let regular = running.activationPolicy == .regular
        var facts = AXAppFacts(name: running.localizedName, isRegular: regular)
        guard regular else { return facts }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        if let window = element(app, kAXFocusedWindowAttribute) {
            AXUIElementSetMessagingTimeout(window, timeout)
            facts.focusedWindowFrame = frame(window)
        }
        return facts
    }

    /// The bundle id of process `pid`: as the workspace lists it, else (an agent or service
    /// it does not list) of the bundle its executable lies in. Nil for none.
    static func bundleID(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { return id }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        var url = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if ["app", "bundle", "xpc", "appex"].contains(url.pathExtension) { return Bundle(url: url)?.bundleIdentifier }
        }
        return nil
    }

    static func frontWindowNumber(of pid: Int32) -> Int? { listedWindows().first { $0.pid == pid }?.number }

    static func listedWindow(at point: CGPoint) -> (pid: Int32, number: Int)? {
        listedWindows().first { $0.bounds.contains(point) }.map { ($0.pid, $0.number) }
    }

    private func focused() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        return element(system, kAXFocusedUIElementAttribute)
    }

    private func element(_ of: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(of, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement) // swiftlint:disable:this force_cast (checked by type id)
    }

    private func info(_ element: AXUIElement) -> AXElementInfo? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var info = AXElementInfo(
            role: string(element, kAXRoleAttribute),
            subrole: string(element, kAXSubroleAttribute),
            title: string(element, kAXTitleAttribute),
            description: string(element, kAXDescriptionAttribute)
        )
        if !info.isSecure { info.value = string(element, kAXValueAttribute) }
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success { info.ownerBundleID = Self.bundleID(of: pid) }
        return info
    }

    private func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }
}
