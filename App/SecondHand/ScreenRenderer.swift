import AppKit
import CryptoKit
import SecondHandAgent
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
/// the same bytes fail the run (exit 1): a list that did not show its length, say. So does
/// a control a screen reader could not name (`AccessibilityAudit`, written to
/// `accessibility.json`), and a command bar that Accessibility cannot close.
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
    /// Each screen's actionable elements as a screen reader gets them.
    private var accessibility: [[String: Any]] = []
    /// What fails the run once every screen is drawn: unnamed controls, a bar Accessibility cannot close.
    private var accessibilityProblems: [String] = []
    /// The Accessibility API was not available: said once.
    private var auditSkipped = false

    init(directory: URL) { self.directory = directory }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await renderAll()
                let data = try JSONSerialization.data(withJSONObject: ["screens": entries], options: [.prettyPrinted, .sortedKeys])
                try data.write(to: directory.appending(path: "index.json"))
                let ax = try JSONSerialization.data(withJSONObject: ["screens": accessibility, "problems": accessibilityProblems,
                                                                     "skipped": auditSkipped],
                                                    options: [.prettyPrinted, .sortedKeys])
                try ax.write(to: directory.appending(path: "accessibility.json"))
                print("Rendered \(entries.count) screens to \(directory.path)")
                if !accessibilityProblems.isEmpty {
                    throw RenderError("\(accessibilityProblems.count) accessibility problems:\n" + accessibilityProblems.joined(separator: "\n"))
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("render failed: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    // MARK: Screens

    /// One screen in one state. `make` builds a fresh window each time it is called;
    /// `prepare` runs once it has settled, before it is drawn (to scroll to a part of it).
    private struct Shot {
        var name: String
        var screen: String
        var state: String
        var make: @MainActor () async -> NSWindow
        var prepare: (@MainActor (NSWindow) -> Void)?
    }

    /// Every screen, each drawn in light and then in dark ("dark-" in front of its name).
    private func renderAll() async throws {
        for shot in await shots() {
            for dark in [false, true] {
                let w = await shot.make()
                try await window(dark ? "dark-\(shot.name)" : shot.name, screen: shot.screen, state: shot.state, dark: dark,
                                 prepare: shot.prepare) { w }
            }
        }
    }

    private func shots() async -> [Shot] {
        var out: [Shot] = []
        func add(_ name: String, _ screen: String, _ state: String, prepare: (@MainActor (NSWindow) -> Void)? = nil,
                 _ make: @escaping @MainActor () async -> NSWindow) {
            out.append(Shot(name: name, screen: screen, state: state, make: make, prepare: prepare))
        }

        // Onboarding: the owner's flow, his own gateway setup among 7 presets, its key
        // saved (as the API Keys tab and step 4 show it). Step 3 also before it is saved.
        for step in 0..<OnboardingView.titles.count {
            add("onboarding-step\(step + 1)", "Onboarding", "Step \(step + 1), 7 presets, own gateway setup, key saved") {
                Self.onboarding(Fixtures.gatewayModel(), step: step)
            }
        }
        add("onboarding-step3-first-time", "Onboarding", "Step 3, gateway setup, no key saved yet") {
            Self.onboarding(Fixtures.gatewayModel(keys: []), step: 2)
        }
        add("onboarding-step3-key-command", "Onboarding", "Step 3, gateway setup, key from a command") {
            Self.onboarding(Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: []), step: 2)
        }
        add("onboarding-step3-key-command-empty", "Onboarding", "Step 3, key from a command chosen, field still empty") {
            let m = Fixtures.gatewayModel(keys: [])
            m.loadPreview(emptyKeyCommand: true)
            return Self.onboarding(m, step: 2)
        }
        add("onboarding-step3-key-command-passed", "Onboarding", "Step 3, key from a command, Test command passed") {
            let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
            m.loadPreview(keyTest: .passed(command: Fixtures.keyCommand, characters: 43))
            return Self.onboarding(m, step: 2)
        }
        add("onboarding-step3-key-command-failed", "Onboarding", "Step 3, key from a command, Test command failed") {
            let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
            let e = CommandKeyError.failed(status: 1, stderr: "error: not signed in. Run my-gateway-cli login first.")
            m.loadPreview(keyTest: .failed(command: Fixtures.keyCommand, message: e.message, details: e.details))
            return Self.onboarding(m, step: 2)
        }
        add("onboarding-step3-key-command-unsaved", "Onboarding", "Step 3, a command typed and not saved yet (Save)") {
            let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
            m.loadPreview(unsavedKeyCommand: Fixtures.keyCommand + " --profile work")
            return Self.onboarding(m, step: 2)
        }
        add("onboarding-step3-key-command-long", "Onboarding", "Step 3, a command longer than the field: it truncates in the middle") {
            let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
            m.loadPreview(unsavedKeyCommand: Fixtures.keyCommand + " --profile work --region eu-west --scope models.read --output raw --quiet")
            return Self.onboarding(m, step: 2)
        }
        add("onboarding-step3-network", "Onboarding", "Step 3, a server on the local network over https: key optional") {
            Self.onboarding(Fixtures.model(settings: Fixtures.localSettings(Fixtures.networkURL), keys: []), step: 2)
        }
        add("onboarding-step3-http-refused", "Onboarding", "Step 3, plain http to a server elsewhere: no key goes") {
            Self.onboarding(Fixtures.model(settings: Fixtures.localSettings(Fixtures.httpElsewhereURL), keys: []), step: 2)
        }
        add("onboarding-step3-this-mac", "Onboarding", "Step 3, the local setup on this Mac (localhost): Continue on, no key needed said once") {
            Self.onboarding(Fixtures.model(settings: Fixtures.settings(preset: "local"), keys: []), step: 2)
        }
        add("onboarding-step4-no-key", "Onboarding", "Step 4, gateway key not saved yet") {
            Self.onboarding(Fixtures.gatewayModel(keys: []), step: 3)
        }
        add("onboarding-step4-http-refused", "Onboarding", "Step 4, plain http to a server elsewhere: this setup cannot run, and why") {
            Self.onboarding(Fixtures.model(settings: Fixtures.localSettings(Fixtures.httpElsewhereURL), keys: []), step: 3)
        }
        add("onboarding-step4-test-passed", "Onboarding", "Step 4 after the test passed: it says so, Done is the main button") {
            let m = Fixtures.gatewayModel()
            var recent = RecentRuns()
            recent.record(task: OnboardingCopy.testTask, result: RunResult(.done(summary: "Typed hello", verified: true)), duration: 6)
            m.loadPreview(recent: recent)
            return Self.onboarding(m, step: 3)
        }
        add("onboarding-step4-test-failed", "Onboarding", "Step 4 after the test failed: why, and what to do next; Run the test stays the main button") {
            let m = Fixtures.gatewayModel()
            var recent = RecentRuns()
            recent.record(task: OnboardingCopy.testTask, result: RunResult(.failed("No reply from the model within 30 s")), duration: 31)
            m.loadPreview(recent: recent)
            return Self.onboarding(m, step: 3)
        }
        add("onboarding-step4-checking", "Onboarding", "Step 4, the readiness check running: its symbol, not the dash, leads the line") {
            let m = Fixtures.gatewayModel()
            m.loadPreview(check: .running)
            return Self.onboarding(m, step: 3)
        }
        add("onboarding-step4-permissions-off", "Onboarding", "Step 4 with Screen Recording, Accessibility and Input Monitoring off: how many, the way back is the main action") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.microphone])), step: 3)
        }
        add("onboarding-step4-one-permission-off", "Onboarding", "Step 4 with only Input Monitoring off: one permission, the way back is the main action") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.screenRecording, .accessibility, .microphone])), step: 3)
        }
        add("onboarding-step3-invalid-address", "Onboarding", "Step 3, \"ftp://example.com/v1\" committed: not saved, Continue off") {
            let m = Fixtures.model(settings: Fixtures.settings(preset: "local"), keys: [])
            m.loadPreview(addressDraft: "ftp://example.com/v1")
            return Self.onboarding(m, step: 2)
        }
        add("onboarding-step4-shortcut-taken", "Onboarding", "Step 4, the shortcut did not register") {
            let m = Fixtures.gatewayModel()
            m.loadPreview(hotkeyAvailable: false)
            return Self.onboarding(m, step: 3)
        }
        add("onboarding-step2-anthropic", "Onboarding", "Step 2, Anthropic Fast chosen (fits: list opens at the top)") {
            Self.onboarding(Fixtures.model(settings: Fixtures.settings(preset: "anthropic-fast")), step: 1)
        }
        // Long lists: the last preset is chosen, so the list scrolls to it and shows its length.
        for count in [10, 30] {
            add("onboarding-step2-\(count)-presets", "Onboarding", "Step 2, \(count) presets, last one chosen") {
                let cat = Fixtures.catalog(shown: count)
                return Self.onboarding(Fixtures.model(catalog: cat, settings: Fixtures.settings(preset: Fixtures.lastPresetID(cat))), step: 1)
            }
        }
        add("onboarding-step1-none", "Onboarding", "Step 1, first launch: none on, none asked yet") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [], asked: false)), step: 0)
        }
        add("onboarding-step1-waiting", "Onboarding", "Step 1, Screen Recording waiting") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .microphone], waiting: .screenRecording)), step: 0)
        }
        add("onboarding-step1-waiting-prompt", "Onboarding", "Step 1, first press of Turn on for Screen Recording: macOS shows its own prompt") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .microphone], waiting: .screenRecording,
                                                                                   asked: false)), step: 0)
        }
        add("onboarding-step1-waiting-fix", "Onboarding", "Step 1, Input Monitoring waiting 16 s: Fix beside the spinner") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.screenRecording, .accessibility, .microphone],
                                                                                   waiting: .inputMonitoring, waitedSeconds: 16)), step: 0)
        }
        add("onboarding-step1-restart", "Onboarding", "Step 1, Screen Recording on, restart needed: Restart Second Hand is the main button") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring],
                                                                                   restart: [.screenRecording])), step: 0)
        }
        add("onboarding-step1-updated-build", "Onboarding", "Step 1 after an update: asked by an older build, all off, why macOS asks again") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.microphone], askedBuild: Fixtures.olderBuild)), step: 0)
        }
        add("onboarding-step1-microphone-off", "Onboarding", "Step 1, the three needed permissions granted, Microphone (optional) not granted") {
            Self.onboarding(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.screenRecording, .accessibility, .inputMonitoring])), step: 0)
        }

        // Permissions window.
        let permissionStates: [(String, String, () async -> PermissionCenter)] = [
            ("permissions-none", "First launch: none on, none asked yet", { await Fixtures.center(usable: [], asked: false) }),
            ("permissions-two-left", "Accessibility on, two left", { await Fixtures.center(usable: [.accessibility, .microphone]) }),
            ("permissions-one-left", "One needed permission left", { await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring]) }),
            ("permissions-waiting", "Screen Recording waiting", { await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], waiting: .screenRecording) }),
            ("permissions-waiting-prompt", "Screen Recording waiting on macOS's own prompt (first press of Turn on)", {
                await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], waiting: .screenRecording, asked: false)
            }),
            ("permissions-waiting-microphone-prompt", "Microphone waiting on macOS's own prompt, which has Allow", {
                await Fixtures.center(usable: [.accessibility, .screenRecording, .inputMonitoring], waiting: .microphone, asked: false)
            }),
            ("permissions-waiting-fix", "Input Monitoring waiting 16 s: Fix beside the spinner", {
                await Fixtures.center(usable: [.accessibility, .microphone, .screenRecording], waiting: .inputMonitoring, waitedSeconds: 16)
            }),
            ("permissions-restart", "Screen Recording on, restart needed: one Restart Second Hand", {
                await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], restart: [.screenRecording])
            }),
            ("permissions-restart-two", "Screen Recording and Input Monitoring on, restart needed: still one Restart", {
                await Fixtures.center(usable: [.accessibility, .microphone], restart: [.screenRecording, .inputMonitoring])
            }),
            ("permissions-restart-one-left", "Screen Recording needs a restart, Input Monitoring still off", {
                await Fixtures.center(usable: [.accessibility, .microphone], restart: [.screenRecording])
            }),
            ("permissions-updated-build", "After an update: asked by an older build, all off, why macOS asks again", {
                await Fixtures.center(usable: [.microphone], askedBuild: Fixtures.olderBuild)
            }),
            ("permissions-microphone-off", "The three needed on, Microphone (optional) off", {
                await Fixtures.center(usable: [.screenRecording, .accessibility, .inputMonitoring])
            }),
            ("permissions-all", "All on", { await Fixtures.center(usable: Set(AppPermission.allCases)) }),
        ]
        for (name, state, center) in permissionStates {
            add(name, "Permissions", state) {
                let model = Fixtures.model(permissions: await center())
                return WindowManager.makeWindow(id: "permissions", title: "Permissions") {
                    PermissionsView(center: model.permissions).renderedActive()
                }
            }
        }

        // Settings, every tab.
        add("settings-setup-gateway", "Settings", "Setup, own gateway setup chosen (no planner: plan switch off)") {
            Self.settings(Fixtures.gatewayModel(), tab: .setup)
        }
        add("settings-setup-gateway-full", "Settings", "Setup, own gateway setup, whole page") {
            Self.settings(Fixtures.gatewayModel(), tab: .setup, height: 1500)
        }
        add("settings-setup-plan-on", "Settings", "Setup, Anthropic Fast, Plan before acting on") {
            var s = Fixtures.settings(preset: "anthropic-fast")
            s.planFirst = true
            return Self.settings(Fixtures.model(settings: s), tab: .setup, height: 1100)
        }
        add("settings-setup-instant", "Settings", "Setup, Anthropic Instant (no planner)") {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "anthropic-instant")), tab: .setup, height: 1100)
        }
        add("settings-setup-30-presets", "Settings", "Setup, 30 presets, last one chosen") {
            let cat = Fixtures.catalog(shown: 30)
            return Self.settings(Fixtures.model(catalog: cat, settings: Fixtures.settings(preset: Fixtures.lastPresetID(cat))), tab: .setup)
        }
        add("settings-setup-long-url-full", "Settings", "Setup, local preset, long loopback server address, whole page") {
            var local = Fixtures.settings(preset: "local")
            local.setSavedAddress(Fixtures.longServerURL, for: "local")
            return Self.settings(Fixtures.model(settings: local, keys: []), tab: .setup, height: 1500)
        }
        add("settings-setup-min-size", "Settings", "Setup, smallest window (opens at the top, nothing focused)") {
            Self.settings(Fixtures.gatewayModel(catalog: Fixtures.catalog(shown: 30)), tab: .setup, size: WindowManager.settingsMinSize)
        }
        add("settings-setup-min-size-key-command", "Settings",
            "Setup, smallest window, a saved key command, scrolled to the command field and its buttons (Test command, Remove, Save)",
            prepare: Self.scrollToKeyCommand) {
            Self.settings(Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: []), tab: .setup,
                          size: WindowManager.settingsMinSize)
        }
        add("settings-setup-ready", "Settings", "Setup, Anthropic Fast with its key: Ready, the grade badge leads the card") {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "anthropic-fast")), tab: .setup)
        }
        add("settings-setup-needs-key", "Settings", "Setup, Anthropic Fast without its key, default size: the key symbol leads, no grade") {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "anthropic-fast"), keys: []), tab: .setup)
        }
        add("settings-setup-needs-key-bottom", "Settings", "Setup, default size, scrolled to the end: room under Plan before acting",
            prepare: Self.scrollToEnd) {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "anthropic-fast"), keys: []), tab: .setup)
        }
        add("settings-setup-checking", "Settings", "Setup, the readiness check running: the check's symbol leads, no grade") {
            let m = Fixtures.model(settings: Fixtures.settings(preset: "anthropic-fast"))
            m.loadPreview(check: .running)
            return Self.settings(m, tab: .setup)
        }
        add("settings-setup-invalid-address", "Settings", "Setup, \"not a url\" committed in the address field: not saved, Cannot run, Check off") {
            let m = Fixtures.gatewayModel()
            m.loadPreview(addressDraft: "not a url")
            return Self.settings(m, tab: .setup, height: 1100)
        }
        add("settings-setup-address-credentials", "Settings", "Setup, an address with a user name and password: refused, not saved") {
            let m = Fixtures.gatewayModel()
            m.loadPreview(addressDraft: "https://user:pw@gateway.example.com/v1")
            return Self.settings(m, tab: .setup, height: 1100)
        }
        add("settings-setup-measured", "Settings", "Setup, the gateway setup measured on its own server: the measured grade") {
            Self.settings(Fixtures.gatewayModel(settings: Fixtures.measuredGateway(address: nil)), tab: .setup, height: 1100)
        }
        add("settings-setup-measured-elsewhere", "Settings", "Setup, measured on the gateway, then the address changed to this Mac: Not tested yet") {
            Self.settings(Fixtures.gatewayModel(settings: Fixtures.measuredGateway(address: "http://localhost:11434/v1"), keys: []), tab: .setup, height: 1100)
        }
        add("settings-keys", "Settings", "API Keys, own gateway setup, saved key") {
            Self.settings(Fixtures.gatewayModel(), tab: .keys)
        }
        add("settings-keys-command", "Settings", "API Keys, the gateway key comes from a command") {
            Self.settings(Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: []), tab: .keys)
        }
        add("settings-keys-other-server", "Settings", "API Keys, no key for this setup's server yet; another server has one (not used here)") {
            Self.settings(Fixtures.gatewayModel(keys: [], otherServers: [Fixtures.otherServer]), tab: .keys)
        }
        add("settings-setup-unknown", "Settings", "Setup, the saved setup is not in the catalog: choose one (no fallback)") {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "gateway-fast")), tab: .setup)
        }
        add("settings-keys-cannot-hold-key", "Settings", "API Keys, an address whose host cannot be stored with a key") {
            Self.settings(Fixtures.model(settings: Fixtures.localSettings(Fixtures.oddHostURL), keys: []), tab: .keys)
        }
        add("settings-setup-cannot-hold-key", "Settings", "Setup, an address whose host cannot be stored with a key") {
            Self.settings(Fixtures.model(settings: Fixtures.localSettings(Fixtures.oddHostURL), keys: []), tab: .setup, height: 980)
        }
        add("settings-keys-old-key", "Settings", "API Keys, an earlier version's key tied to no server: pick its server or remove it") {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "anthropic-fast"), keys: [], oldUnboundKey: true), tab: .keys)
        }
        add("settings-setup-other-server", "Settings", "Setup, no key for this setup's server yet; another server has one (not used here)") {
            Self.settings(Fixtures.gatewayModel(keys: [], otherServers: [Fixtures.otherServer]), tab: .setup, height: 980)
        }
        add("settings-setup-local-default", "Settings", "Setup, the local setup at its default address (no Reset)") {
            Self.settings(Fixtures.model(settings: Fixtures.settings(preset: "local"), keys: []), tab: .setup, height: 980)
        }
        add("settings-setup-http-refused", "Settings", "Setup, plain http to a server elsewhere: no key goes, no run starts") {
            Self.settings(Fixtures.model(settings: Fixtures.localSettings(Fixtures.httpElsewhereURL), keys: []), tab: .setup, height: 980)
        }
        add("settings-setup-network", "Settings", "Setup, a server on the local network over https: key optional") {
            Self.settings(Fixtures.model(settings: Fixtures.localSettings(Fixtures.networkURL), keys: []), tab: .setup, height: 980)
        }
        add("settings-setup-network-http", "Settings", "Setup, a server on the local network over http: runs without a key") {
            Self.settings(Fixtures.model(settings: Fixtures.localSettings(Fixtures.networkHTTPURL), keys: []), tab: .setup, height: 980)
        }
        add("settings-setup-key-command-secret-hidden", "Settings", "Setup, the command failed and its error output held a JWT and a long hex string") {
            let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
            // Test strings only, shaped like a token and a session id: they must show as [hidden].
            let stderr = "error: token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.c2lnbmF0dXJlLXRlc3Q expired; session "
                + String(repeating: "a1b2c3d4", count: 6) + " is not valid"
            let failed = KeyCommandOutput.key(from: CommandOutput(status: 1, stderr: Data(stderr.utf8)), timeout: 10)
            if case .failure(let e) = failed { m.loadPreview(keyTest: .failed(command: Fixtures.keyCommand, message: e.message, details: e.details)) }
            return Self.settings(m, tab: .setup, height: 980)
        }
        add("settings-setup-key-command-unsaved", "Settings", "Setup, a command typed and not saved yet (Save)") {
            let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
            m.loadPreview(unsavedKeyCommand: Fixtures.keyCommand + " --profile work")
            return Self.settings(m, tab: .setup, height: 980)
        }
        let keyTests: [(String, String, AppModel.KeyTestStatus)] = [
            ("settings-setup-key-command", "Setup, gateway key from a command, not tested", .idle),
            ("settings-setup-key-command-passed", "Setup, gateway key from a command, Test passed", .passed(command: Fixtures.keyCommand, characters: 43)),
            ("settings-setup-key-command-failed", "Setup, gateway key from a command, Test failed",
             .failed(command: Fixtures.keyCommand,
                     message: CommandKeyError.failed(status: 1, stderr: "error: not signed in. Run my-gateway-cli login first.").message,
                     details: CommandKeyError.failed(status: 1, stderr: "error: not signed in. Run my-gateway-cli login first.").details)),
        ]
        add("settings-setup-key-command-empty", "Settings", "Setup, key from a command chosen, field still empty") {
            let m = Fixtures.gatewayModel(keys: [])
            m.loadPreview(emptyKeyCommand: true)
            return Self.settings(m, tab: .setup, height: 980)
        }
        for (name, state, test) in keyTests {
            add(name, "Settings", state) {
                let m = Fixtures.gatewayModel(settings: Fixtures.gatewaySettings(keyCommand: true), keys: [])
                m.loadPreview(keyTest: test)
                return Self.settings(m, tab: .setup, height: 980)
            }
        }
        add("settings-general", "Settings", "General, shortcut not available, voice off") {
            let model = Fixtures.gatewayModel(voice: .needsNewerSystem)
            model.loadPreview(hotkeyAvailable: false)
            return Self.settings(model, tab: .general)
        }
        add("settings-general-bottom", "Settings", "General, default size, scrolled to the end: Blocked apps and the Audit log reachable, room under the last row",
            prepare: Self.scrollToEnd) {
            let model = Fixtures.gatewayModel(voice: .needsNewerSystem)
            model.loadPreview(hotkeyAvailable: false)
            return Self.settings(model, tab: .general)
        }
        add("settings-general-full", "Settings", "General, voice ready, whole page") {
            Self.settings(Fixtures.gatewayModel(), tab: .general, height: 1500)
        }
        add("settings-general-voice-narrow", "Settings",
            "General, narrowest window, whole page: Start while I'm still talking and its two-line caption fit beside the other voice choices") {
            Self.settings(Fixtures.gatewayModel(), tab: .general, size: NSSize(width: WindowManager.settingsMinSize.width, height: 1500))
        }
        add("settings-general-ask-always", "Settings",
            "General, default size, scrolled to the end: Skip the OK when I asked for it off, above Blocked apps",
            prepare: Self.scrollToEnd) {
            var s = Fixtures.gatewaySettings()
            s.requestCanApprove = false
            return Self.settings(Fixtures.gatewayModel(settings: s), tab: .general)
        }
        add("settings-general-session", "Settings", "General, default size, voice ready: Keep the session open after a task (on) and End after silence of, under the shortcut") {
            Self.settings(Fixtures.gatewayModel(), tab: .general)
        }
        add("settings-general-session-min-size", "Settings", "General, smallest window: the session switch, its caption and the silence picker fit") {
            Self.settings(Fixtures.gatewayModel(), tab: .general, size: WindowManager.settingsMinSize)
        }
        add("settings-general-session-off", "Settings", "General, default size, Keep the session open after a task off: the silence picker off") {
            var s = Fixtures.gatewaySettings()
            s.keepsSessionOpen = false
            s.silenceLimitSeconds = 30
            return Self.settings(Fixtures.gatewayModel(settings: s), tab: .general)
        }
        add("settings-permissions", "Settings", "Permissions, two on, one restart needed") {
            Self.settings(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .microphone, .inputMonitoring], restart: [.screenRecording])),
                          tab: .permissions)
        }
        add("settings-permissions-updated-build", "Settings", "Permissions after an update: asked by an older build, Accessibility on") {
            Self.settings(Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .microphone], askedBuild: Fixtures.olderBuild)),
                          tab: .permissions)
        }

        // Command bar: the gateway flow (not tested yet), plus a tested grade C setup.
        let bar: [(String, String, () async -> AppModel)] = [
            ("command-bar-empty", "Empty, no history", { Fixtures.gatewayModel() }),
            ("command-bar-recent", "Empty, five recent runs", {
                let m = Fixtures.gatewayModel()
                m.loadPreview(recent: Fixtures.recentRuns())
                return m
            }),
            ("command-bar-typed", "Long text typed", {
                let m = Fixtures.gatewayModel()
                m.loadPreview(recent: Fixtures.recentRuns(), commandText: Fixtures.longTask)
                return m
            }),
            ("command-bar-permission", "One permission off", {
                Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .inputMonitoring, .microphone]))
            }),
            ("command-bar-permissions-three", "All three needed permissions off", {
                Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.microphone]))
            }),
            ("command-bar-restart", "Screen Recording needs a restart", {
                Fixtures.gatewayModel(permissions: await Fixtures.center(usable: [.accessibility, .inputMonitoring, .microphone], restart: [.screenRecording]))
            }),
            ("command-bar-caution", "Caution (tested grade C setup on this Mac)", {
                Fixtures.model(settings: Fixtures.settings(preset: "local"), keys: [])
            }),
            ("command-bar-http-refused", "Plain http to a server elsewhere: Run is off and the bar says why", {
                Fixtures.model(settings: Fixtures.localSettings(Fixtures.httpElsewhereURL), keys: [])
            }),
        ]
        for (name, state, make) in bar {
            add(name, "Command bar", state) {
                let p = FloatingPanel.commandBar(Fixtures.commandBar(await make()).renderedActive())
                p.onCancel = {} // as `CommandBarController` sets it: Escape and AXCancel close the bar
                return p
            }
        }
        add("command-bar-presets-30", "Command bar", "Setup chip menu, 30 presets") {
            let model = Fixtures.gatewayModel(catalog: Fixtures.catalog(shown: 30))
            let p = FloatingPanel(focusable: false)
            p.title = "Setups"
            let host = NSHostingView(rootView: PresetMenu(model: model, onPick: {}, onOpenSettings: {}).renderedActive())
            p.contentView = host
            p.setContentSize(host.fittingSize)
            return p
        }
        add("command-bar-presets-7", "Command bar", "Setup chip menu, 7 presets (Anthropic Instant among them)") {
            let model = Fixtures.gatewayModel()
            let p = FloatingPanel(focusable: false)
            p.title = "Setups"
            let host = NSHostingView(rootView: PresetMenu(model: model, onPick: {}, onOpenSettings: {}).renderedActive())
            p.contentView = host
            p.setContentSize(host.fittingSize)
            return p
        }

        // The menu bar's status line: a menu cannot be drawn offscreen, so the line is drawn
        // in each state from the same `MenuSetupState` the menu reads.
        add("menu-status-lines", "Menu", "The status line in each state: Ready, Choose a setup, Cannot run, permissions needed (3, 1), Restart to finish, Needs a key, Checking…") {
            let host = NSHostingView(rootView: MenuStatusStrip(lines: Fixtures.menuLines()).renderedActive())
            let p = FloatingPanel(focusable: false)
            p.title = "Menu"
            p.contentView = host
            p.setContentSize(host.fittingSize)
            return p
        }

        // HUD.
        for (name, state, _) in Fixtures.huds() {
            add(name, "HUD", state) {
                // Built when drawn, so every pill's clock reads about 0:14.
                let model = Fixtures.model()
                model.loadPreview(hud: Fixtures.huds().first { $0.0 == name }?.2 ?? HUDState())
                return Self.hudPanel(model)
            }
        }
        // A session that stays open after a task, between requests.
        for w in Fixtures.waitingHuds() {
            add(w.name, "HUD", w.state) {
                let model = Fixtures.model()
                let fresh = Fixtures.waitingHuds().first { $0.name == w.name } ?? w // built when drawn: the clock reads 0:14
                model.loadPreview(hud: fresh.hud, voice: fresh.voice, nextRequestEndsIn: fresh.endsIn)
                return Self.hudPanel(model)
            }
        }
        return out
    }

    private static func hudPanel(_ model: AppModel) -> NSWindow {
        let p = FloatingPanel.hud(HUDView(model: model).renderedActive())
        if let host = p.contentView { p.setContentSize(host.fittingSize) }
        return p
    }

    private static func onboarding(_ model: AppModel, step: Int) -> NSWindow {
        WindowManager.makeWindow(id: "onboarding", title: "Set up Second Hand") {
            OnboardingView(model: model, onFinish: {}, onTestRun: { _ in }, initialStep: step).renderedActive()
        }
    }

    private static func settings(_ model: AppModel, tab: SettingsTab, height: CGFloat? = nil, size: NSSize? = nil) -> NSWindow {
        let w = WindowManager.makeWindow(id: "settings", title: "Second Hand Settings") { SettingsView(model: model, tab: tab).renderedActive() }
        if let size { w.setContentSize(size) }
        if let height { w.setContentSize(NSSize(width: WindowManager.settingsSize.width, height: height)) }
        return w
    }

    /// Scrolls the page so the key command's field is in view with its label row above it
    /// and its buttons and caption below it, as the person sees them after scrolling down.
    private static func scrollToKeyCommand(_ w: NSWindow) {
        guard let root = w.contentView, let field = firstSubview(DropRefusingTextField.self, in: root),
              let doc = field.enclosingScrollView?.documentView else { return }
        let above: CGFloat = 44, below: CGFloat = 96
        var r = field.convert(field.bounds, to: doc)
        r.origin.y -= doc.isFlipped ? above : below
        r.size.height += above + below
        doc.scrollToVisible(r)
    }

    /// Scrolls the page to its end, as the person sees it after scrolling all the way down.
    /// The shown tab's page: another tab's scroll view may sit hidden in the window too.
    private static func scrollToEnd(_ w: NSWindow) {
        guard let root = w.contentView, let scroll = firstSubview(NSScrollView.self, in: root, where: { !$0.isHiddenOrHasHiddenAncestor }),
              let doc = scroll.documentView else { return }
        // The clip view clamps to the real end, content insets (the room under the last row) included.
        let clip = scroll.contentView
        let far = NSRect(origin: NSPoint(x: 0, y: doc.isFlipped ? 1_000_000 : -1_000_000), size: clip.bounds.size)
        let end = clip.constrainBoundsRect(far).origin
        clip.scroll(to: end)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private static func firstSubview<V: NSView>(_ type: V.Type, in view: NSView, where accept: (V) -> Bool = { _ in true }) -> V? {
        for sub in view.subviews {
            if let v = sub as? V, accept(v) { return v }
            if let v = firstSubview(type, in: sub, where: accept) { return v }
        }
        return nil
    }

    // MARK: Drawing

    /// Draws `make()`'s window (title bar included) into a 2x PNG named `name`.
    private func window(_ name: String, screen: String, state: String, dark: Bool = false,
                        prepare: (@MainActor (NSWindow) -> Void)? = nil, _ make: () -> NSWindow) async throws {
        let w = make()
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.appearance = appearance
        w.alphaValue = 0
        w.ignoresMouseEvents = true
        w.orderFrontRegardless()
        w.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(450)) // SwiftUI settles on the run loop (and lists scroll to the choice)
        if let prepare {
            prepare(w)
            w.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
        }
        if let panel = w as? FloatingPanel, let host = panel.contentView { panel.setContentSize(host.fittingSize) }
        w.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        guard let view = w.contentView?.superview ?? w.contentView else { throw RenderError("no view for \(name)") }
        let bounds = view.bounds
        func bitmap() throws -> NSBitmapImageRep {
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
                throw RenderError("no bitmap for \(name)")
            }
            rep.size = bounds.size
            return rep
        }
        let rep = try bitmap()
        view.cacheDisplay(in: bounds, to: rep)
        // The view's pixels come out as drawn, translucent ones (the tab bar, materials)
        // included: lay them over a plain backdrop in the right appearance, as the screen
        // does, so a translucent control never reads as white on dark.
        let flat = try bitmap()
        if let ctx = NSGraphicsContext(bitmapImageRep: flat) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                (w is FloatingPanel ? NSColor.underPageBackgroundColor : NSColor.windowBackgroundColor).setFill()
                bounds.fill()
            }
            rep.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let png = flat.representation(using: .png, properties: [:]) else { throw RenderError("no PNG for \(name)") }
        let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        if let other = digests[digest] { throw RenderError("\(name) and \(other) rendered to the same bytes: the state does not show") }
        digests[digest] = name
        let file = "\(name).png"
        try png.write(to: directory.appending(path: file))
        audit(w, name: name, file: file) // while the window is still on screen
        entries.append(["file": file, "screen": screen, "state": state, "appearance": dark ? "dark" : "light",
                        "width": Int(bounds.width), "height": Int(bounds.height), "scale": 2])
        w.orderOut(nil)
        w.close()
    }
}

