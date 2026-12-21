import AppKit
import SecondHandCore
import SecondHandProtocol
import SecondHandRuntime
import SwiftUI
import UniformTypeIdentifiers

enum SettingsTab: String, CaseIterable, Identifiable {
    case setup, keys, general, permissions
    var id: String { rawValue }
}

struct SettingsView: View {
    let model: AppModel
    @State var tab: SettingsTab = .setup

    var body: some View {
        TabView(selection: $tab) {
            SetupPane(model: model)
                .tabItem { Label("Setup", systemImage: "cpu") }
                .tag(SettingsTab.setup)
            KeysPane(model: model)
                .tabItem { Label("API Keys", systemImage: "key") }
                .tag(SettingsTab.keys)
            GeneralPane(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
            ScrollView {
                PermissionsView(model: model.permissions)
                    .frame(maxWidth: .infinity)
            }
            .tabItem { Label("Permissions", systemImage: "lock.shield") }
            .tag(SettingsTab.permissions)
        }
        // The window is resizable down to its minimum; each tab scrolls inside it.
        .frame(minWidth: WindowManager.settingsMinSize.width, maxWidth: .infinity,
               minHeight: WindowManager.settingsMinSize.height, maxHeight: .infinity)
    }
}

// MARK: - Setup

struct SetupPane: View {
    let model: AppModel
    @State private var baseURL = ""

