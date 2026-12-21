import AppKit
import SecondHandCore
import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

/// `--render-screens <folder>`: builds every screen's real view in the window or panel
/// the app really uses, with fixed test state, writes a PNG of each at 2x and an
/// `index.json`, and exits 0. It registers nothing, asks for and polls no permission,
/// touches no Keychain and no settings on disk, starts no capture and no network, so it
/// is safe to run while the app itself is running. The windows are never shown: they
/// are drawn offscreen at zero opacity and ignore the mouse.
@MainActor
enum ScreenRenderer {
    private static var delegate: RenderDelegate?

    static func run(directory: URL) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: .aqua)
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
        // Onboarding, each step; step 2 with the owner's 7 presets, then 10 and 30.
        for step in 0..<OnboardingView.titles.count {
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: 7), settings: Fixtures.settings(preset: Fixtures.userPresetID))
            try await window("onboarding-step\(step + 1)", screen: "Onboarding", state: "Step \(step + 1), 7 presets") {
                WindowManager.makeWindow(id: "onboarding", title: "Welcome to Second Hand") {
                    OnboardingView(model: model, onFinish: {}, onTestRun: { _ in }, initialStep: step)
                }
            }
        }
        for count in [10, 30] {
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: count), settings: Fixtures.settings(preset: Fixtures.userPresetID))
            try await window("onboarding-step2-\(count)-presets", screen: "Onboarding", state: "Step 2, \(count) presets") {
                WindowManager.makeWindow(id: "onboarding", title: "Welcome to Second Hand") {
                    OnboardingView(model: model, onFinish: {}, onTestRun: { _ in }, initialStep: 1)
                }
            }
        }

        // Permissions window.
        for (name, state, perms) in [("permissions-none", "None granted", Fixtures.permissions(granted: [])),
                                     ("permissions-all", "All granted", Fixtures.permissions(granted: Set(PermissionKind.allCases)))] {
            let model = Fixtures.model(permissions: perms)
            try await window(name, screen: "Permissions", state: state) {
                WindowManager.makeWindow(id: "permissions", title: "Permissions") { PermissionsView(model: model.permissions) }
            }
        }

        // Settings, every tab.
        for (count, url) in [(10, RuntimeCatalog.localBaseURL.absoluteString), (30, RuntimeCatalog.localBaseURL.absoluteString),
                             (7, Fixtures.longServerURL)] {
            var settings = Fixtures.settings(preset: url == Fixtures.longServerURL ? "local" : Fixtures.userPresetID)
            settings.compatibleBaseURL = url
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: count), settings: settings)
            let state = url == Fixtures.longServerURL ? "Setup, local preset, long server URL" : "Setup, \(count) presets"
            let name = url == Fixtures.longServerURL ? "settings-setup-long-url" : "settings-setup-\(count)-presets"
            try await window(name, screen: "Settings", state: state) {
                WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: model, tab: .setup) }
            }
        }
        do {
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: 30), settings: Fixtures.settings(preset: Fixtures.userPresetID))
            try await window("settings-setup-30-presets-min-size", screen: "Settings", state: "Setup, 30 presets, smallest window") {
                let w = WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: model, tab: .setup) }
                w.setContentSize(WindowManager.settingsMinSize)
                return w
            }
        }
        for (tab, name, state) in [(SettingsTab.keys, "settings-keys", "API Keys"),
                                   (.general, "settings-general", "General, shortcut not available, voice off"),
                                   (.permissions, "settings-permissions", "Permissions, two granted")] {
            let model = Fixtures.model(voice: .needsNewerSystem,
                                       permissions: Fixtures.permissions(granted: [.accessibility, .microphone]))
            model.loadPreview(hotkeyAvailable: false)
            try await window(name, screen: "Settings", state: state) {
                WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: model, tab: tab) }
            }
        }

        // Settings tabs again in a very tall window, so everything below the fold shows.
        do {
            var longURL = Fixtures.settings(preset: "local")
            longURL.compatibleBaseURL = Fixtures.longServerURL
            let tall: [(SettingsTab, String, String, AppModel)] = [
                (.setup, "settings-setup-long-url-full", "Setup, long server URL, whole page",
                 Fixtures.model(catalog: Fixtures.catalog(shown: 30), settings: longURL)),
                (.general, "settings-general-full", "General, whole page", {
                    let m = Fixtures.model(voice: .needsNewerSystem)
                    m.loadPreview(hotkeyAvailable: false)
                    return m
                }()),
            ]
            for (tab, name, state, model) in tall {
                try await window(name, screen: "Settings", state: state) {
                    let w = WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: model, tab: tab) }
                    w.setContentSize(NSSize(width: WindowManager.settingsSize.width, height: 1500))
                    return w
                }
            }
        }

        // Command bar.
        let bar: [(String, String, AppModel)] = [
            ("command-bar-empty", "Empty, no history", Fixtures.model()),
            ("command-bar-recent", "Empty, five recent runs", {
                let m = Fixtures.model()
                m.loadPreview(recent: Fixtures.recentRuns())
                return m
            }()),
            ("command-bar-typed", "Text typed", {
                let m = Fixtures.model()
                m.loadPreview(recent: Fixtures.recentRuns(), commandText: Fixtures.longTask)
                return m
            }()),
            ("command-bar-permission", "Missing permission", Fixtures.model(permissions: Fixtures.permissions(granted: [.accessibility, .inputMonitoring]))),
            ("command-bar-caution", "Caution banner (grade C setup)",
             Fixtures.model(settings: Fixtures.settings(preset: "openai"), keys: [.openAI])),
        ]
        for (name, state, model) in bar {
            try await window(name, screen: "Command bar", state: state) { FloatingPanel.commandBar(Fixtures.commandBar(model)) }
        }
        do {
            let model = Fixtures.model(catalog: Fixtures.catalog(shown: 30), settings: Fixtures.settings(preset: Fixtures.userPresetID))
            try await window("command-bar-presets-30", screen: "Command bar", state: "Setup chip menu, 30 presets") {
                let p = FloatingPanel(focusable: false)
                let host = NSHostingView(rootView: PresetMenu(model: model, onPick: {}, onOpenSettings: {}))
                p.contentView = host
                p.setContentSize(host.fittingSize)
                return p
            }
        }

        // HUD.
        for (name, state, hud) in Fixtures.huds() {
            let model = Fixtures.model()
            model.loadPreview(hud: hud)
            try await window(name, screen: "HUD", state: state) {
                let p = FloatingPanel.hud(HUDView(model: model))
                if let host = p.contentView { p.setContentSize(host.fittingSize) }
                return p
            }
        }
    }

    // MARK: Drawing

    /// Draws `make()`'s window (title bar included) into a 2x PNG named `name`.
    private func window(_ name: String, screen: String, state: String, _ make: () -> NSWindow) async throws {
        let w = make()
        w.alphaValue = 0
        w.ignoresMouseEvents = true
        w.orderFrontRegardless()
        w.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(400)) // SwiftUI settles on the run loop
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
        // Materials draw nothing offscreen: a plain backdrop keeps the text readable.
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            (w is FloatingPanel ? NSColor(white: 0.86, alpha: 1) : NSColor.windowBackgroundColor).setFill()
            bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw RenderError("no PNG for \(name)") }
        let file = "\(name).png"
        try png.write(to: directory.appending(path: file))
        entries.append(["file": file, "screen": screen, "state": state,
                        "width": Int(bounds.width), "height": Int(bounds.height), "scale": 2])
        w.orderOut(nil)
        w.close()
    }
}

