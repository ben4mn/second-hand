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
                PermissionsView(center: model.permissions, embedded: true,
                                onRestart: { AppRestart.relaunch(resume: ResumePoint(window: .settings, step: 0)) })
                    .padding(20)
            }
            // As every tab: room under the last row, and a page longer than the window shows that it scrolls.
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: SettingsLayout.bottomRoom).allowsHitTesting(false) }
            .visibleScroller()
            .tabItem { Label("Permissions", systemImage: "lock.shield") }
            .tag(SettingsTab.permissions)
        }
        // The window is resizable down to its minimum; each tab scrolls inside it.
        .frame(minWidth: WindowManager.settingsMinSize.width, maxWidth: .infinity,
               minHeight: WindowManager.settingsMinSize.height, maxHeight: .infinity)
        .onAppear {
            if let t = model.settingsTabRequest { tab = t }
            model.settingsTabChanged(tab)
        }
        .onChange(of: tab) { model.settingsTabChanged(tab) }
        .onChange(of: model.settingsTabRequestCount) { if let t = model.settingsTabRequest { tab = t } } // a result's "Open Settings"
    }
}

/// Spacing the Settings tabs share.
enum SettingsLayout {
    /// Extra room under a tab's last row, on top of the form's own.
    static let bottomRoom: CGFloat = 28
}

// MARK: - Setup

