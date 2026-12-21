import AppKit
import SwiftUI

/// A borderless floating panel that can take keyboard focus without activating the
/// app, so the app the user was in stays frontmost (the agent works there).
final class FloatingPanel: NSPanel {
    init(contentRect: NSRect = .zero, focusable: Bool) {
        self.focusable = focusable
        super.init(contentRect: contentRect, styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
    }

    private let focusable: Bool
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { focusable }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// The command bar: "What should I do?", the setup chip, Run.
@MainActor
final class CommandBarController {
    private let model: AppModel
    private var panel: FloatingPanel?

    init(model: AppModel) { self.model = model }

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() { isVisible ? hide() : show() }

    func show(prefill: String = "") {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !prefill.isEmpty { model.commandText = prefill }
        model.commandBarOpened()
        let view = CommandBarView(model: model, onRun: { [weak self] task in self?.run(task) },
                                  onClose: { [weak self] in self?.hide() },
                                  onOpenSettings: { [weak self] in
                                      self?.hide()
                                      WindowManager.shared.showSettings(model: self!.model)
                                  })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - f.height * 0.28 - panel.frame.height))
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        model.commandBarClosed()
    }

    private func run(_ task: String) {
        model.start(task) // hides the bar through `onTaskStarted`
    }

    private func makePanel() -> FloatingPanel {
        let p = FloatingPanel(focusable: true)
        p.onCancel = { [weak self] in self?.hide() }
        return p
    }
}

/// The HUD pill near the top of the screen while a task runs. Never takes focus.
@MainActor
final class HUDController {
    private let model: AppModel
    private var panel: FloatingPanel?
    private var observer: NSObjectProtocol?

    init(model: AppModel) { self.model = model }

    /// Drops key status without hiding the pill.
    func relinquishFocus() {
        guard let panel, panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    func setVisible(_ visible: Bool) {
        visible ? show() : panel?.orderOut(nil)
    }

    /// True while the pointer is over the visible pill.
    var containsPointer: Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    private func show() {
        if panel == nil {
            let p = FloatingPanel(focusable: true)
            p.level = .statusBar
            p.isMovableByWindowBackground = true
            let host = NSHostingView(rootView: HUDView(model: model))
            host.sizingOptions = [.intrinsicContentSize]
            p.contentView = host
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: p, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pinTop() }
            }
            panel = p
        }
        guard let panel else { return }
        if let host = panel.contentView { panel.setContentSize(host.fittingSize) }
        pinTop()
        panel.orderFrontRegardless()
    }

    /// Keeps the pill centered just under the menu bar as it grows and shrinks.
    private func pinTop() {
        guard let panel, let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - 10 - panel.frame.height))
    }
}

/// Settings, onboarding and permissions windows (AppKit-managed so the hotkey and
/// menu can open them from anywhere).
@MainActor
final class WindowManager {
    static let shared = WindowManager()
    private var windows: [String: NSWindow] = [:]

    func showSettings(model: AppModel) {
        show("settings", title: "Second Hand Settings") { SettingsView(model: model) }
    }

    func showOnboarding(model: AppModel, onTestRun: @escaping (String) -> Void) {
        show("onboarding", title: "Welcome to Second Hand") {
            OnboardingView(model: model, onFinish: { [weak self] in self?.close("onboarding") },
                           onTestRun: { [weak self] task in
                               self?.close("onboarding")
                               onTestRun(task)
                           })
        }
    }

    func showPermissions(model: AppModel) {
        show("permissions", title: "Permissions") { PermissionsView(model: model.permissions) }
    }

    func window(_ id: String) -> NSWindow? { windows[id] }

    func close(_ id: String) { windows[id]?.close() }

    private func show<V: View>(_ id: String, title: String, @ViewBuilder content: () -> V) {
        if let w = windows[id] {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let controller = NSHostingController(rootView: content())
        controller.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: controller)
        w.title = title
        w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        w.titlebarAppearsTransparent = id == "onboarding"
        w.isReleasedWhenClosed = false
        w.center()
        windows[id] = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
