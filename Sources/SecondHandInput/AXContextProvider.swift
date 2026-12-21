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

/// Where AX facts come from. The system backend reads the live AX tree; tests fake it.
public protocol AXBackend: Sendable {
    func frontmostBundleID() -> String?
    func element(at point: CGPoint) -> AXElementInfo?
    /// The element with keyboard focus (what typing goes into). Nil if unknown.
    func focusedElement() -> AXElementInfo?
}

extension AXBackend {
    public func focusedElement() -> AXElementInfo? { nil }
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
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return info(value as! AXUIElement) // swiftlint:disable:this force_cast (checked by type id)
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
