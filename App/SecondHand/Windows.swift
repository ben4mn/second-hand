import AppKit
import SecondHandRuntime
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

    /// The agent's own events never reach the panel: no click, key or scroll it posted
    /// can press a control here, focus the panel or type into it. (`AgentInputGuard`
    /// drops them app-wide first; this is the second layer.)
    override func sendEvent(_ event: NSEvent) {
        if SyntheticInput.refuses(event.cgEvent) { return }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    /// Accessibility clients close the panel as Escape does (AXCancel), when it has a way out.
    override func accessibilityPerformCancel() -> Bool {
        guard let onCancel else { return false }
        onCancel()
        return true
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformCancel) { return onCancel != nil }
        return super.isAccessibilitySelectorAllowed(selector)
    }
}

extension FloatingPanel {
    /// The command bar's panel with its view, sized to it (also used by `--render-screens`).
    static func commandBar<V: View>(_ view: V) -> FloatingPanel {
        let p = FloatingPanel(focusable: true)
        p.title = commandBarTitle // the window's name for Accessibility (a borderless panel shows none)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize] // the panel follows the view's size from here on
        p.contentView = host
        p.setContentSize(host.fittingSize) // measured once, when the panel is made
        return p
    }

    static let commandBarTitle = "Command bar"
    static let hudTitle = "Task status"

    /// The HUD pill's panel with its view (also used by `--render-screens`).
    static func hud<V: View>(_ view: V) -> FloatingPanel {
        let p = FloatingPanel(focusable: true)
        p.title = hudTitle
        p.level = .statusBar
        p.isMovableByWindowBackground = true
        // A click on a button leaves key status where it is: the panel becomes key only
        // for the answer field, which needs typing (and gives it back after the answer).
        // Otherwise a background click made it key and the agent's next keys went to it.
        p.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.intrinsicContentSize]
        p.contentView = host
        return p
    }
}

/// The command bar: "What should I do?", the setup chip, Run.
@MainActor
final class CommandBarController {
    private let model: AppModel
    private var panel: FloatingPanel?
    private var keyMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    /// The bar's top edge. It stays put while the bar grows and shrinks (the list of
    /// recent tasks comes and goes), and follows the bar when the user drags it.
    private var pinnedTop: CGFloat?

    init(model: AppModel) { self.model = model }

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() { isVisible ? hide() : show() }

    /// The bar's view is built once, with the panel; each open only places and fronts it
    /// (the view resets its focus and popovers on `AppModel.commandBarOpenCount`).
    func show(prefill: String = "") {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !prefill.isEmpty { model.commandText = prefill }
        model.commandBarOpened()
        if let screen = NSScreen.captured(model.capturedDisplayID) {
            pinnedTop = nil
            panel.setFrameOrigin(PanelPlacement.commandBar(in: screen.visibleFrame, size: panel.frame.size))
        }
        pinnedTop = panel.frame.maxY
        panel.makeKeyAndOrderFront(nil)
        installKeyMonitor()
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        removeKeyMonitor()
        panel.orderOut(nil)
        model.commandBarClosed()
    }

    private func run(_ task: String) {
        model.start(task) // hides the bar through `onTaskStarted`
    }

    private func makePanel() -> FloatingPanel {
        let view = CommandBarView(model: model, onRun: { [weak self] task in self?.run(task) },
                                  onClose: { [weak self] in self?.hide() },
                                  onOpenSettings: { [weak self] in
                                      guard let self else { return }
                                      self.hide()
                                      WindowManager.shared.showSettings(model: self.model)
                                  },
                                  onOpenPermissions: { [weak self] in
                                      guard let self else { return }
                                      self.hide()
                                      WindowManager.shared.showPermissions(model: self.model)
                                  })
        let p = FloatingPanel.commandBar(view)
        p.onCancel = { [weak self] in self?.hide() }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepTop() }
        })
        observers.append(center.addObserver(forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pinnedTop != nil, let panel = self.panel else { return }
                self.pinnedTop = panel.frame.maxY
            }
        })
        return p
    }

    private func keepTop() {
        guard let panel, let top = pinnedTop, panel.frame.maxY != top else { return }
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: top - panel.frame.height))
    }

    // MARK: Up and Down: earlier tasks

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKey(event) ?? event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Plain Up and Down in the bar step through earlier tasks, like a shell history
    /// (`HistoryKey` decides; marked text from an input method passes through).
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard let panel, event.window === panel, panel.isKeyWindow else { return event }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        let marked = (panel.firstResponder as? NSTextInputClient)?.hasMarkedText() ?? false
        switch HistoryKey.action(keyCode: event.keyCode, hasModifiers: !modifiers.isEmpty, hasMarkedText: marked,
                                 isOurs: SyntheticInput.refuses(event.cgEvent)) {
        case .older: return model.recallOlderTask() ? nil : event
        case .newer: return model.recallNewerTask() ? nil : event
        case .passThrough: return event
        }
    }
}

