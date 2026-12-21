import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

/// First launch: permissions, a preset, a key, and a short test run.
struct OnboardingView: View {
    let model: AppModel
    var onFinish: () -> Void
    var onTestRun: (String) -> Void
    @State private var step: Int
    /// One field per provider (a setup can need more than one key).
    @State private var keys: [ProviderKind: String] = [:]
    @State private var serverURL = ""

    static let testTask = "open TextEdit and type hello"
    static let titles = ["Permissions", "Pick a setup", "Add your key", "Try it"]
    /// The window's content size. The header and the buttons stay put; only the step
    /// between them scrolls, so any number of presets fits.
    static let size = CGSize(width: 580, height: 560)

    init(model: AppModel, onFinish: @escaping () -> Void, onTestRun: @escaping (String) -> Void, initialStep: Int = 0) {
        self.model = model
        self.onFinish = onFinish
        self.onTestRun = onTestRun
        _step = State(initialValue: min(max(0, initialStep), Self.titles.count - 1))
    }

    private var titles: [String] { Self.titles }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Welcome to Second Hand").font(.title2.bold())
                        Text("An assistant that uses your Mac with you. Your mouse and keyboard always win.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 6) {
                    ForEach(titles.indices, id: \.self) { i in
                        Capsule()
                            .fill(i <= step ? Color.accentColor : Color.secondary.opacity(0.25))
                            .frame(height: 4)
                    }
                }
                Text("Step \(step + 1) of \(titles.count): \(titles[step])").font(.headline)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        switch step {
                        case 0: permissionsStep
                        case 1: presetStep
                        case 2: keyStep
                        default: testStep
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                }
                .scrollIndicators(.visible) // a long list shows that it scrolls
                // The saved preset is in view when the list is long (a user preset is last).
                .onAppear { showSelectedPreset(proxy) }
                .onChange(of: step) { showSelectedPreset(proxy) }
            }

            Divider()

            HStack {
                if step > 0 { Button("Back") { step -= 1 } }
                Spacer()
                if step < titles.count - 1 {
                    Button("Skip setup") { finish() }.buttonStyle(.borderless)
                    Button("Continue") { step += 1 }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") { finish() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        // Every needed permission just came through: on to the next step.
        .onChange(of: model.permissions.allNeededGranted) { _, granted in
            if granted, step == 0 { step = 1 }
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            PermissionsView(center: model.permissions, embedded: true,
                            onGrantStarted: { ResumeStore().save(ResumePoint(window: .onboarding, step: 0)) },
                            onRestart: { AppRestart.relaunch(resume: ResumePoint(window: .onboarding, step: 0)) })
            if !model.permissions.allNeededGranted {
                Text("You can continue now and grant these later from the menu bar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func showSelectedPreset(_ proxy: ScrollViewProxy) {
        guard step == 1, let id = model.selectedPresetID else { return }
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
    }

    /// Every runnable preset; the saved one is selected (`SetupPicker.selectedPresetID`).
    /// Only a click writes a choice: moving between steps leaves the saved one alone.
    private var presetStep: some View {
        let selected = model.selectedPresetID
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(model.presetOptions.filter(\.runnable)) { p in
                Button {
                    model.update { $0.selectPreset(p.id) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: p.id == selected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(p.id == selected ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(p.name).font(.body.weight(.medium)); GradeBadge(grade: p.grade, untested: p.untested) }
                            Text(p.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .background(p.id == selected ? Color.accentColor.opacity(0.08) : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(p.id)
            }
            Text(GradeBadge.legend).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("You can change models per role later in Settings.").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Exactly what the chosen setup needs: a key for each provider it uses, and the
    /// server's URL when it uses an OpenAI-compatible server.
    private var keyStep: some View {
        let needed = model.providersNeedingKeys
        return VStack(alignment: .leading, spacing: 14) {
            Text("\(model.setupName) runs on \(model.actorName).").font(.callout)
            if model.needsServerURL {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Server URL").font(.body.weight(.medium))
                    TextField("Server URL", text: $serverURL, prompt: Text(verbatim: RuntimeCatalog.localBaseURL.absoluteString), axis: .vertical)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .onSubmit { model.update { $0.compatibleBaseURL = serverURL } }
                    Text("Ollama, LM Studio, vLLM or OpenRouter. A server on this Mac needs no key.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .onAppear { serverURL = model.settings.compatibleBaseURL }
            }
            if needed.isEmpty {
                NoticeLabel(text: "This setup needs no API key.", symbol: "checkmark.circle.fill", tint: .green, font: .callout)
            } else {
                ForEach(needed) { p in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(p.displayName).font(.body.weight(.medium))
                            Spacer()
                            if model.storedKeys.contains(p) {
                                NoticeLabel(text: "In Keychain", symbol: "checkmark.seal.fill", tint: .green)
                            } else if let url = p.keyHelpURL {
                                Link("Get a key", destination: url).font(.caption)
                            }
                        }
                        HStack {
                            SecureField("\(p.displayName) key", text: binding(p), prompt: Text(model.storedKeys.contains(p) ? "Replace key" : "Paste key"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { save(p) }
                            Button("Save") { save(p) }
                                .disabled((keys[p] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
                Text("Keys stay in your macOS Keychain.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func binding(_ p: ProviderKind) -> Binding<String> {
        Binding(get: { keys[p] ?? "" }, set: { keys[p] = $0 })
    }

    private func save(_ p: ProviderKind) {
        if model.saveKey(keys[p] ?? "", for: p) { keys[p] = "" }
    }

    private var testStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Run a short test. Second Hand will open TextEdit and type \u{201C}hello\u{201D} using \(model.actorName). Move your mouse or press a key at any time to take over; press Esc twice to stop.")
                .fixedSize(horizontal: false, vertical: true)
            ReadinessBannerView(banner: model.banner, runAnyway: Binding(get: { model.runAnyway }, set: { model.runAnyway = $0 }))
            if let p = model.missingKeys.first {
                // Why "Run the test" is unavailable, once, and where to fix it.
                NoticeLabel(text: "Add the \(p.displayName) key in step 3 first (Back).", symbol: "key.fill", tint: .orange)
            } else if let hint = model.runHint, model.banner.style == .none {
                NoticeLabel(text: hint, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }
            HStack(spacing: 10) {
                Button {
                    model.update { $0.onboardingDone = true }
                    onTestRun(Self.testTask)
                } label: {
                    Label("Run the test", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canRun(Self.testTask))
                if model.banner.untested, model.missingKeys.isEmpty {
                    // The banner asks for the readiness check: here it is.
                    Button { model.runCheck() } label: { Label("Check this setup", systemImage: "stopwatch") }
                        .controlSize(.large)
                        .disabled(model.check == .running || !model.missingKeys.isEmpty)
                        .help("Sends 10 drawn test screens to the actor model and times its clicks. Uses your API key; never touches your screen.")
                }
            }
            if model.missingKeys.isEmpty { CheckStatusLine(model: model) }
            Text("Afterwards, press \(model.settings.hotkey.display) anywhere to give Second Hand a task.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func finish() {
        model.update { $0.onboardingDone = true }
        onFinish()
    }
}
