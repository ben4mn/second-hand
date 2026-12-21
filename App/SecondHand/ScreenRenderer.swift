import AppKit
import CryptoKit
import SecondHandCore
import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

/// `--render-screens <folder>`: builds every screen's real view in the window or panel
/// the app really uses, with fixed test state, writes a PNG of each at 2x and an
/// `index.json`, and exits 0. It registers nothing, asks for and polls no permission,
/// touches no Keychain and no settings on disk, starts no capture and no network, so it
/// is safe to run while the app itself is running. The windows are never shown: they
/// are drawn offscreen at zero opacity and ignore the mouse. Controls draw as in the
/// key window, so primary buttons can be judged. Two different states that render to
/// the same bytes fail the run (exit 1): a list that did not show its length, say.
@MainActor
enum ScreenRenderer {
    private static var delegate: RenderDelegate?

    static func run(directory: URL) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let d = RenderDelegate(directory: directory)
        delegate = d
        app.delegate = d
        app.run()
        exit(0)
    }
}

@MainActor
private final class RenderDelegate: NSObject, NSApplicationDelegate {
    let directory: URL
    private var entries: [[String: Any]] = []
    private var digests: [String: String] = [:]

    init(directory: URL) { self.directory = directory }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await renderAll()
                let data = try JSONSerialization.data(withJSONObject: ["screens": entries], options: [.prettyPrinted, .sortedKeys])
                try data.write(to: directory.appending(path: "index.json"))
                print("Rendered \(entries.count) screens to \(directory.path)")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("render failed: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    // MARK: Screens

    private func renderAll() async throws {
        // Onboarding, each step, with the owner's 7 presets and his own preset chosen.
        for step in 0..<OnboardingView.titles.count {
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.gatewaySettings())
            try await onboarding("onboarding-step\(step + 1)", state: "Step \(step + 1), 7 presets, own gateway setup", model, step: step)
        }
        // Long lists: the last preset is chosen, so the list shows its end and its length.
        for count in [10, 30] {
            let cat = Fixtures.catalog(shown: count)
            let model = Fixtures.model(catalog: cat, settings: Fixtures.settings(preset: Fixtures.lastPresetID(cat)))
            try await onboarding("onboarding-step2-\(count)-presets", state: "Step 2, \(count) presets, last one chosen", model, step: 1)
        }
        do {
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.gatewaySettings(),
                                       permissions: await Fixtures.center(usable: [.accessibility, .microphone], waiting: .screenRecording))
            try await onboarding("onboarding-step1-waiting", state: "Step 1, Screen Recording waiting", model, step: 0)
        }