extension RenderDelegate {
    /// Reads `w`'s accessibility tree as a client gets it: every actionable element and its
    /// name for `accessibility.json`, and a problem for each one with no name. A command bar
    /// must offer AXCancel (Escape is its only way out).
    fileprivate func audit(_ w: NSWindow, name: String, file: String) {
        guard AccessibilityAudit.isAvailable else {
            if !auditSkipped {
                auditSkipped = true
                print("Accessibility audit skipped: this process may not use the Accessibility API (run it from a trusted terminal).")
            }
            return
        }
        let title = w.title
        let (elements, actions) = AccessibilityAudit.read(windowTitled: title)
        let actionable = elements.filter(\.isActionable)
        accessibility.append(["file": file, "window": title, "actions": actions,
                              "actionable": actionable.map { e in
                                  ["role": e.role, "subrole": e.subrole ?? "", "name": e.name ?? "", "help": e.help ?? "", "path": e.path]
                              }])
        if elements.isEmpty { accessibilityProblems.append("\(name): no accessibility tree for the window \"\(title)\"") }
        for e in elements where e.isUnnamed {
            accessibilityProblems.append("\(name): \(e.role)\(e.subrole.map { " (\($0))" } ?? "") has no name (help: \(e.help ?? "none")) at \(e.path)")
        }
        if title == FloatingPanel.commandBarTitle, !actions.contains(NSAccessibility.Action.cancel.rawValue) {
            accessibilityProblems.append("\(name): the command bar offers no AXCancel (actions: \(actions))")
        }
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
    var neverAskedAnswer = false
    func neverAsked(_ p: AppPermission) -> Bool? { neverAskedAnswer }
    func showSystemRequest(_ p: AppPermission) {}
    func openSettings(_ p: AppPermission) {}
    func reset(_ p: AppPermission, bundleID: String) async -> Bool { true }
}

private struct NoAskedStore: AskedStore {
    /// False: the first launch, the system has asked nothing yet.
    var asked = true
    /// The build that asked: this one, unless a fixture shows the state after an update.
    var build: String? = Fixtures.renderBuild
    func wasAsked(_ p: AppPermission) -> Bool { asked }
    func setAsked(_ p: AppPermission, _ value: Bool) {}
    func askedBuild(_ p: AppPermission) -> String? { build }
    func setAskedBuild(_ p: AppPermission, _ build: String?) {}
    var grantPending: Bool { false }
    func setGrantPending(_ value: Bool) {}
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
    static let keyCommand = "my-gateway-cli token"
    /// A server on the local network, over https and over http, and one elsewhere over http.
    static let networkURL = "https://gpu-box.local:8443/v1"
    static let networkHTTPURL = "http://192.168.1.20:11434/v1"
    static let httpElsewhereURL = "http://gateway.example.com/v1"
    /// A host that does not read back the same from its stored form.
    static let oddHostURL = "https://gate%7Cway.example.com/v1"
    /// Another server with a key saved: never sent to the setup's own.
    static let otherServer = ServerBinding(string: "https://other-gateway.example.com:443")!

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
        // A user preset with its own server address, as the override file may give it.
        var extra = [CatalogPreset(id: userPresetID, name: "My Gateway Fast",
                                   summary: "A fast model through my own OpenAI-compatible gateway acts; the other roles use the same model. Needs the gateway's key.",
                                   setup: ModelSetup(actor: gateway), baseURL: gatewayURL)]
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

