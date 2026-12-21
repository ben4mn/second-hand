import AppKit
import SecondHandCore
import SecondHandRuntime
import SwiftUI

/// The menu bar app. Started by `Launcher`.
struct SecondHandApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model, delegate: delegate)
        } label: {
            Image(systemName: delegate.model.isRunning ? "hand.point.up.left.fill" : "hand.point.up.left")
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private(set) lazy var commandBar = CommandBarController(model: model)
    private lazy var hud = HUDController(model: model)

    func applicationDidFinishLaunching(_ notification: Notification) {
        AgentInputGuard.shared.install() // first: the agent never operates this app's own windows
        model.onHUDVisibility = { [weak self] visible in self?.hud.setVisible(visible) }
        model.onPromptAnswered = { [weak self] in self?.hud.relinquishFocus() }
        model.onTaskStarted = { [weak self] in self?.commandBar.hide() }
        model.isPointerOverHUD = { [weak self] in self?.hud.containsPointer ?? false }
        model.onHUDModeChange = { [weak self] mode in self?.hud.modeChanged(mode) }
        AgentInputGuard.shared.onPointer = { [weak self] ours in self?.hud.pointerEvent(isOurs: ours) }
        model.onHotkeyChange = { [weak self] spec in self?.registerHotkey(spec) }
        HotkeyCenter.shared.action = { [weak self] in self?.commandBar.toggle() }
        registerHotkey(model.settings.hotkey)

        if let dir = UISnapshot.requestedDirectory {
            UISnapshot(model: model, delegate: self, directory: dir).run()
            return
        }
        if !model.settings.onboardingDone { showOnboarding() }
    }

    func showOnboarding() {
        WindowManager.shared.showOnboarding(model: model) { [weak self] task in
            guard let self else { return }
            // Not started (a permission is missing, say): the bar shows why, with the task kept.
            if !self.model.start(task) { self.commandBar.show(prefill: task) }
        }
    }

    /// Registers the shortcut and keeps the result, so Settings and the menu can say when
    /// it is not working.
    private func registerHotkey(_ spec: HotkeySpec) {
        model.noteHotkeyRegistered(HotkeyCenter.shared.register(spec))
    }

    func showSettings() { WindowManager.shared.showSettings(model: model) }
    func showPermissions() { WindowManager.shared.showPermissions(model: model) }
}

struct MenuContent: View {
    let model: AppModel
    let delegate: AppDelegate

    var body: some View {
        if model.isRunning {
            Text(model.hud.title)
            Button("Stop") { model.stop() }
            Divider()
        } else {
            Text(RunPreflight.statusLine(missing: model.missingRunPermissions, setupName: model.setupName))
        }
        Text(model.screenLine)
        if !model.hotkeyAvailable {
            Text(HotkeyNotice.menuLine(model.settings.hotkey))
        }
        Button(model.hotkeyAvailable ? "New Task…  \(model.settings.hotkey.display)" : "New Task…") { delegate.commandBar.show() }
            .disabled(model.isRunning)
        let recent = model.recent.latest()
        if !recent.isEmpty {
            Menu("Recent") {
                ForEach(recent) { run in
                    Button { delegate.commandBar.show(prefill: run.task) } label: {
                        Label(run.menuTitle, systemImage: run.symbol)
                    }
                }
            }
            .disabled(model.isRunning)
        }
        Divider()
        Button("Settings…") { delegate.showSettings() }
            .keyboardShortcut(",")
        Button("Permissions…") { delegate.showPermissions() }
        Button("Welcome Guide…") { delegate.showOnboarding() }
        Button("Show Audit Log") {
            let url = model.settings.auditURL
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        Divider()
        Button("Quit Second Hand") {
            model.stop()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