        // Permissions window.
        let permissionStates: [(String, String, PermissionCenter)] = [
            ("permissions-none", "None granted", await Fixtures.center(usable: [])),
            ("permissions-waiting", "Screen Recording waiting for you", await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], waiting: .screenRecording)),
            ("permissions-waiting-long", "Input Monitoring waiting 25 s (stale-entry help)", await Fixtures.center(usable: [.accessibility, .microphone, .screenRecording], waiting: .inputMonitoring, waitedSeconds: 25)),
            ("permissions-restart", "Screen Recording granted, restart needed", await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], restart: .screenRecording)),
            ("permissions-all", "All granted", await Fixtures.center(usable: Set(AppPermission.allCases))),
        ]
        for (name, state, center) in permissionStates {
            let model = Fixtures.model(permissions: center)
            try await window(name, screen: "Permissions", state: state) {
                WindowManager.makeWindow(id: "permissions", title: "Permissions") {
                    PermissionsView(center: model.permissions).renderedActive()
                }
            }
        }

        // Settings, every tab.
        do {
            let cat = Fixtures.catalog(shown: 30)
            try await settings("settings-setup-gateway", state: "Setup, own gateway setup chosen",
                               Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.gatewaySettings()), tab: .setup)
            try await settings("settings-setup-30-presets", state: "Setup, 30 presets, last one chosen",
                               Fixtures.model(catalog: cat, settings: Fixtures.settings(preset: Fixtures.lastPresetID(cat))), tab: .setup)
            var local = Fixtures.settings(preset: "local")
            local.compatibleBaseURL = Fixtures.longServerURL
            let localModel = Fixtures.model(settings: local)
            try await settings("settings-setup-long-url", state: "Setup, local preset, long loopback server URL", localModel, tab: .setup)
            try await settings("settings-setup-long-url-full", state: "Setup, local preset, long URL, whole page", localModel, tab: .setup, height: 1500)
            try await settings("settings-setup-min-size", state: "Setup, smallest window",
                               Fixtures.model(catalog: cat, settings: Fixtures.gatewaySettings()), tab: .setup, size: WindowManager.settingsMinSize)
        }
        try await settings("settings-keys", state: "API Keys, own gateway setup",
                           Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.gatewaySettings(), keys: [.openAICompatible]), tab: .keys)
        do {
            let model = Fixtures.model(voice: .needsNewerSystem)
            model.loadPreview(hotkeyAvailable: false)
            try await settings("settings-general", state: "General, shortcut not available, voice off", model, tab: .general)
            try await settings("settings-general-full", state: "General, whole page", model, tab: .general, height: 1500)
        }
        try await settings("settings-permissions", state: "Permissions, two granted, one restart needed",
                           Fixtures.model(permissions: await Fixtures.center(usable: [.accessibility, .microphone], restart: .screenRecording)),
                           tab: .permissions)

        // Command bar.
        let bar: [(String, String, AppModel)] = [
            ("command-bar-empty", "Empty, no history", Fixtures.model()),
            ("command-bar-recent", "Empty, five recent runs", {
                let m = Fixtures.model()
                m.loadPreview(recent: Fixtures.recentRuns())
                return m
            }()),
            ("command-bar-typed", "Long text typed", {
                let m = Fixtures.model()
                m.loadPreview(recent: Fixtures.recentRuns(), commandText: Fixtures.longTask)
                return m
            }()),
            ("command-bar-permission", "Missing permission", Fixtures.model(permissions: await Fixtures.center(usable: [.accessibility, .inputMonitoring, .microphone]))),
            ("command-bar-restart", "Screen Recording needs a restart",
             Fixtures.model(permissions: await Fixtures.center(usable: [.accessibility, .inputMonitoring, .microphone], restart: .screenRecording))),
            ("command-bar-caution", "Caution banner (grade C setup)",
             Fixtures.model(settings: Fixtures.settings(preset: "openai"), keys: [.openAI])),
        ]
        for (name, state, model) in bar {
            try await window(name, screen: "Command bar", state: state) { FloatingPanel.commandBar(Fixtures.commandBar(model).renderedActive()) }
        }
        do {
            let cat = Fixtures.catalog(shown: 30)
            let model = Fixtures.model(catalog: cat, settings: Fixtures.gatewaySettings())
            try await window("command-bar-presets-30", screen: "Command bar", state: "Setup chip menu, 30 presets") {
                let p = FloatingPanel(focusable: false)
                let host = NSHostingView(rootView: PresetMenu(model: model, onPick: {}, onOpenSettings: {}).renderedActive())
                p.contentView = host
                p.setContentSize(host.fittingSize)
                return p
            }
        }

        // HUD.
        for (name, state, hud) in Fixtures.huds() {
            let model = Fixtures.model()
            model.loadPreview(hud: hud)
            try await window(name, screen: "HUD", state: state) { Self.hudPanel(model) }
        }

        // Dark mode, for the key screens.
        let dark: [(String, String, () async -> NSWindow)] = [
            ("dark-onboarding-step2", "Onboarding step 2", {
                let m = Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.gatewaySettings())
                return WindowManager.makeWindow(id: "onboarding", title: "Welcome to Second Hand") {
                    OnboardingView(model: m, onFinish: {}, onTestRun: { _ in }, initialStep: 1).renderedActive()
                }
            }),
            ("dark-permissions-waiting", "Permissions, one waiting", {
                let m = Fixtures.model(permissions: await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], waiting: .screenRecording))
                return WindowManager.makeWindow(id: "permissions", title: "Permissions") { PermissionsView(center: m.permissions).renderedActive() }
            }),
            ("dark-settings-setup", "Settings, Setup", {
                let m = Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.gatewaySettings())
                return WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: m, tab: .setup).renderedActive() }
            }),
            ("dark-settings-general", "Settings, General", {
                let m = Fixtures.model(voice: .needsNewerSystem)
                m.loadPreview(hotkeyAvailable: false)
                return WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: m, tab: .general).renderedActive() }
            }),
            ("dark-command-bar-permission", "Command bar, missing permission", {
                let m = Fixtures.model(permissions: await Fixtures.center(usable: [.accessibility, .inputMonitoring, .microphone]))
                return FloatingPanel.commandBar(Fixtures.commandBar(m).renderedActive())
            }),
            ("dark-command-bar-caution", "Command bar, caution", {
                let m = Fixtures.model(settings: Fixtures.settings(preset: "openai"), keys: [.openAI])
                return FloatingPanel.commandBar(Fixtures.commandBar(m).renderedActive())
            }),
            ("dark-hud-confirm", "HUD, confirmation", {
                let m = Fixtures.model()
                m.loadPreview(hud: Fixtures.huds().first { $0.0 == "hud-confirm" }!.2)
                return Self.hudPanel(m)
            }),
            ("dark-hud-failed", "HUD, failure", {
                let m = Fixtures.model()
                m.loadPreview(hud: Fixtures.huds().first { $0.0 == "hud-failed" }!.2)
                return Self.hudPanel(m)
            }),
        ]
        for (name, state, make) in dark {
            let w = await make()
            try await window(name, screen: "Dark mode", state: state, dark: true) { w }
        }
    }

    private static func hudPanel(_ model: AppModel) -> NSWindow {
        let p = FloatingPanel.hud(HUDView(model: model).renderedActive())
        if let host = p.contentView { p.setContentSize(host.fittingSize) }
        return p
    }

    private func onboarding(_ name: String, state: String, _ model: AppModel, step: Int) async throws {
        try await window(name, screen: "Onboarding", state: state) {
            WindowManager.makeWindow(id: "onboarding", title: "Welcome to Second Hand") {
                OnboardingView(model: model, onFinish: {}, onTestRun: { _ in }, initialStep: step).renderedActive()
            }
        }
    }

    private func settings(_ name: String, state: String, _ model: AppModel, tab: SettingsTab, height: CGFloat? = nil,
                          size: NSSize? = nil) async throws {
        try await window(name, screen: "Settings", state: state) {
            let w = WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: model, tab: tab).renderedActive() }
            if let size { w.setContentSize(size) }
            if let height { w.setContentSize(NSSize(width: WindowManager.settingsSize.width, height: height)) }
            return w
        }
    }

    // MARK: Drawing

    /// Draws `make()`'s window (title bar included) into a 2x PNG named `name`.
    private func window(_ name: String, screen: String, state: String, dark: Bool = false, _ make: () -> NSWindow) async throws {
        let w = make()
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.appearance = appearance
        w.alphaValue = 0
        w.ignoresMouseEvents = true
        w.orderFrontRegardless()
        w.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(450)) // SwiftUI settles on the run loop (and lists scroll to the choice)
        if let panel = w as? FloatingPanel, let host = panel.contentView { panel.setContentSize(host.fittingSize) }
        w.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        guard let view = w.contentView?.superview ?? w.contentView else { throw RenderError("no view for \(name)") }
        let bounds = view.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw RenderError("no bitmap for \(name)")
        }
        rep.size = bounds.size
        // Materials draw nothing offscreen: a plain backdrop in the right appearance.
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                (w is FloatingPanel ? NSColor.underPageBackgroundColor : NSColor.windowBackgroundColor).setFill()
                bounds.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RenderError("no PNG for \(name)") }
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        if let other = digests[digest] { throw RenderError("\(name) and \(other) rendered to the same bytes: the state does not show") }
        digests[digest] = name
        let file = "\(name).png"
        try png.write(to: directory.appending(path: file))
        entries.append(["file": file, "screen": screen, "state": state, "appearance": dark ? "dark" : "light",
                        "width": Int(bounds.width), "height": Int(bounds.height), "scale": 2])
        w.orderOut(nil)
        w.close()
    }
}