    /// The owner's case: his own gateway preset on a remote OpenAI-compatible server (the
    /// preset carries the address; the global one stays the local default).
    static func gatewaySettings(keyCommand: Bool = false) -> AppSettings {
        var s = settings(preset: userPresetID)
        if keyCommand, let server = ServerBinding(URL(string: gatewayURL)!) { s.setKeyCommand(Self.keyCommand, for: server) }
        return s
    }

    /// The gateway setup with a check measured on the gateway, its address then `address`
    /// (nil: still the gateway).
    static func measuredGateway(address: String?) -> AppSettings {
        var s = gatewaySettings()
        let setup = ModelSetup(actor: ModelChoice(provider: .openAICompatible, modelID: "gateway/fast-model"))
        s.record(ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 900, frameToFirstCommandP50Ms: 1900, groundingHits: 9,
                                      groundingTargets: 10, measuredAt: Date(timeIntervalSince1970: 1_797_000_000),
                                      server: "https://gateway.example.com:443"))
        if let address { s.setSavedAddress(address, for: userPresetID) }
        return s
    }

    /// The "local" preset (an OpenAI-compatible model at the address in Settings) at `address`.
    static func localSettings(_ address: String) -> AppSettings {
        var s = settings(preset: "local")
        s.setSavedAddress(address, for: "local")
        return s
    }