/// The HUD pill near the top of the screen while a task runs. Never takes focus.
@MainActor
final class HUDController {
    private let model: AppModel
    private var panel: FloatingPanel?
    private var observer: NSObjectProtocol?
    /// Whether the pill takes the mouse (`PillMouseGate`): while the agent may act, only
    /// while the user's own pointer is over it.
    private var gate = PillMouseGate()
    private var pointerMonitor: Any?
    private var holdTask: Task<Void, Never>?

    init(model: AppModel) { self.model = model }

    /// Drops key status without hiding the pill.
    func relinquishFocus() {
        guard let panel, panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            show()
        } else {
            panel?.orderOut(nil)
            removePointerMonitor()
        }
    }

    /// A prompt was answered in the pill: it keeps taking the mouse for
    /// `PillMouseGate.answerHold`, then goes back to letting clicks through.
    func answered() {
        gate.answered(at: Date())
        applyGate()
        holdTask?.cancel()
        holdTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PillMouseGate.answerHold + 0.02))
            guard !Task.isCancelled else { return }
            self?.applyGate()
        }
    }

    /// The HUD's mode changed (from the model).
    func modeChanged(_ mode: HUDState.Mode) {
        gate.modeChanged(mode)
        applyGate()
    }

    /// A mouse move, drag or press, anywhere; `isOurs` if the agent posted it.
    func pointerEvent(isOurs: Bool) {
        gate.pointerMoved(inside: containsPointer, isOurs: isOurs)
        applyGate()
    }

    private func applyGate() {
        guard let panel else { return }
        let ignores = !gate.acceptsMouse(now: Date())
        if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
    }

    /// Moves sent to other apps (the pill ignores the mouse, so moves over it go to the
    /// app under it). Moves delivered to this app come through `AgentInputGuard`.
    private func installPointerMonitor() {
        guard pointerMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                           .leftMouseDown, .rightMouseDown, .otherMouseDown]
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let ours = SyntheticInput.refuses(event.cgEvent)
            MainActor.assumeIsolated { self?.pointerEvent(isOurs: ours) }
        }
    }

    private func removePointerMonitor() {
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        pointerMonitor = nil
    }

    /// True while the pointer is over the visible pill.
    var containsPointer: Bool {
        guard let panel, panel.isVisible else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    private func show() {
        if panel == nil {
            let p = FloatingPanel.hud(HUDView(model: model))
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: p, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pinTop() }
            }
            panel = p
        }
        guard let panel else { return }
        if let host = panel.contentView { panel.setContentSize(host.fittingSize) }
        pinTop()
        gate.modeChanged(model.hud.mode)
        applyGate()
        installPointerMonitor()
        panel.orderFrontRegardless()
    }

    /// Keeps the pill centered just under the menu bar of the captured display as it
    /// grows and shrinks.
    private func pinTop() {
        guard let panel, let screen = NSScreen.captured(model.capturedDisplayID) else { return }
        panel.setFrameOrigin(PanelPlacement.hud(in: screen.visibleFrame, size: panel.frame.size))
    }
}

extension NSScreen {
    /// The screen showing display `id`, else the first screen (the main display). Not
    /// `NSScreen.main`, which is the screen with keyboard focus.
    @MainActor
    static func captured(_ id: CGDirectDisplayID) -> NSScreen? {
        CapturedDisplay.pick(NSScreen.screens, target: id) {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }
    }
}

/// Takes a window's first focus and draws nothing.
private final class FocusSink: NSView {
    override var acceptsFirstResponder: Bool { true }
}

/// Settings, onboarding and permissions windows (AppKit-managed so the hotkey and
/// menu can open them from anywhere).
@MainActor
final class WindowManager {
    static let shared = WindowManager()
    private var windows: [String: NSWindow] = [:]
    private var closeObservers: [String: NSObjectProtocol] = [:]

    /// True once the app is quitting (ours, or macOS's "Quit & Reopen"): closing windows
    /// then keeps the resume point.
    var isTerminating = false

    func showSettings(model: AppModel) {
        let permissions = model.permissions
        show("settings", title: "Second Hand Settings", visible: { model.settingsWindowVisible($0) },
             closedByHand: { permissions.closedByHand("settings") }) { SettingsView(model: model) }
        model.permissions.refresh() // the app becoming active checks again
    }

