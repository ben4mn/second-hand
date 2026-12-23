import AppKit
import ApplicationServices

/// What a screen reader gets from a window: its accessibility tree, read through the
/// Accessibility API as any client reads it. For its own process the API answers at once,
/// on the calling thread, with the same AppKit entry points a client's request reaches, so
/// it runs on the main thread. A hosting view's own `accessibilityChildren()` is empty
/// until a client asks, so it cannot stand in.
/// `--render-screens` reads every screen with it and fails the run when a control a person
/// can act on (a button, toggle, picker, text field, slider, link) has no name to read.
/// It needs the Accessibility permission for the process that runs it (a trusted terminal
/// gives it to what it starts); without it the audit is skipped and says so.
@MainActor
enum AccessibilityAudit {
    /// One element in the tree.
    struct Element: Sendable {
        var role: String
        var subrole: String?
        /// What is read as its name: the title, else the label (AX description), else the
        /// title or value of the element that labels it.
        var name: String?
        var help: String?
        /// The roles from the window down to the element ("AXWindow/AXGroup/AXButton").
        var path: String

        var isActionable: Bool { AccessibilityAudit.actionableRoles.contains(role) }
        var isUnnamed: Bool {
            isActionable && (name ?? "").isEmpty && !AccessibilityAudit.namedBySubrole.contains(subrole ?? "")
        }
    }

    /// Roles a person acts on.
    nonisolated static let actionableRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXTextField", "AXTextArea",
        "AXSlider", "AXIncrementor", "AXLink", "AXDisclosureTriangle", "AXColorWell",
    ]

    /// The window's own title-bar buttons and a scroll bar's parts: AppKit's own, read by
    /// their subrole ("close button", "increment page").
    nonisolated static let namedBySubrole: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton",
        "AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage",
    ]

    /// True when this process may use the Accessibility API.
    static var isAvailable: Bool { AXIsProcessTrusted() }

    /// What this process's windows titled `title` hold, and the actions they offer.
    static func read(windowTitled title: String) -> (elements: [Element], actions: [String]) {
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 3)
        var out: [Element] = []
        var actions: [String] = []
        for w in children(app, kAXWindowsAttribute) where string(w, kAXTitleAttribute) == title {
            walk(w, path: "", depth: 0, into: &out)
            var names: CFArray?
            if AXUIElementCopyActionNames(w, &names) == .success, let list = names as? [String] { actions += list }
        }
        return (out, actions)
    }

    private static func walk(_ e: AXUIElement, path: String, depth: Int, into out: inout [Element]) {
        guard depth < 80 else { return }
        let role = string(e, kAXRoleAttribute) ?? ""
        let here = path.isEmpty ? role : "\(path)/\(role)"
        out.append(Element(role: role, subrole: string(e, kAXSubroleAttribute), name: name(of: e), help: string(e, kAXHelpAttribute), path: here))
        for child in children(e, kAXChildrenAttribute) { walk(child, path: here, depth: depth + 1, into: &out) }
    }

    private static func name(of e: AXUIElement) -> String? {
        if let t = string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) { return t }
        var labelled: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXTitleUIElementAttribute as CFString, &labelled) == .success, let labelled,
           CFGetTypeID(labelled) == AXUIElementGetTypeID() {
            let l = labelled as! AXUIElement // swiftlint:disable:this force_cast (checked by type id)
            return string(l, kAXTitleAttribute) ?? string(l, kAXValueAttribute) ?? string(l, kAXDescriptionAttribute)
        }
        return nil
    }

    /// A non-empty text attribute, trimmed.
    private static func string(_ e: AXUIElement, _ attribute: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let s = v as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private static func children(_ e: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let list = v as? [AXUIElement] else { return [] }
        return list
    }
}
