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
    /// Keys the user chose to replace in step 3.
    @State private var replacing: Set<ProviderKind> = []
    /// Step 2: the selected row's bottom edge in the step's content, and the height of
    /// the box it scrolls in. The list starts at the top unless the selection is below it.
    @State private var selectedRowBottom: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0
    @State private var scrollDecided = false
    /// Step 2's choice: a click selects, Continue applies (`SetupChoice`).
    @State private var choice: SetupChoice

    static let testTask = OnboardingCopy.testTask
    static let titles = ["Permissions", "Pick a setup", "Add your key", "Try it"]
    /// The window's content size. The header and the buttons stay put; only the step
    /// between them scrolls, so any number of presets fits.
    static let size = CGSize(width: 580, height: 600)

    init(model: AppModel, onFinish: @escaping () -> Void, onTestRun: @escaping (String) -> Void, initialStep: Int = 0) {
        self.model = model
        self.onFinish = onFinish
        self.onTestRun = onTestRun
        _step = State(initialValue: min(max(0, initialStep), Self.titles.count - 1))
        _choice = State(initialValue: SetupChoice(saved: model.settings.presetID))
    }

    /// The step names; step 3 is named by what the setup needs ("Connect My Gateway").
    private var titles: [String] {
        var t = Self.titles
        t[2] = OnboardingCopy.connectStepTitle(setupName: model.setupName, needsServer: model.needsServerURL,
                                               keysNeeded: model.providersNeedingKeys)
        return t
    }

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
                    .coordinateSpace(.named(Self.stepSpace))
                }
                // A long list shows that it scrolls: the indicator, and a soft fade at an edge
                // while more rows are past it.
                .visibleScroller(fadesEdges: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleHeight = $0 }
                // The list opens at the top; only a saved setup below the first screenful
                // is scrolled into view (a user preset is last).
                .onChange(of: selectedRowBottom) { showSelectedPreset(proxy) }
                .onChange(of: visibleHeight) { showSelectedPreset(proxy) }
                .onChange(of: step) {
                    scrollDecided = false
                    showSelectedPreset(proxy)
                }
            }

            if step == 1 {
                // The key to the grade chips, pinned under the list: the rows in the first
                // view are explained without scrolling to the end.
                Divider()
                Text(GradeBadge.legend)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
            }

            Divider()

            HStack {
                if step > 0 {
                    Button("Back") { step -= 1 }
                        .accessibilityLabel("Back")
                }
                if step == 0, let off = PermissionSummary.stillOff(model.permissions) {
                    // Seen without scrolling, next to Continue.
                    Text(off).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 260, alignment: .leading)
                }
                Spacer()
                if step < titles.count - 1 {
                    Button("Skip setup") { finish() }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Skip setup")
                    // Step 3 waits for an address that can run and a key (or none needed).
                    let held = step == 2 && continueHold != nil
                    Button("Continue") {
                        if step == 1 { applyChoice() } // the setup changes here, not on a click
                        step += 1
                    }
                    .accessibilityLabel("Continue")
                    // Off, it looks off: the plain grey button, not a dimmed blue one.
                    .mainAction(!held)
                    .disabled(held)
                    .help(step == 2 ? continueHold ?? "" : "")
                } else {
                    // The main button only once the test passed: until then "Run the test" (or
                    // the way to fix the setup) is, and finishing without it stays possible.
                    Button("Done") { finish() }
                        .mainAction(OnboardingCopy.testPassed(model.recent))
                        .accessibilityLabel("Done")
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
        }
    }

    private nonisolated static let stepSpace = "onboarding.step"

    /// Once per visit to step 2, when both sizes are known: scroll only if the selected
    /// row does not fit in the first screenful.
    private func showSelectedPreset(_ proxy: ScrollViewProxy) {
        guard step == 1, !scrollDecided, selectedRowBottom > 0, visibleHeight > 0 else { return }
        let id = choice.selected
        scrollDecided = true
        if selectedRowBottom > visibleHeight - 8 {
            DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
        }
    }

    /// Every runnable preset; the saved one is selected. A click selects a row and saves
    /// nothing: Continue applies the choice; Skip setup and closing the window leave the
    /// setup as it was.
    private var presetStep: some View {
        let selected = choice.selected
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(model.presetOptions.filter(\.runnable)) { p in
                Button {
                    choice.select(p.id)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: p.id == selected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(p.id == selected ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(p.name).font(.body.weight(.medium)); GradeBadge(grade: p.chipGrade, caption: true) }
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
                // Read by Accessibility: the row's name, its summary, and whether it is the choice.
                .accessibilityLabel(p.name)
                .accessibilityValue(p.summary)
                .accessibilityAddTraits(p.id == selected ? [.isSelected] : [])
                .id(p.id)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.stepSpace)).maxY } action: { bottom in
                    if p.id == choice.selected { selectedRowBottom = bottom }
                }
            }
            // The grades' key is pinned under the list (see `body`).
            Text("You can change models per role later in Settings.").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Exactly what the chosen setup needs: a key for each provider it uses, and the
    /// server's address when it uses an OpenAI-compatible server. A server elsewhere needs
    /// a key and one on the local network may take one, from a saved key or a command,
    /// named by its server; one on this Mac needs none, and over plain http elsewhere no
    /// key goes (the address field says so).
    private var keyStep: some View {
        let needed = model.providersNeedingKeys
        let keyServer = model.server?.binding.flatMap { b -> ServerBinding? in
            switch ServerKeyUse(b) {
            case .optional, .required: b
            case .notNeeded, .notOverHTTP: nil
            }
        }
        let others = needed.filter { $0 != .openAICompatible }
        return VStack(alignment: .leading, spacing: 14) {
            Text(OnboardingCopy.modelLine(model.actorName)).font(.callout).foregroundStyle(.secondary)
            if model.needsServerURL {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Server address").font(.body.weight(.medium))
                    ServerAddressField(model: model)
                }
            }
            if let server = keyServer {
                KeySourceEditor(model: model, server: server) {
                    CompatibleKeyField(model: model, server: server)
                    Text("Keys stay in your macOS Keychain.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !others.isEmpty {
                ForEach(others) { p in keyRow(p) }
                Text("Keys stay in your macOS Keychain.").font(.caption).foregroundStyle(.secondary)
            }
            if let line = OnboardingCopy.noKeyLine(asksForKey: keyServer != nil || !others.isEmpty, serverProblem: model.serverProblem,
                                                   captionSaysNoKey: model.needsServerURL && model.addressCaptionSaysNoKey) {
                // Once: not under a server that cannot run (the address field says why), nor
                // where the address caption says a server on this Mac needs no key.
                NoticeLabel(text: line, symbol: "checkmark.circle.fill", tint: .success, font: .callout)
            }
            if let hold = continueHold, model.keyCommandDraft != .unsaved {
                // Why Continue is off, as the way on (an unsaved command's own notice says
                // "Press Save" right above: the button's help carries it then).
                Text(hold).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        // No field takes first focus with its text selected: the window keeps it.
        .background(NoInitialFieldFocus())
    }

    /// A key for `p`, read from the same state as step 4 and the API Keys tab
    /// (`AppModel.keyRow`): a saved key says so, with Replace; none shows the paste field.
    @ViewBuilder
    private func keyRow(_ p: ProviderKind, titled: Bool = true) -> some View {
        let row = model.keyRow(p)
        VStack(alignment: .leading, spacing: 6) {
            if titled || (row == .none && p.keyHelpURL != nil) {
                HStack {
                    if titled { Text("\(p.shortName) key").font(.body.weight(.medium)) }
                    Spacer()
                    if row == .none, let url = p.keyHelpURL {
                        Link("Get a key", destination: url).font(.caption)
                    }
                }
            }
            switch row {
            case .saved where !replacing.contains(p):
                HStack {
                    NoticeLabel(text: "Key saved in the Keychain", symbol: "checkmark.seal.fill", tint: .success, font: .callout)
                    Spacer()
                    // Remove before Replace, as on the API Keys tab.
                    Button("Remove", role: .destructive) { model.removeKey(for: p) }
                    Button("Replace") { replacing.insert(p) }
                }
            case .environment:
                NoticeLabel(text: "Key from \(p.environmentVariable)", symbol: "terminal", tint: .secondary, font: .callout)
            case .fromCommand:
                EmptyView() // the key command above gives it
            default:
                HStack {
                    SecureField("\(p.displayName) key", text: binding(p), prompt: Text(row == .saved ? "New key" : "Paste key"))
                        .labelsHidden()
                        .accessibilityLabel("\(p.displayName) key")
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { save(p) }
                    Button("Save") { save(p) }
                        .disabled((keys[p] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func binding(_ p: ProviderKind) -> Binding<String> {
        Binding(get: { keys[p] ?? "" }, set: { keys[p] = $0 })
    }

    /// Why step 3's Continue is off, said as how to go on (`OnboardingCopy.continueHold`).
    private var continueHold: String? {
        OnboardingCopy.continueHold(serverProblem: model.serverProblem ?? model.addressDraftProblem, draft: model.keyCommandDraft, commandFailed: model.keyCommandFailed,
                                    missingKey: model.keysLoaded && !model.missingKeys.isEmpty,
                                    commandOffered: model.missingKeys.first == .openAICompatible && model.server?.binding != nil)
    }

    private func save(_ p: ProviderKind) {
        if model.saveKey(keys[p] ?? "", for: p) {
            keys[p] = ""
            replacing.remove(p)
        }
    }

    /// The key is missing (by the names-only list): the test cannot run until it is added.
    private var needsKey: Bool { model.serverProblem == nil && model.keysLoaded && !model.missingKeys.isEmpty }

    private var testStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(OnboardingCopy.testIntro(actorName: model.actorName, cannotRun: model.serverProblem != nil, needsKey: needsKey,
                                          permissionsOff: model.permissionNotice != nil))
                .fixedSize(horizontal: false, vertical: true)
            if let line = OnboardingCopy.cannotRunLine(serverProblem: model.serverProblem) {
                // Said plainly, with the reason and where to fix it.
                NoticeLabel(text: line, symbol: "xmark.octagon.fill", tint: .failure, font: .callout)
                Text(OnboardingCopy.cannotRunWhere).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { step = 2 } label: { Label(OnboardingCopy.changeAddressTitle, systemImage: "arrow.uturn.backward") }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            } else if needsKey {
                // "Needs a key", the menu's words, with which key; the way on is back to step 3.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "key.fill").foregroundStyle(Color.attention)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ReadinessBanner.needsKeyTitle).font(.callout.weight(.semibold))
                        if let line = model.banner.subline {
                            Text(line).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Button { step = 2 } label: { Label(OnboardingCopy.addKeyTitle, systemImage: "arrow.uturn.backward") }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            } else {
                // The readiness check's line is about speed and accuracy, never "Not tested
                // yet", so it is not read as the short test's result.
                ReadinessBannerView(banner: OnboardingCopy.stepFourBanner(model.banner),
                                    runAnyway: Binding(get: { model.runAnyway }, set: { model.runAnyway = $0 }),
                                    checking: model.check == .running)
                if model.banner.style == .none, let notice = model.runHint {
                    // Why "Run the test" is unavailable, once (the banner says it when there is one).
                    NoticeLabel(text: notice, symbol: "exclamationmark.triangle.fill", tint: .attention)
                }
                // A permission the test needs is off: say which (only the ones really off),
                // with the way back to step 1 (or the restart) as the main action: that is what
                // blocks the test. The check, which never touches the screen, stays beside it.
                let permissionsOff = model.permissionNotice
                if let off = permissionsOff {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        NoticeLabel(text: off.text, symbol: off.action == .restart ? "arrow.clockwise.circle.fill" : "lock.shield.fill",
                                    tint: .attention, font: .callout)
                        Spacer(minLength: 8)
                        switch off.action {
                        case .openPermissions:
                            Button { step = 0 } label: { Label(OnboardingCopy.backToPermissionsTitle, systemImage: "arrow.uturn.backward") }
                                .mainAction(true)
                                .fixedSize()
                        case .restart:
                            Button("Restart") { AppRestart.relaunch(resume: ResumePoint(window: .onboarding, step: 3)) }
                                .mainAction(true)
                                .fixedSize()
                        }
                    }
                }
                let result = OnboardingCopy.testResult(model.recent)
                HStack(alignment: .top, spacing: 16) {
                    // Each action with a caption, so the two do not sound alike.
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            model.update { $0.onboardingDone = true }
                            onTestRun(Self.testTask)
                        } label: {
                            Label("Run the test", systemImage: "play.fill")
                        }
                        .mainAction(result?.kind != .passed && permissionsOff == nil) // after a pass, Done is
                        .controlSize(.large)
                        .disabled(!model.canRun(Self.testTask) || permissionsOff != nil)
                        Text(OnboardingCopy.testCaption).font(.caption).foregroundStyle(.secondary)
                        if let result {
                            // The test's newest result, with its action.
                            NoticeLabel(text: result.title, symbol: Self.symbol(result.kind), tint: Self.tint(result.kind), font: .callout.weight(.medium))
                                .padding(.top, 2)
                        }
                    }
                    if model.banner.notTested || permissionsOff != nil {
                        // The banner asks for the check: here it is (and while the test cannot run).
                        VStack(alignment: .leading, spacing: 4) {
                            Button { model.runCheck() } label: { Label("Check this setup", systemImage: "stopwatch") }
                                .mainAction(false) // with a permission off, the way back to it is the main action
                                .controlSize(.large)
                                .disabled(model.check == .running || !model.banner.allowsCheck)
                                .help("Sends 10 drawn test screens to the actor model and times its clicks. Uses your API key; never touches your screen.")
                            Text(OnboardingCopy.checkCaption).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let detail = result?.detail {
                    // What went wrong and what to do next, under the result.
                    Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                CheckStatusLine(model: model)
            }
            if model.hotkeyAvailable {
                Text(OnboardingCopy.shortcutLine(model.settings.hotkey, available: true))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                NoticeLabel(text: OnboardingCopy.shortcutLine(model.settings.hotkey, available: false),
                            symbol: "exclamationmark.triangle.fill", tint: .attention)
            }
        }
    }

    private static func symbol(_ kind: OnboardingCopy.TestResult.Kind) -> String {
        switch kind {
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .stopped: "stop.circle"
        }
    }

    private static func tint(_ kind: OnboardingCopy.TestResult.Kind) -> Color {
        switch kind {
        case .passed: .success
        case .failed: .failure
        case .stopped: .secondary
        }
    }

    /// Continue on the setup step: the choice becomes the setup.
    private func applyChoice() {
        let c = choice
        model.update { c.apply(to: &$0) }
        choice = SetupChoice(saved: model.settings.presetID)
    }

    private func finish() {
        model.update { $0.onboardingDone = true }
        onFinish()
    }
}

private extension View {
    /// The window's main button (blue, Return) while `on`; otherwise the plain button, so
    /// a disabled or secondary button never looks like the main one.
    @ViewBuilder
    func mainAction(_ on: Bool) -> some View {
        if on {
            buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        } else {
            buttonStyle(.bordered)
        }
    }
}