private struct RenderError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// Fixed test state for the renders. Nothing here is user data.
@MainActor
private enum Fixtures {
    static let userPresetID = "my-gateway"
    static let longTask = "Rename the three photos in the open Finder window to the date in their Date Modified column, then sort the folder by name"
    static let longServerURL = "https://models.example.internal.corp.example.com:8443/api/openai-compatible/v1"

    /// The bundled catalog (with the runtime's extras), one user preset with a long
    /// summary, and test presets until `shown` runnable presets are listed.
    static func catalog(shown: Int) -> ModelCatalog {
        var cat = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())
        let actor = cat.presets.first { $0.id == "anthropic-fast" }?.setup ?? ModelSetup(actor: ModelChoice(provider: .anthropic, modelID: "x"))
        // The user preset runs on its own gateway model, so the role labels it shows are truthful.
        let gateway = ModelChoice(provider: .openAICompatible, modelID: "gateway/fast-model")
        cat = cat.merging(ModelCatalog(models: [
            CatalogModel(provider: .openAICompatible, modelID: gateway.modelID, displayName: "Gateway Fast Model", vision: true,
                         firstTokenMs: 700, grounding: .B),
        ]))
        var extra = [CatalogPreset(id: userPresetID, name: "My Gateway Fast",
                                   summary: "A fast model through my own OpenAI-compatible gateway acts; the other roles use the same model. Needs the gateway's base URL and its token.",
                                   setup: ModelSetup(actor: gateway))]
        let runnable = cat.presets.filter { RuntimeCatalog.isRunnable($0, catalog: cat) }.count + 1
        for i in 0..<max(0, shown - runnable) {
            extra.append(CatalogPreset(id: "test-\(i)", name: "Test preset \(i + 1)",
                                       summary: i % 3 == 0 ? "Short summary." : "A longer summary that needs two lines in the list so wrapping can be checked at this width.",
                                       setup: actor))
        }
        cat = cat.merging(ModelCatalog(presets: extra))
        return cat
    }

    static func settings(preset: String = "anthropic-fast") -> AppSettings {
        var s = AppSettings(presetID: preset)
        s.onboardingDone = true
        return s
    }

    static func permissions(granted: Set<PermissionKind> = Set(PermissionKind.allCases)) -> [PermissionKind: PermissionState] {
        Dictionary(uniqueKeysWithValues: PermissionKind.allCases.map { ($0, granted.contains($0) ? .granted : .denied) })
    }

    static func model(catalog: ModelCatalog = catalog(shown: 7), settings: AppSettings = settings(),
                      keys: Set<ProviderKind> = [.anthropic], voice: VoiceAvailability? = .ready,
                      permissions: [PermissionKind: PermissionState] = permissions()) -> AppModel {
        AppModel(store: MemorySettingsStore(settings),
                 preview: AppModel.Preview(catalog: catalog, storedKeys: keys, voiceAvailability: voice, permissions: permissions))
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
        func running() -> HUDState {
            var h = HUDState(task: longTask, startedAt: Date().addingTimeInterval(-14))
            h.apply(.started(task: longTask))
            h.apply(.state(.acting))
            h.apply(.command(click))
            return h
        }
        var ready = HUDState(task: longTask, startedAt: Date().addingTimeInterval(-1))
        ready.apply(.preparing)
        var working = running()
        working.apply(.say("I can see the Finder window with three photos. I will rename the first one to its Date Modified value, then do the other two the same way, and check the names when I am done."))
        var confirm = running()
        confirm.apply(.prompt(.confirm("Click \"Send\" in Mail to email the weekly report to the whole team?")))
        var question = running()
        question.apply(.prompt(.question("There are two folders named Photos. Which one should I use, the one on the Desktop or the one in Documents?")))
        var paused = running()
        paused.apply(.paused(.userTookOver(.mouse)))
        var done = running()
        done.apply(.finished(.done(summary: "Renamed IMG_0412, IMG_0413 and IMG_0415 to 2026-12-01, 2026-12-03 and 2026-12-04.", verified: true)))
        var failed = running()
        failed.apply(.paused(.error("The model provider returned an error.")))
        failed.apply(.finished(.failed("""
            The model provider returned HTTP 529 (overloaded) three times in a row.
            Second Hand stopped so it would not act on an old screen.
            Try again in a minute, or switch to another setup in Settings.
            """)))
        return [("hud-getting-ready", "Getting ready, long task", ready),
                ("hud-working-say", "Working, three-line say", working),
                ("hud-confirm", "Confirmation prompt", confirm),
                ("hud-question", "Question prompt", question),
                ("hud-paused", "Paused after takeover", paused),
                ("hud-done", "Done", done),
                ("hud-failed", "Long multi-line failure", failed)]
    }
}
