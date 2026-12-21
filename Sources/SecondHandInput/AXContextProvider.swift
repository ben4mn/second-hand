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

    public init(role: String? = nil, subrole: String? = nil, title: String? = nil, description: String? = nil, value: String? = nil) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.value = value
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

    public init(pid: Int32? = nil, frontmostPID: Int32? = nil, element: AXRef? = nil, window: AXRef? = nil, isOwnProcess: Bool = false,
                appName: String? = nil, roleDescription: String? = nil, title: String? = nil) {
        self.pid = pid
        self.frontmostPID = frontmostPID
        self.element = element
        self.window = window
        self.isOwnProcess = isOwnProcess
        self.appName = appName
        self.roleDescription = roleDescription
        self.title = title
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
}

extension AXBackend {
    public func focusedElement() -> AXElementInfo? { nil }
    public func target(at point: CGPoint?) -> AXTarget? { nil }
}

/// Looks up `AXTarget`s (the agent's last-moment check, through the runtime).
public struct AXTargetLookup: Sendable {
    public let backend: any AXBackend
    public init(backend: any AXBackend = SystemAXBackend()) { self.backend = backend }
    public func target(at point: CGPoint?) async -> AXTarget? { backend.target(at: point) }
}

/// Fills `ActionContext` from the Accessibility API: the frontmost app's bundle id
/// and the element under the point (role, title, description, value, secure flag); with
/// no point (keyboard commands), the element with keyboard focus.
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
        guard let info = screenPoint.map({ backend.element(at: $0) }) ?? backend.focusedElement() else { return ctx }
        let secure = info.isSecure
        ctx.targetAXRole = clean(info.role)
        ctx.targetAXTitle = clean(info.title)
        ctx.targetAXDescription = clean(info.description)
        ctx.targetAXValue = secure ? nil : clean(info.value)
        ctx.targetIsSecureTextField = secure
        return ctx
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

    public init(timeout: Float = 0.25) {
        self.timeout = timeout
    }

    public func frontmostBundleID() -> String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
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
        let front = NSWorkspace.shared.frontmostApplication
        let frontmost = front?.processIdentifier
        let found: AXUIElement?
        if let point {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, timeout)
            var element: AXUIElement?
            found = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success ? element : nil
        } else {
            found = focused()
        }
        guard let element = found else { return frontmost.map { AXTarget(frontmostPID: $0, appName: front?.localizedName) } }
        AXUIElementSetMessagingTimeout(element, timeout)
        var pid: pid_t = 0
        let owner: Int32? = AXUIElementGetPid(element, &pid) == .success ? pid : nil
        let app = owner.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? front?.localizedName
        let title = string(element, kAXTitleAttribute).flatMap { $0.isEmpty ? nil : $0 } ?? string(element, kAXDescriptionAttribute)
        return AXTarget(pid: owner, frontmostPID: frontmost, element: AXRef(element), window: self.element(element, kAXWindowAttribute).map(AXRef.init),
                        isOwnProcess: owner == ProcessInfo.processInfo.processIdentifier, appName: app,
                        roleDescription: string(element, kAXRoleDescriptionAttribute), title: title.map { String($0.prefix(80)) })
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