private struct RenderError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

private extension View {
    /// Controls draw as in the key window (primary buttons in the accent colour).
    func renderedActive() -> some View { environment(\.controlActiveState, .key) }
}

/// Permission answers fixed for the renders: no system calls.
@MainActor
private final class FixedPermissionSystem: PermissionSystem {
    var usable: Set<AppPermission>
    var live: [AppPermission: Bool] = [:]
    init(usable: Set<AppPermission>) { self.usable = usable }
    func isUsable(_ p: AppPermission) -> Bool { usable.contains(p) }
    func liveState(_ p: AppPermission) async -> Bool? { live[p] }
    func neverAsked(_ p: AppPermission) -> Bool? { false }
    func showSystemRequest(_ p: AppPermission) {}
    func openSettings(_ p: AppPermission) {}
    func reset(_ p: AppPermission, bundleID: String) async -> Bool { true }
}

private struct NoAskedStore: AskedStore {
    func wasAsked(_ p: AppPermission) -> Bool { true }
    func setAsked(_ p: AppPermission, _ value: Bool) {}
}

@MainActor
private final class RenderClock { var now = Date() }

/// Fixed test state for the renders. Nothing here is user data.
@MainActor
private enum Fixtures {
    static let userPresetID = "my-gateway"
    static let gatewayURL = "https://gateway.example.com/v1"
    static let longTask = "Rename the three photos in the open Finder window to the date in their Date Modified column, then sort the folder by name and open the newest one in Preview so I can check it"
    static let longServerURL = "http://127.0.0.1:11434/v1/openai-compatible/team-gateway/models/with-a-long-path-for-testing/and-more"