    /// The owner's flow: the gateway setup with its key saved (unless `keys` says not).
    static func gatewayModel(catalog: ModelCatalog = catalog(shown: 7), settings: AppSettings = gatewaySettings(),
                             keys: Set<ProviderKind> = [.openAICompatible], otherServers: Set<ServerBinding> = [],
                             voice: VoiceAvailability? = .ready, permissions: PermissionCenter? = nil) -> AppModel {
        model(catalog: catalog, settings: settings, keys: keys, otherServers: otherServers, voice: voice, permissions: permissions)
    }

    /// The build the renders run as, and an earlier one (the state after an update).
    nonisolated static let renderBuild = "render-build"
    static let olderBuild = "older-build"

    /// Permissions: `usable` on; `waiting` pressed Turn on (`waitedSeconds` ago);
    /// `restart` on in System Settings but not usable in this process (seen by the probe,
    /// with no press); `askedBuild` the build that asked.
    static func center(usable: Set<AppPermission> = Set(AppPermission.allCases), waiting: AppPermission? = nil,
                       waitedSeconds: TimeInterval = 2, restart: Set<AppPermission> = [], asked: Bool = true,
                       askedBuild: String? = renderBuild) async -> PermissionCenter {
        let system = FixedPermissionSystem(usable: usable)
        system.neverAskedAnswer = !asked
        let clock = RenderClock()
        let center = PermissionCenter(system: system, asked: NoAskedStore(asked: asked, build: askedBuild), build: FixedBuildIdentity(renderBuild),
                                      bundleID: "com.example.render", autoPoll: false, now: { clock.now })
        if let waiting {
            await center.grant(waiting)
            clock.now = clock.now.addingTimeInterval(waitedSeconds)
            center.refresh()
        }
        if !restart.isEmpty {
            for p in restart { system.live[p] = true }
            await center.appBecameActive()
        }
        return center
    }

