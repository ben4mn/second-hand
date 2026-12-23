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
            // A QA copy has its own icon, so it is never taken for the real app. Filled while a
            // task runs, and while a session that stays open listens for the next request.
            Image(systemName: AppIdentity.isTestCopy(bundleID: Bundle.main.bundleIdentifier) ? "testtube.2"
                : delegate.model.isRunning || delegate.model.listensForNextRequest ? "hand.point.up.left.fill" : "hand.point.up.left")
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
        model.onAnswerHold = { [weak self] in self?.hud.answered() }
        model.onOpenSettings = { [weak self] in self?.showSettings() }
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
        watchPermissions()
        // Our own restart comes back to the window it left; macOS's "Quit & Reopen" during
        // a grant (the return flag) comes back to the permission list. Both with fresh state.
        let resume = ResumeStore()
        let point = resume.load()
        if point != nil { resume.clear() }
        switch LaunchWindow.decide(resume: point, grantPending: model.permissions.launchedWithGrantPending,
                                   onboardingDone: model.settings.onboardingDone) {
        case .permissions?: showPermissions()
        case .onboarding(let step)?: showOnboarding(step: step) // opens by itself while the guide is not done
        case .settingsPermissions?: showSettings(tab: .permissions)
        case nil: break
        }
        // Which keys are saved, by name only, once: after the first window, off the main
        // thread. Until it is read the menu says "Checking…", never a guess.
        DispatchQueue.main.async { [model] in model.loadKeysIfNeeded() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        WindowManager.shared.isTerminating = true // closing windows now keeps the resume point
        return .terminateNow
    }

    /// Permission state is checked when the app becomes active (with the live probe, so a
    /// switch turned on in System Settings shows) and when the menu bar menu opens (opening
    /// it does not activate the app), on top of the center's polls.
    private func watchPermissions() {
        let center = NotificationCenter.default
        let permissions = model.permissions
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                _ = Task { await permissions.appBecameActive() }
            }
        }
        let model = self.model
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                permissions.refresh()
                model.loadKeysIfNeeded() // the state line reads which keys are saved (names only)
            }
        }
        permissions.onStatusChange = { _, status in
            WindowManager.shared.permissionStatusChanged(status, center: permissions)
        }
    }

    func showOnboarding(step: Int = 0) {
        WindowManager.shared.showOnboarding(model: model, step: step) { [weak self] task in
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

    /// Settings at `tab` (the menu's state line leads there).
    func showSettings(tab: SettingsTab) {
        model.showSettingsTab(tab)
        showSettings()
    }
    func showPermissions() { WindowManager.shared.showPermissions(model: model) }
}

/// "Second Hand 0.3.0 (test build 1)": the version and the build marker from Info.plist.
enum AppVersion {
    static var line: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return AppVersionLine.text(name: info["CFBundleDisplayName"] as? String, version: info["CFBundleShortVersionString"] as? String,
                                   marker: info["SHBuildMarker"] as? String)
    }
}

struct MenuContent: View {
    let model: AppModel
    let delegate: AppDelegate

    var body: some View {
        if model.isRunning {
            Text(model.hud.title)
            Button("Stop") { model.stop() }
            Divider()
        } else if model.waitsForNextRequest {
            // The session waits for the next request: "Listening" while the microphone is on,
            // else the result's headline, as the pill says. Stop ends the session.
            Text(model.listensForNextRequest ? NextRequestCopy.listeningTitle : model.hud.title)
            Button("Stop") { model.stop() }
            Divider()
        } else {
            // "Ready" only when the setup can run; otherwise the state leads to its fix.
            let state = model.menuState
            if let fix = state.fix {
                Button(state.line(setupName: model.setupName)) {
                    switch fix {
                    case .setup: delegate.showSettings(tab: .setup)
                    case .apiKeys: delegate.showSettings(tab: .keys)
                    case .permissions: delegate.showPermissions()
                    }
                }
            } else {
                Text(state.line(setupName: model.setupName))
            }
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
        Text(AppVersion.line) // a test build cannot pass for a release
        Button("Quit Second Hand") {
            model.stop()
            ResumeStore().clear() // a quit by hand reopens nothing next time
            model.permissions.forgetPendingGrant()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