    /// The bundled catalog (with the runtime's extras), one user preset with a long
    /// summary on its own gateway model, and test presets until `shown` runnable presets
    /// are listed.
    static func catalog(shown: Int) -> ModelCatalog {
        var cat = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
        let gateway = ModelChoice(provider: .openAICompatible, modelID: "gateway/fast-model")
        cat = cat.merging(ModelCatalog(models: [
            CatalogModel(provider: .openAICompatible, modelID: gateway.modelID, displayName: "Gateway Fast Model", vision: true,
                         firstTokenMs: 700, grounding: .B),
        ]))
        var extra = [CatalogPreset(id: userPresetID, name: "My Gateway Fast",
                                   summary: "A fast model through my own OpenAI-compatible gateway acts; the other roles use the same model. Needs the gateway's base URL and its token.",
                                   setup: ModelSetup(actor: gateway))]
        let runnable = cat.presets.filter { RuntimeCatalog.isRunnable($0, catalog: cat) }.count + 1
        let actor = cat.presets.first { $0.id == "anthropic-fast" }?.setup ?? ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "x"))
        for i in 0..<max(0, shown - runnable) {
            extra.append(CatalogPreset(id: "test-\(i)", name: "Test setup \(i + 1)",
                                       summary: i % 3 == 0 ? "Short summary." : "A longer summary that needs two lines in the list so wrapping can be checked at this width.",
                                       setup: actor))
        }
        return cat.merging(ModelCatalog(presets: extra))
    }

    static func lastPresetID(_ cat: ModelCatalog) -> String {
        cat.presets.last { RuntimeCatalog.isRunnable($0, catalog: cat) }?.id ?? "anthropic-fast"
    }

    static func settings(preset: String = "anthropic-fast") -> AppSettings {
        var s = AppSettings(presetID: preset)
        s.onboardingDone = true
        return s
    }

    /// The owner's case: his own gateway preset on a remote OpenAI-compatible server.
    static func gatewaySettings() -> AppSettings {
        var s = settings(preset: userPresetID)
        s.compatibleBaseURL = gatewayURL
        return s
    }

    /// Permissions: `usable` granted; `waiting` pressed Grant (`waitedSeconds` ago);
    /// `restart` granted in System Settings but not usable in this process.
    static func center(usable: Set<AppPermission> = Set(AppPermission.allCases), waiting: AppPermission? = nil,
                       waitedSeconds: TimeInterval = 2, restart: AppPermission? = nil) async -> PermissionCenter {
        let system = FixedPermissionSystem(usable: usable)
        let clock = RenderClock()
        let center = PermissionCenter(system: system, asked: NoAskedStore(), autoPoll: false, now: { clock.now })
        if let waiting {
            center.grant(waiting)
            clock.now = clock.now.addingTimeInterval(waitedSeconds)
            center.refresh()
        }
        if let restart {
            system.live[restart] = true
            await center.tick()
        }
        return center
    }

    static func model(catalog: ModelCatalog = catalog(shown: 7), settings: AppSettings = settings(),
                      keys: Set<ProviderKind> = [.anthropic], voice: VoiceAvailability? = .ready,
                      permissions: PermissionCenter? = nil) -> AppModel {
        let center = permissions
            ?? PermissionCenter(system: FixedPermissionSystem(usable: Set(AppPermission.allCases)), asked: NoAskedStore(), autoPoll: false)
        return AppModel(store: MemorySettingsStore(settings),
                        preview: AppModel.Preview(catalog: catalog, storedKeys: keys, voiceAvailability: voice, permissions: center))
    }

    static func commandBar(_ model: AppModel) -> CommandBarView {
        CommandBarView(model: model, onRun: { _ in }, onClose: {}, onOpenSettings: {}, onOpenPermissions: {})
    }

    static func recentRuns() -> RecentRuns {
        var r = RecentRuns()
        let now = Date()
        r.record(task: "Write a packing list in TextEdit for a weekend at the beach", result: RunResult(.done(summary: "Typed the list", verified: true)),
                 duration: 11, finishedAt: now.addingTimeInterval(-3 * 3600))
        r.record(task: "Send the weekly report to the team", result: RunResult(.failed("No API key for Anthropic")),
                 duration: 2, finishedAt: now.addingTimeInterval(-50 * 60))
        r.record(task: "Tidy the desktop into folders by kind", result: RunResult(.stopped), duration: 40, finishedAt: now.addingTimeInterval(-20 * 60))
        r.record(task: longTask, result: RunResult(.done(summary: "Renamed 3 photos", verified: true)), duration: 10,
                 finishedAt: now.addingTimeInterval(-4 * 60))
        r.record(task: "Open TextEdit and type hello", result: RunResult(.done(summary: "", verified: nil)), duration: 6, finishedAt: now)
        return r
    }

    static func huds() -> [(String, String, HUDState)] {
        let click = ParsedCommand(seq: 3, frame: FrameID(4), sourceLine: "click 812,96",
                                  command: .click(at: ActionPoint(812, 96), button: .left, count: 1))
        let start = Date().addingTimeInterval(-14) // the pill's clock reads about 0:14
        func running() -> HUDState {
            var h = HUDState(task: longTask, startedAt: start)
            h.apply(.started(task: longTask), now: start)
            h.apply(.state(.acting), now: start)
            h.apply(.command(click), now: start)
            return h
        }
        var ready = HUDState(task: longTask, startedAt: start)
        ready.apply(.preparing, now: start)
        var working = running()
        working.apply(.say("I can see the Finder window with three photos. I will rename the first one to its Date Modified value, then do the other two the same way, and check the names when I am done."))
        var confirm = running()
        confirm.apply(.prompt(.confirm("Click \"Send\" in Mail to email the weekly report to the whole team?")))
        var question = running()
        question.apply(.prompt(.question("There are two folders named Photos. Which one should I use, the one on the Desktop or the one in Documents?")))
        var paused = running()
        paused.apply(.paused(.userTookOver(.mouse)))
        var done = running()
        done.apply(.finished(.done(summary: "Renamed IMG_0412, IMG_0413 and IMG_0415 to 2026-12-01, 2026-12-03 and 2026-12-04.", verified: true)),
                   now: start.addingTimeInterval(14))
        var failed = running()
        failed.apply(.paused(.error("The model provider returned an error.")))
        failed.apply(.finished(.failed("""
            The model provider returned HTTP 529 (overloaded) three times in a row.
            Second Hand stopped so it would not act on an old screen.
            Try again in a minute, or switch to another setup in Settings.
            """)), now: start.addingTimeInterval(14))
        return [("hud-getting-ready", "Getting ready, long task", ready),
                ("hud-working-say", "Working, three-line say", working),
                ("hud-confirm", "Confirmation prompt", confirm),
                ("hud-question", "Question prompt", question),
                ("hud-paused", "Paused after takeover", paused),
                ("hud-done", "Done", done),
                ("hud-failed", "Long multi-line failure", failed)]
    }
}