    static func model(catalog: ModelCatalog = catalog(shown: 7), settings: AppSettings = settings(),
                      keys: Set<ProviderKind> = [.anthropic], otherServers: Set<ServerBinding> = [], oldUnboundKey: Bool = false,
                      voice: VoiceAvailability? = .ready, permissions: PermissionCenter? = nil) -> AppModel {
        let center = permissions
            ?? PermissionCenter(system: FixedPermissionSystem(usable: Set(AppPermission.allCases)), asked: NoAskedStore(),
                                build: FixedBuildIdentity(renderBuild), bundleID: "com.example.render", autoPoll: false)
        return AppModel(store: MemorySettingsStore(settings),
                        preview: AppModel.Preview(catalog: catalog, storedKeys: keys, otherSavedServers: otherServers,
                                                  oldUnboundKey: oldUnboundKey, voiceAvailability: voice, permissions: center))
    }

    static func commandBar(_ model: AppModel) -> CommandBarView {
        CommandBarView(model: model, onRun: { _ in }, onClose: {}, onOpenSettings: {}, onOpenPermissions: {})
    }

    static func recentRuns() -> RecentRuns {
        var r = RecentRuns()
        let now = Date()
        r.record(task: "Write a packing list in TextEdit for a weekend at the beach", result: RunResult(.done(summary: "Typed the list", verified: true)),
                 duration: 11, finishedAt: now.addingTimeInterval(-3 * 3600))
        r.record(task: "Send the weekly report to the team", result: RunResult(.failed("HTTP 401: invalid_api_key: Incorrect API key provided")),
                 duration: 2, finishedAt: now.addingTimeInterval(-50 * 60))
        r.record(task: "Tidy the desktop into folders by kind", result: RunResult(.stopped), duration: 40, finishedAt: now.addingTimeInterval(-20 * 60))
        r.record(task: longTask, result: RunResult(.done(summary: "Renamed 3 photos", verified: true)), duration: 14,
                 finishedAt: now.addingTimeInterval(-4 * 60))
        r.record(task: "Open TextEdit and type hello", result: RunResult(.done(summary: "", verified: nil)), duration: 6, finishedAt: now)
        return r
    }