struct SetupPane: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                // One menu, not a list: any number of setups fits, and the page keeps a
                // single scroll area. Closed, it shows the name only; the grade is in the
                // card and the Readiness section.
                LabeledContent("Setup") {
                    Menu {
                        ForEach(model.presetOptions.filter(\.runnable)) { p in
                            Button { model.update { $0.selectPreset(p.id) } } label: {
                                if p.id == model.selectedPresetID { Label(p.menuTitle, systemImage: "checkmark") } else { Text(p.menuTitle) }
                            }
                        }
                    } label: {
                        Text(model.setupName)
                    }
                    .fixedSize()
                }
                if let card = model.presetDetail {
                    // Its grade in the neutral style while the setup cannot run now (needs a key).
                    PresetCard(card: card, neutralGrade: model.banner.blocksRunNow)
                }
                if model.usesCompatibleProvider {
                    ServerGroup(model: model)
                }
            } header: {
                Text("Model setup")
            } footer: {
                Text("A setup picks a model for each job. The actor sees the screen and acts; the watcher checks the work; safety reviews risky actions; the planner plans long tasks.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            // Right under the setup: whether it is ready, and the check.
            Section("Readiness") {
                HStack(alignment: .firstTextBaseline) {
                    // Ready: the grade badge. Anything else: the state's symbol, never a grade
                    // beside a state that keeps the setup from running (the grade is by the name above).
                    ReadinessLeadView(lead: model.banner.lead(checking: model.check == .running))
                    VStack(alignment: .leading, spacing: 2) {
                        // "Cannot run", "Needs a key" (the menu's words), "Not tested yet." or the
                        // grade's headline ("Checking again" while a check runs); what to do or
                        // what it rests on under it.
                        Text(model.banner.headline(checking: model.check == .running))
                            .font(.headline).fixedSize(horizontal: false, vertical: true)
                        if let line = model.banner.subline {
                            Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if model.banner.needsKey != nil,
                       KeyNeed.addedOnKeysTab(missingKeys: model.missingKeys, draft: model.keyCommandDraft, commandFailed: model.keyCommandFailed) {
                        // "Add the Anthropic key": the place to add it, one click away.
                        Button(KeyNeed.openKeysTitle) { model.showSettingsTab(.keys) }
                            .fixedSize()
                            .help("Open the API Keys tab")
                    }
                    checkButton
                }
                ReadinessBannerView(banner: model.banner, onUseRecommended: { id in model.update { $0.selectPreset(id) } },
                                    showsTitle: false, // the headline is in the row above
                                    recommendationNeeds: model.banner.recommendation.flatMap { KeyStatus.needsLine(model.missingKeys(forPreset: $0.id)) })
                checkStatus
                if model.banner.style == .none, !model.banner.allNotes.isEmpty {
                    ForEach(model.banner.allNotes, id: \.self) { n in
                        Label(n, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            // A setup that is not in the catalog has no models to show: never another setup's.
            if model.setupProblem == nil {
                Section("Models by role") {
                    ForEach(ModelRole.allCases, id: \.self) { role in
                        RolePicker(model: model, role: role)
                    }
                    PlanFirstToggle(model: model)
                }
            }
        }
        .formStyle(.grouped)
        // Room under the last row: a page that only just runs past the window's bottom edge
        // reads as cut off, not as one that scrolls.
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: SettingsLayout.bottomRoom).allowsHitTesting(false) }
        .visibleScroller() // a page longer than the window shows that it scrolls
        // No field takes focus by itself (with its text selected) when the tab opens: one
        // stray key would replace the server address.
        .background(NoInitialFieldFocus())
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
        // Off until the setup can run and has its key (a failed command: until a Test passes
        // or the command changes).
        .disabled(model.check == .running || !model.missingKeys.isEmpty || model.serverProblem != nil || !model.banner.allowsCheck)
        .help("Sends 10 drawn test screens to the actor model and times its clicks. Uses your API key; never touches your screen.")
        .fixedSize()
    }

    private var checkStatus: some View { CheckStatusLine(model: model) }
}

/// The OpenAI-compatible server the setup talks to, in its own group of the detail card:
/// the address it uses and where it comes from, and where its key comes from.
private struct ServerGroup: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Server address").font(.subheadline.weight(.semibold))
            ServerAddressField(model: model)
            // A key for exactly this server, or none: over plain http elsewhere than this
            // Mac no key goes, and a host that cannot hold a key cannot have one; the address
            // field says so instead.
            if let server = model.server?.binding, server.mayCarryKey, model.serverProblem != ServerKeyText.cannotHoldKey {
                KeySourceEditor(model: model, server: server, labelFont: .subheadline.weight(.semibold)) {
                    CompatibleKeyField(model: model, server: server)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// "Plan before acting" (`AppSettings.planFirst`), off and disabled without a planner.
private struct PlanFirstToggle: View {
    let model: AppModel

    var body: some View {
        let reason = PlanFirstSwitch.disabledReason(model.setup)
        VStack(alignment: .leading, spacing: 2) {
            Toggle(PlanFirstSwitch.title, isOn: Binding(get: { model.settings.planFirst && reason == nil },
                                                        set: { v in model.update { $0.planFirst = v } }))
                .disabled(reason != nil)
            Text(reason.map { "\(PlanFirstSwitch.caption) \($0)" } ?? PlanFirstSwitch.caption)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The chosen preset in full: name, grade, summary, any warning, and each role's model.
private struct PresetCard: View {
    let card: PresetDetail
    /// The setup cannot run now (it lacks its key): the catalog grade is drawn neutral, not
    /// green beside "Needs a key".
    var neutralGrade = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(card.name).font(.body.weight(.medium))
                if !card.cannotRun { GradeBadge(grade: card.chipGrade, neutral: neutralGrade) } // a setup that cannot run has no grade
            }
            Text(card.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let w = card.warning {
                NoticeLabel(text: w, symbol: "exclamationmark.triangle.fill", tint: .attention)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                ForEach(card.roles, id: \.role) { r in
                    GridRow {
                        Text(r.role).foregroundStyle(.secondary)
                        Text(r.model)
                    }
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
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
            Text("Setup default: \(presetLabel)").tag(Self.presetDefault)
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
                Text(ServerKeyText.keysFooter(commandActive: model.activeKeyCommand != nil))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: SettingsLayout.bottomRoom).allowsHitTesting(false) }
        .visibleScroller() // a page longer than the window shows that it scrolls
        .background(NoInitialFieldFocus())
        .onAppear { model.refreshKeys() }
    }
}

/// The one key an earlier version saved for every server, tied to none: the person picks
/// its server (the same rules as any address) or removes it. Until then it is sent nowhere.
private struct OldKeyRow: View {
    let model: AppModel
    @State private var address = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(ServerKeyText.oldKeyRow, systemImage: "key")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Server address", text: $address, prompt: Text(ServerKeyText.oldKeyPlaceholder))
                    .labelsHidden()
                    .accessibilityLabel("Server address")
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(move)
                HStack(spacing: 8) {
                    Button("Remove", role: .destructive) { model.removeOldKey() }
                    Button("Use for this server", action: move)
                        .disabled(CompatibleKeyMigration.problem(with: address) != nil)
                }
                .fixedSize()
            }
            // Why the button is off, or why the move failed.
            if let problem = CompatibleKeyMigration.problem(with: address) ?? model.oldKeyMoveProblem {
                Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private func move() { model.moveOldKey(to: address) }
}

private struct KeyRow: View {
    let model: AppModel
    let provider: ProviderKind
    @State private var text = ""
    @State private var saved = false

    private var stored: Bool { model.storedKeys.contains(provider) }
    private var needed: Bool { model.providersNeedingKeys.contains(provider) }
    /// The setup's key for this provider comes from a command (for its server).
    private var command: (command: String, server: ServerBinding)? { provider == .openAICompatible ? model.activeKeyCommand : nil }
    /// The OpenAI-compatible key belongs to this server ("Key for gateway.example.com").
    private var server: ServerBinding? { provider == .openAICompatible ? model.keyServer?.binding : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(provider.displayName).font(.body.weight(.medium))
                if needed { Text("used by this setup").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                switch model.keyRow(provider) { // the same state the welcome guide reads
                case .fromCommand:
                    EmptyView() // said once, below, in place of the paste field
                case .saved:
                    NoticeLabel(text: "In Keychain", symbol: "checkmark.seal.fill", tint: .success)
                case .environment:
                    NoticeLabel(text: "From \(provider.environmentVariable)", symbol: "terminal", tint: .secondary)
                case .none where model.keySaveProblem(for: provider) != nil:
                    EmptyView() // no key can be saved here: one neutral line below says why
                case .none:
                    NoticeLabel(text: needed ? "Needed, not set" : "Not set", symbol: needed ? "exclamationmark.circle.fill" : "circle.dashed",
                                tint: needed ? .failure : .secondary)
                }
            }
            if let command {
                // In place of the paste field: the key is not kept anywhere to paste over.
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Key comes from a command", systemImage: "terminal").font(.callout)
                        Text("Second Hand runs your command for \(command.server.displayHost) when a task starts.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Change on the Setup tab") { model.showSettingsTab(.setup) }
                        .fixedSize()
                }
            } else if provider == .openAICompatible, server == nil {
                Text("Set a valid server address on the Setup tab first.").font(.caption).foregroundStyle(.secondary)
            } else if let server, !server.mayCarryKey {
                NoticeLabel(text: ServerKeyText.httpRefusal, symbol: "exclamationmark.triangle.fill", tint: .attention)
            } else if let problem = model.keySaveProblem(for: provider) {
                // One neutral state with the reason: no "Needed, not set", no field to paste into.
                NoticeLabel(text: problem, symbol: "info.circle", tint: .secondary)
            } else {
            if let server {
                Text(ServerKeyText.keyFor(server)).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                SecureField(server.map(ServerKeyText.keyFor) ?? "\(provider.displayName) key", text: $text, prompt: Text(stored ? "Replace key" : "Paste key"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                // A fixed slot: Save sits at the same place in every row.
                HStack(spacing: 8) {
                    if stored {
                        Button("Remove", role: .destructive) { model.removeKey(for: provider) }
                    }
                    Button("Save", action: save).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .frame(width: 150, alignment: .trailing)
                // The same slot in every row, so the buttons line up.
                Group {
                    if let url = provider.keyHelpURL {
                        Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                            .help(KeyName.getKey(provider))
                            .accessibilityLabel(KeyName.getKey(provider))
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 18)
            }
            if let server, !stored, let note = ServerKeyText.keyNote(server, captionSaysNoKey: false) {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            }
            if provider == .openAICompatible {
                // Keys for other servers stay theirs: listed, never sent here.
                ForEach(model.otherSavedAccounts, id: \.self) { other in
                    // Its own line, its Remove beside its words: apart from this key's Save and Remove.
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Also saved: a key for \(other.label). It is sent only to that server.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Remove", role: .destructive) { model.removeSavedAccount(other) }
                            .fixedSize() // the same height as the row's other buttons
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 4)
                }
                if model.oldKeyNeedsServer {
                    OldKeyRow(model: model)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func save() {
        if model.saveKey(text, for: provider) { text = "" }
    }
}

// MARK: - After a task

/// "Keep the session open after a task" (`AppSettings.keepsSessionOpen`) and its silence
/// limit. For typed and spoken tasks alike, so it has its own section, not Voice's.
private struct SessionSection: View {
    let model: AppModel

    var body: some View {
        Section(SessionSettingCopy.header) {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(SessionSettingCopy.title, isOn: Binding(get: { model.settings.keepsSessionOpen },
                                                               set: { v in model.update { $0.keepsSessionOpen = v } }))
                Text(SessionSettingCopy.caption)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker(SessionSettingCopy.silenceTitle, selection: Binding(get: { model.settings.silenceLimitSeconds },
                                                                       set: { v in model.update { $0.silenceLimitSeconds = v } })) {
                ForEach(AppSettings.silenceChoices, id: \.self) { s in
                    Text(SessionSettingCopy.choice(s)).tag(s)
                }
            }
            .disabled(!model.settings.keepsSessionOpen)
        }
    }
}

// MARK: - Voice

/// Microphone and speech preferences, with a line saying whether voice can run here.
private struct VoiceSection: View {
    let model: AppModel

    var body: some View {
        Section {
            if let notice = VoiceNotice.caption(model.voiceAvailability), !model.isListening {
                // The reason, once (no separate status line saying the same).
                NoticeLabel(text: notice, symbol: "mic.slash.fill", tint: .attention, font: .callout)
            } else {
                LabeledContent("Status") {
                    NoticeLabel(text: status, symbol: statusSymbol, tint: supported ? .secondary : .attention, font: .body)
                        .multilineTextAlignment(.trailing)
                }
            }
            Group {
                // Off and dimmed while voice cannot be used; the saved choices come back with it.
                Toggle("Listen when the command bar opens", isOn: Binding(get: { available && model.settings.voice.listenOnOpen },
                                                                         set: { v in model.update { $0.voice.listenOnOpen = v } }))
                Toggle("Run when I stop talking", isOn: Binding(get: { available && model.settings.voice.runWhenUserStopsTalking },
                                                               set: { v in model.update { $0.voice.runWhenUserStopsTalking = v } }))
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Start while I'm still talking", isOn: Binding(get: { available && model.settings.voice.planWhileTalking },
                                                                          set: { v in model.update { $0.voice.planWhileTalking = v } }))
                    Text("Opens the app you name and prepares the first step before you finish the sentence. A pause in the middle of a sentence can cost one extra model call.")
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
            .disabled(!available)
            .opacity(available ? 1 : 0.5)
        } header: {
            Text("Voice")
        } footer: {
            // How to talk only where talking works.
            Text((available ? "Press ⌘L in the command bar to talk. While a task runs, talk over the agent to redirect it, or say \"stop\". "
                    + (model.settings.keepsSessionOpen ? "After it, while the pill shows Listening, say what's next. " : "") : "")
                 + "Speech is turned into text on this Mac: audio never leaves it, and neither audio nor what you said is saved or logged.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { model.refreshVoiceAvailability() }
    }

    /// Voice can be used now (not just checked: the microphone may be denied).
    private var available: Bool { VoiceNotice.caption(model.voiceAvailability) == nil }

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
                            .accessibilityLabel("Shortcut")
                            .accessibilityValue(recording ? "Press keys" : model.settings.hotkey.display)
                        if model.settings.hotkey != .default {
                            Button("Reset") { model.update { $0.hotkey = .default } }.controlSize(.small)
                        }
                    }
                }
                if let hotkeyError { Text(hotkeyError).font(.caption).foregroundStyle(.red) }
                if !model.hotkeyAvailable, !recording {
                    NoticeLabel(text: HotkeyNotice.settingsMessage(model.settings.hotkey), symbol: "exclamationmark.triangle.fill", tint: .attention)
                }
            }

            SessionSection(model: model)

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

            Section(RequestApprovalCopy.header) {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(RequestApprovalCopy.title, isOn: Binding(get: { model.settings.requestCanApprove },
                                                                    set: { v in model.update { $0.requestCanApprove = v } }))
                    Text(RequestApprovalCopy.caption)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                ForEach(model.settings.blockedApps, id: \.self) { id in
                    HStack {
                        Text(appName(id)).lineLimit(1)
                        Text(id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button { model.update { $0.blockedApps.removeAll { $0 == id } } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(id)")
                            .help("Remove \(id)")
                    }
                }
                HStack {
                    TextField("Bundle ID", text: $newBundleID, prompt: Text(verbatim: "Bundle ID, e.g. com.example.bank"))
                        .labelsHidden()
                        .accessibilityLabel("Bundle ID")
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { add(newBundleID) }
                    Button("Add") { add(newBundleID) }.disabled(newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Choose App…", action: chooseApp)
                }
            } header: {
                Text("Blocked apps")
            } footer: {
                Text(BlockedAppsCopy.footer)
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
        // As the Setup tab: room under the last row, and the scroll indicator while the page
        // is longer than the window (Blocked apps and the Audit log are below the fold).
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: SettingsLayout.bottomRoom).allowsHitTesting(false) }
        .visibleScroller()
        .background(NoInitialFieldFocus())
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
        model.update { $0.blockedApps = BlockedAppsCopy.adding(trimmed, to: $0.blockedApps) }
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