    /// Onboarding at `step` (a restart comes back to the step it left).
    func showOnboarding(model: AppModel, step: Int = 0, onTestRun: @escaping (String) -> Void) {
        let permissions = model.permissions
        model.refreshKeys() // names only, off the main thread: the window does not wait on it
        model.noteKeyEditorOpened()
        show("onboarding", title: "Set up Second Hand", fresh: true, resumes: true,
             visible: { permissions.setLive($0, for: "onboarding") }, closedByHand: { permissions.closedByHand("onboarding") }) {
            OnboardingView(model: model, onFinish: { [weak self] in self?.close("onboarding") },
                           onTestRun: { [weak self] task in
                               self?.close("onboarding")
                               onTestRun(task)
                           },
                           initialStep: step)
        }
    }

    func showPermissions(model: AppModel) {
        let permissions = model.permissions
        show("permissions", title: "Permissions", resumes: true, visible: { permissions.setLive($0, for: "permissions") },
             closedByHand: { permissions.closedByHand("permissions") }) {
            PermissionsView(center: permissions, onRestart: { AppRestart.relaunch(resume: ResumePoint(window: .permissions, step: 0)) })
        }
    }

    /// Keeps a window that shows permissions in view while a grant is in progress (above
    /// System Settings, beside it), and brings it forward when a row turns granted.
    func permissionStatusChanged(_ status: PermissionStatus, center: PermissionCenter) {
        for id in ["permissions", "onboarding", "settings"] {
            guard let w = windows[id], w.isVisible else { continue }
            if center.anyWaiting {
                if w.level != .floating {
                    w.level = .floating
                    if let screen = w.screen ?? NSScreen.main {
                        w.setFrameOrigin(PanelPlacement.besideSystemSettings(in: screen.visibleFrame, size: w.frame.size))
                    }
                }
            } else if w.level == .floating {
                w.level = .normal
            }
            if status == .granted || status == .restartNeeded {
                w.orderFrontRegardless()
                NSApp.activate()
            }
        }
    }

    /// Settings opens at this size and can be made smaller down to `settingsMinSize`.
    static let settingsSize = NSSize(width: 640, height: 640)
    static let settingsMinSize = NSSize(width: 560, height: 440)

    /// The window the app shows for `id` (also used by `--render-screens`). A standard
    /// title bar: content never runs under it. Settings is resizable; onboarding and
    /// Permissions keep their own size, and their middle scrolls.
    static func makeWindow<V: View>(id: String, title: String, @ViewBuilder content: () -> V) -> NSWindow {
        let controller = NSHostingController(rootView: content())
        let w = NSWindow(contentViewController: controller)
        w.title = title
        w.isReleasedWhenClosed = false
        if id == "settings" {
            controller.sizingOptions = [.minSize]
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.contentMinSize = settingsMinSize
            w.setContentSize(settingsSize)
            // Settings opens at the top with no field focused: without a first responder
            // of its own, AppKit would focus the first text field, select its text and
            // scroll it into view.
            let sink = FocusSink(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
            controller.view.addSubview(sink)
            w.initialFirstResponder = sink
        } else {
            controller.sizingOptions = [.preferredContentSize]
            w.styleMask = [.titled, .closable, .miniaturizable]
        }
        w.center()
        return w
    }

    func window(_ id: String) -> NSWindow? { windows[id] }

    func close(_ id: String) { windows[id]?.close() }

    /// `visible` hears true each time the window is shown and false when it closes.
    /// `fresh` rebuilds the window (a new start step). `resumes`: closing it by hand
    /// drops the resume point (a restart then opens nothing). `closedByHand` hears a close
    /// that is not part of quitting (the permission return flag is dropped then).
    private func show<V: View>(_ id: String, title: String, fresh: Bool = false, resumes: Bool = false,
                               visible: (@MainActor @Sendable (Bool) -> Void)? = nil,
                               closedByHand: (@MainActor @Sendable () -> Void)? = nil, @ViewBuilder content: () -> V) {
        if fresh, let old = windows[id] {
            if let o = closeObservers[id] { NotificationCenter.default.removeObserver(o) }
            closeObservers[id] = nil
            windows[id] = nil
            old.close()
        }
        visible?(true)
        if let w = windows[id] {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let w = Self.makeWindow(id: id, title: title, content: content)
        windows[id] = w
        closeObservers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                visible?(false)
                w.level = .normal
                guard self?.isTerminating == false else { return }
                if resumes { ResumeStore().clear() }
                closedByHand?()
            }
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