    /// The menu's first line in each state, with the setup name the menu shows.
    static func menuLines() -> [String] {
        let none: [RunPermission] = []
        let states = [
            MenuSetupState(missingPermissions: none, restartNeeded: none, missingKeys: [], cannotRun: nil, unknownSetup: nil),
            MenuSetupState(missingPermissions: none, restartNeeded: none, missingKeys: [], cannotRun: nil, unknownSetup: "gateway-fast"),
            MenuSetupState(missingPermissions: none, restartNeeded: none, missingKeys: [], cannotRun: ServerKeyText.httpBlocked, unknownSetup: nil),
            MenuSetupState(missingPermissions: RunPermission.allCases, restartNeeded: none, missingKeys: [], cannotRun: nil, unknownSetup: nil),
            MenuSetupState(missingPermissions: [.inputMonitoring], restartNeeded: none, missingKeys: [], cannotRun: nil, unknownSetup: nil),
            MenuSetupState(missingPermissions: [.screenRecording], restartNeeded: [.screenRecording], missingKeys: [], cannotRun: nil, unknownSetup: nil),
            MenuSetupState(missingPermissions: none, restartNeeded: none, missingKeys: [.openAICompatible], cannotRun: nil, unknownSetup: nil),
            MenuSetupState(missingPermissions: none, restartNeeded: none, missingKeys: [], cannotRun: nil, unknownSetup: nil, keysKnown: false),
        ]
        return states.map { $0.line(setupName: "My Gateway Fast") }
    }