    var body: some View {
        Form {
            Section {
                // Its own scroll area: with many presets the sections below stay close,
                // and the saved preset is scrolled into view.
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(model.presetOptions) { p in
                                PresetRow(option: p, selected: p.id == model.selectedPresetID) {
                                    model.update { $0.selectPreset(p.id) }
                                }
                                .id(p.id)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 120, maxHeight: 260)
                    .onAppear {
                        guard let id = model.selectedPresetID else { return }
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            } header: {
                Text("Model setup")
            } footer: {
                Text("A preset picks a model for each job. The actor sees the screen and acts; the watcher checks the work; safety reviews risky actions; the planner plans long tasks.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Models by role") {
                ForEach(ModelRole.allCases, id: \.self) { role in
                    RolePicker(model: model, role: role)
                }
                if model.usesCompatibleProvider {
                    LabeledContent("Server URL") {
                        TextField("Server URL", text: $baseURL, prompt: Text(verbatim: RuntimeCatalog.localBaseURL.absoluteString))
                            .labelsHidden() // in a Form the title would show as a second label
                            .multilineTextAlignment(.leading)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { model.update { $0.compatibleBaseURL = baseURL } }
                    }
                    Text("Ollama, LM Studio, vLLM or OpenRouter. Local servers need no key.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Readiness") {
                HStack(alignment: .firstTextBaseline) {
                    GradeBadge(grade: model.banner.grade, untested: model.banner.untested)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.banner.title).font(.headline)
                        Text(model.banner.basis).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    checkButton
                }
                ReadinessBannerView(banner: model.banner, onUseRecommended: { id in model.update { $0.selectPreset(id) } })
                checkStatus
                if model.banner.style == .none, !model.banner.allNotes.isEmpty {
                    ForEach(model.banner.allNotes, id: \.self) { n in
                        Label(n, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { baseURL = model.settings.compatibleBaseURL }
    }

    private var checkButton: some View {
        Button {
            model.runCheck()
        } label: {
            if model.check == .running {
                ProgressView().controlSize(.small)
            } else {
                Label("Check this setup", systemImage: "stopwatch")
            }
        }
        .disabled(model.check == .running || !model.missingKeys.isEmpty)
        .help("Sends 10 drawn test screens to the actor model and times its clicks. Uses your API key; never touches your screen.")
    }

    @ViewBuilder private var checkStatus: some View {
        switch model.check {
        case .idle:
            if !model.missingKeys.isEmpty {
                Text("Add the \(model.missingKeys[0].displayName) key in API Keys to run the check.").font(.caption).foregroundStyle(.secondary)
            }
        case .running:
            Text("Checking: 10 test screens…").font(.caption).foregroundStyle(.secondary)
        case .done(let grade, let summary):
            HStack { GradeBadge(grade: grade); Text(summary).font(.caption) }
        case .failed(let m):
            Label(m, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red)
        }
    }
}

private struct PresetRow: View {
    let option: PresetOption
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .font(.body)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(option.name).font(.body.weight(.medium))
                        GradeBadge(grade: option.grade, untested: option.untested)
                        if !option.runnable {
                            Text("Coming later").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    Text(option.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let w = option.warning {
                        Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!option.runnable)
        .opacity(option.runnable ? 1 : 0.55)
    }
}

private struct RolePicker: View {
    let model: AppModel
    let role: ModelRole
    @State private var customID = ""

    private static let presetDefault = "__preset__"

    var body: some View {
        let override = model.settings.override(for: role)
        let options = SetupPicker.models(for: role, catalog: model.catalog, current: override)
        Picker(role.rawValue.capitalized, selection: Binding(
            get: { override?.description ?? Self.presetDefault },
            set: { id in
                let choice = options.first { $0.id == id }?.choice
                model.update { $0.setOverride(id == Self.presetDefault ? nil : choice, for: role) }
            })) {
            Text("Preset: \(presetLabel)").tag(Self.presetDefault)
            Divider()
            ForEach(options) { o in
                Text(o.recommended ? "\(o.title)  ★" : o.title).tag(o.id)
            }
        }
        .help(helpText)
    }

    private var presetLabel: String {
        var base = model.settings
        base.setOverride(nil, for: role)
        return SetupPicker.fallbackLabel(for: role, setup: base.setup(catalog: model.catalog), catalog: model.catalog)
    }

    private var helpText: String {
        switch role {
        case .actor: "Sees the screen and acts. Needs to be fast and accurate."
        case .planner: "Optional stronger model for long tasks."
        case .watcher: "Checks whether actions worked and the task is done."
        case .safety: "Reviews risky actions like sending or deleting."
        }
    }
}

// MARK: - Keys

struct KeysPane: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                ForEach(ProviderKind.allCases) { p in
                    KeyRow(model: model, provider: p)
                }
            } footer: {
                Text("Keys are stored only in your macOS Keychain and sent only to that provider. They are never written to disk by Second Hand.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshKeys() }
    }
}

private struct KeyRow: View {
    let model: AppModel
    let provider: ProviderKind
    @State private var text = ""
    @State private var saved = false

    private var stored: Bool { model.storedKeys.contains(provider) }
    private var needed: Bool { model.providersNeedingKeys.contains(provider) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(provider.displayName).font(.body.weight(.medium))
                if needed { Text("used by this setup").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                if stored {
                    Label("In Keychain", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.green)
                } else if model.hasEnvironmentKey(provider) {
                    Label("From \(provider.environmentVariable)", systemImage: "terminal").font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("Not set", systemImage: needed ? "exclamationmark.circle.fill" : "circle.dashed")
                        .font(.caption).foregroundStyle(needed ? .red : .secondary)
                }
            }
            HStack {
                SecureField("\(provider.displayName) key", text: $text, prompt: Text(stored ? "Replace key" : "Paste key"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Save", action: save).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                if stored {
                    Button("Remove", role: .destructive) { model.removeKey(for: provider) }
                }
                if let url = provider.keyHelpURL {
                    Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                        .help("Get a \(provider.displayName) key")
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func save() {
        if model.saveKey(text, for: provider) { text = "" }
    }
}

// MARK: - Voice

/// Microphone and speech preferences, with a line saying whether voice can run here.
private struct VoiceSection: View {
    let model: AppModel

    var body: some View {
        Section {
            if let notice = VoiceNotice.caption(model.voiceAvailability), !model.isListening {
                Label(notice, systemImage: "mic.slash")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LabeledContent("Status") {
                Label(status, systemImage: statusSymbol)
                    .foregroundStyle(supported ? Color.secondary : Color.orange)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
            Group {
                Toggle("Listen when the command bar opens", isOn: Binding(get: { model.settings.voice.listenOnOpen },
                                                                         set: { v in model.update { $0.voice.listenOnOpen = v } }))
                Toggle("Run when I stop talking", isOn: Binding(get: { model.settings.voice.runWhenUserStopsTalking },
                                                               set: { v in model.update { $0.voice.runWhenUserStopsTalking = v } }))
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Plan while I talk", isOn: Binding(get: { model.settings.voice.planWhileTalking },
                                                              set: { v in model.update { $0.voice.planWhileTalking = v } }))
                    Text("When you pause, starts screen capture and a planner call before the task is committed, so the task starts sooner. Only setups with a planner.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Picker("End-of-speech pause", selection: Binding(get: { model.settings.voice.endPauseMs },
                                                                 set: { v in model.update { $0.voice.endPauseMs = v } })) {
                    ForEach(VoiceSettings.pauseChoices, id: \.self) { ms in
                        Text(String(format: "%.1f s", Double(ms) / 1000)).tag(ms)
                    }
                }
            }
            .disabled(!supported)
        } header: {
            Text("Voice")
        } footer: {
            Text("Press ⌘L in the command bar to talk. While a task runs, talk over the agent to redirect it, or say \"stop\". Speech is turned into text on this Mac: audio never leaves it, and neither audio nor what you said is saved or logged.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { model.refreshVoiceAvailability() }
    }

    /// False on macOS 15 or for a language the on-device model lacks.
    private var supported: Bool {
        switch model.voiceAvailability {
        case .needsNewerSystem?, .unsupportedLocale?: false
        default: true
        }
    }

    private var status: String {
        if model.isListening { return "Listening" }
        return model.voiceAvailability?.summary ?? "Checking…"
    }

    private var statusSymbol: String {
        switch model.voiceAvailability {
        case .ready?: "checkmark.circle"
        case .needsDownload?, .preparing?: "arrow.down.circle"
        default: "exclamationmark.triangle"
        }
    }
}

// MARK: - General

struct GeneralPane: View {
    let model: AppModel
    @State private var recording = false
    @State private var monitor: Any?
    @State private var newBundleID = ""
    @State private var hotkeyError: String?

    var body: some View {
        Form {
            Section("Command bar") {
                LabeledContent("Shortcut") {
                    HStack {
                        Button(recording ? "Press keys…" : model.settings.hotkey.display) { toggleRecording() }
                            .font(.body.monospaced())
                        if model.settings.hotkey != .default {
                            Button("Reset") { model.update { $0.hotkey = .default } }.controlSize(.small)
                        }
                    }
                }
                if let hotkeyError { Text(hotkeyError).font(.caption).foregroundStyle(.red) }
                if !model.hotkeyAvailable, !recording {
                    Label(HotkeyNotice.settingsMessage(model.settings.hotkey), systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VoiceSection(model: model)

            Section("Pointer") {
                Picker("Cursor speed", selection: Binding(get: { model.settings.cursorSpeed },
                                                          set: { v in model.update { $0.cursorSpeed = v } })) {
                    Text("Instant").tag(MoveSpeed.instant)
                    Text("Fast").tag(MoveSpeed.fast)
                    Text("Smooth (easy to follow)").tag(MoveSpeed.smooth)
                }
                Toggle("Show the agent's cursor and marks", isOn: Binding(get: { model.settings.showOverlay },
                                                                         set: { v in model.update { $0.showOverlay = v } }))
            }

            Section {
                ForEach(model.settings.blockedApps, id: \.self) { id in
                    HStack {
                        Text(appName(id)).lineLimit(1)
                        Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button { model.update { $0.blockedApps.removeAll { $0 == id } } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Bundle ID", text: $newBundleID, prompt: Text(verbatim: "Bundle ID, e.g. com.example.bank"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { add(newBundleID) }
                    Button("Add") { add(newBundleID) }.disabled(newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Choose App…", action: chooseApp)
                }
            } header: {
                Text("Blocked apps")
            } footer: {
                Text("The agent never clicks or types in these apps. Password managers, Keychain Access, terminals and the privacy panes of System Settings are always blocked.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Audit log") {
                LabeledContent("Location") {
                    Text(model.settings.auditURL.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: model.settings.auditURL, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([model.settings.auditURL])
                    }
                    Button("Change…", action: chooseAuditFolder)
                    if model.settings.auditDirectory != nil {
                        Button("Use Default") { model.update { $0.auditDirectory = nil } }
                    }
                }
                Text("One JSON line per action: what ran, where, the safety verdict and the result. Typed secrets are redacted.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onDisappear(perform: stopRecording)
    }

    private func toggleRecording() {
        recording ? stopRecording() : startRecording()
    }

    private func startRecording() {
        hotkeyError = nil
        recording = true
        HotkeyCenter.shared.unregister()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape cancels
                stopRecording()
                return nil
            }
            let spec = HotkeyCenter.spec(from: event)
            if spec.isValid {
                model.update { $0.hotkey = spec }
                stopRecording()
            } else {
                hotkeyError = "Use at least one of ⌘, ⌃ or ⌥ (or a function key)."
            }
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { model.reregisterHotkey() }
        recording = false
    }

    private func add(_ id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        model.update { if !$0.blockedApps.contains(trimmed) { $0.blockedApps.append(trimmed) } }
        newBundleID = ""
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier { add(id) }
        }
    }

    private func chooseAuditFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model.settings.auditURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.update { $0.auditDirectory = url.path }
    }

    private func appName(_ id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