    /// A pill between requests of a session that stays open, with the microphone (the
    /// command bar's, as `AppModel.voice`) and the last seconds.
    struct WaitingHUD {
        var name: String
        var state: String
        var hud: HUDState
        var voice: VoiceCaption
        var endsIn: Int?
    }

    static func waitingHuds() -> [WaitingHUD] {
        let start = Date().addingTimeInterval(-14) // the result's time reads 0:14
        let summary = "Renamed IMG_0412, IMG_0413 and IMG_0415 to 2026-12-01, 2026-12-03 and 2026-12-03-2."
        func voice(_ events: [VoiceEvent]) -> VoiceCaption {
            var v = VoiceCaption()
            v.apply(.availability(.ready))
            for e in events { v.apply(e) }
            return v
        }
        let on: [VoiceEvent] = [.listening(true), .level(0.2)]
        let speaking: [VoiceEvent] = on + [.speechStarted, .level(0.6),
                                           .draft(VoiceDraft(finalized: "now sort the folder by name", volatile: "and open the newest"))]
        func waiting(_ events: [VoiceEvent], verified: Bool? = nil) -> HUDState {
            var h = HUDState(task: longTask, startedAt: start)
            h.apply(.started(task: longTask), now: start)
            h.apply(.state(.acting), now: start)
            h.apply(.requestFinished(summary: summary, verified: verified), now: start.addingTimeInterval(14))
            h.apply(.state(.waitingForUser(.nextRequest)))
            h.apply(.waitingForNextRequest)
            for e in events { h.apply(.voice(e)) }
            return h
        }
        var next = waiting(on)
        next.apply(.requestStarted(number: 2, text: "Now sort the folder by name and open the newest photo in Preview", source: .voice), now: start)
        next.apply(.state(.thinking), now: start)
        return [
            WaitingHUD(name: "hud-listening-after-result", state: "Session open after a task: Listening, the result (not checked, no note line) under it, say what's next",
                       hud: waiting(on), voice: voice(on)),
            WaitingHUD(name: "hud-listening-caption", state: "Session open after a task: Listening, the person speaks, the live caption under the result",
                       hud: waiting(speaking), voice: voice(speaking)),
            WaitingHUD(name: "hud-listening-ends-in", state: "Session open after a task: the last 10 seconds counted out (Ends in 8 s)",
                       hud: waiting(on, verified: true), voice: voice(on), endsIn: 8),
            WaitingHUD(name: "hud-waiting-microphone-off", state: "Session open after a task, microphone off: the result (no note line), the command bar goes on, a Listen button",
                       hud: waiting([]), voice: voice([])),
            WaitingHUD(name: "hud-next-request", state: "The next request started by voice: the running look with its own text and clock",
                       hud: next, voice: voice(on)),
        ]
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
        func ask(_ h: inout HUDState, _ p: SessionPrompt) {
            h.apply(.promptRequest(PromptRequest(id: PromptID(), prompt: p)))
            h.apply(.prompt(p))
        }
        var ready = HUDState(task: longTask, startedAt: start)
        ready.apply(.preparing, now: start)
        var working = running()
        working.apply(.say("I can see the Finder window with three photos. I will rename the first one to its Date Modified value, then do the other two the same way, and check the names when I am done."))
        var planning = HUDState(task: longTask, startedAt: start)
        planning.apply(.started(task: longTask), now: start)
        planning.apply(.state(.thinking), now: start)
        planning.apply(.activity(.planning))
        var checking = running()
        checking.apply(.state(.thinking))
        checking.apply(.activity(.checkingResult))
        var recovering = running()
        recovering.apply(.state(.thinking))
        recovering.apply(.activity(.recovering))
        var slow = running()
        slow.apply(.state(.thinking))
        slow.apply(.warning("Model error (network); retrying"))
        var confirm = running()
        ask(&confirm, .confirm("Replace the file \"2026-12-01.jpg\" that is already in this folder?"))
        var question = running()
        ask(&question, .question("IMG_0413 and IMG_0415 have the same Date Modified, 2026-12-03. Should the second one be 2026-12-03-2, or should I skip it?"))
        var paused = running()
        paused.apply(.paused(.userTookOver(.mouse)))
        var pausedError = running()
        pausedError.apply(.paused(.error("HTTP 429: rate_limit_error: Number of requests has exceeded your rate limit")))
        var done = running()
        done.apply(.finished(.done(summary: "Renamed IMG_0412, IMG_0413 and IMG_0415 to 2026-12-01, 2026-12-03 and 2026-12-03-2.", verified: true)),
                   now: start.addingTimeInterval(14))
        var failed = running()
        failed.apply(.paused(.error("HTTP 529: overloaded_error: Overloaded")))
        failed.apply(.finished(.failed("HTTP 529: overloaded_error: Overloaded")), now: start.addingTimeInterval(14))
        func dropped(_ reason: String) -> HUDState {
            var h = running()
            h.apply(.receipt(Receipt(seq: 4, outcome: .failed(reason: reason), startedAt: .now(), finishedAt: .now())))
            h.apply(.state(.thinking))
            return h
        }
        let usedTheMac = dropped("not run: the user clicked, typed or scrolled while the prompt was open or after answering")
        let screenChanged = dropped("not run: the screen or focus changed after it was approved")
        let focusMoved = dropped(AgentLoop.focusMoved)
        // The session names the app the agent was working in (`LoopWording.targetChanged`),
        // and keeps a sentence when no name is known.
        var targetPaused = running()
        targetPaused.apply(.paused(.targetChanged(LoopWording.targetChanged(AgentLoop.targetChangedMessage(.app), app: "Finder"))))
        var targetPausedUnnamed = running()
        targetPausedUnnamed.apply(.paused(.targetChanged(LoopWording.targetChanged(AgentLoop.targetChangedMessage(.app), app: nil))))
        var promptPaused = running()
        promptPaused.apply(.paused(.targetChanged(AgentLoop.systemPromptMessage)))
        var sendConfirm = running()
        ask(&sendConfirm, .confirm(SendConfirmation.reason(bundleID: "com.apple.MobileSMS") ?? "no reason"))
        let openNotes = ParsedCommand(seq: 0, frame: nil, sourceLine: Command.openApp("Notes").line, command: .openApp("Notes"))
        var opened = running()
        opened.apply(.command(openNotes))
        opened.apply(.stepDone(AgentLoop.opened("Notes")))
        var opening = running()
        opening.apply(.command(openNotes))
        var inFront = running()
        inFront.apply(.command(openNotes))
        inFront.apply(.stepDone(AgentLoop.alreadyInFront("Notes")))
        var openFailed = running()
        openFailed.apply(.command(ParsedCommand(seq: 0, frame: nil, sourceLine: Command.openApp("Notez").line, command: .openApp("Notez"))))
        openFailed.apply(.receipt(Receipt(seq: 5, outcome: .failed(reason: AgentLoop.noSuchApp("Notez")), startedAt: .now(), finishedAt: .now())))
        var notChecked = running()
        notChecked.apply(.finished(.done(summary: "Renamed IMG_0412, IMG_0413 and IMG_0415 to 2026-12-01, 2026-12-03 and 2026-12-03-2.", verified: nil)),
                         now: start.addingTimeInterval(14))
        var commandKeyRefused = HUDState(task: longTask, startedAt: start)
        commandKeyRefused.keyCommand = "my-gateway-cli token"
        commandKeyRefused.apply(.preparing, now: start)
        commandKeyRefused.apply(.finished(.failed("Could not start the actor model (gateway/fast-model): HTTP 401: token expired")),
                                now: start.addingTimeInterval(2))
        // The command's own words, never read as a model problem: "request timeout" stays.
        let timeoutFailure = CommandKeyError.failed(status: 1, stderr: "error: request timeout talking to the sign-in service")
        var commandFailed = HUDState(task: longTask, startedAt: start)
        commandFailed.keyCommandFailure = timeoutFailure
        commandFailed.apply(.preparing, now: start)
        commandFailed.apply(.finished(.failed(timeoutFailure.message)), now: start.addingTimeInterval(2))
        // The app's own missing-key message, where the app shows it (Settings only, no variable).
        var missingKey = HUDState(task: longTask, startedAt: start)
        missingKey.apply(.preparing, now: start)
        missingKey.apply(.finished(.failed(MissingKeyAdvice.app.missingKey(.anthropic))), now: start.addingTimeInterval(1))
        var keyRefused = HUDState(task: longTask, startedAt: start)
        keyRefused.apply(.preparing, now: start)
        keyRefused.apply(.finished(.failed("Could not start the actor model (gateway/fast-model): HTTP 401: invalid_api_key: Incorrect API key provided")),
                         now: start.addingTimeInterval(2))
        return [("hud-getting-ready", "Getting ready, long task", ready),
                ("hud-working-say", "Working, three-line say", working),
                ("hud-planning", "Planning before the first action", planning),
                ("hud-checking-result", "Checking the result", checking),
                ("hud-trying-another-way", "Recovering: trying another way", recovering),
                ("hud-model-slow", "The model is retried", slow),
                ("hud-confirm", "Confirmation prompt", confirm),
                ("hud-question", "Question prompt", question),
                ("hud-paused", "Paused after takeover", paused),
                ("hud-paused-error", "Paused on a rate limit, in plain words", pausedError),
                ("hud-used-the-mac", "The user used the Mac after answering: looked again", usedTheMac),
                ("hud-screen-changed", "The screen changed before an approved action: looked again", screenChanged),
                ("hud-focus-moved", "Keyboard focus moved before typing: looked again", focusMoved),
                ("hud-paused-target", "Paused: Finder, the app the agent was working in, is not in front (Resume)", targetPaused),
                ("hud-paused-target-unnamed", "Paused: the app the agent was working in is not in front, its name not known (Resume)", targetPausedUnnamed),
                ("hud-paused-system-prompt", "Paused: macOS asks for a permission or a password; the person answers it, then Resume", promptPaused),
                ("hud-confirm-send", "Confirmation for Return in Messages, with the policy's reason", sendConfirm),
                ("hud-open-app-opening", "open-app: the step in progress", opening),
                ("hud-open-app", "open-app: the step line after the app came to the front", opened),
                ("hud-open-app-in-front", "open-app: the app was already in front", inFront),
                ("hud-open-app-failed", "open-app: no app has the name; the run goes on, trying another way, with the failure under it", openFailed),
                ("hud-done", "Done", done),
                ("hud-done-not-checked", "Done, the result not checked", notChecked),
                ("hud-failed", "Failed on an overloaded provider, in plain words", failed),
                ("hud-failed-key", "Key refused at start, in plain words", keyRefused),
                ("hud-failed-command-key", "Key from a command refused at start", commandKeyRefused),
                ("hud-failed-key-command", "The key command failed with its own words (a timeout in them)", commandFailed),
                ("hud-failed-missing-key", "No key saved: the app's own message, Open Settings first", missingKey)]
    }
}

/// The menu bar's status lines, one under the other, as the menu draws its first item.
private struct MenuStatusStrip: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.body)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
        }
        .frame(width: 320)
        .padding(.vertical, 6)
    }
}
