import AppKit
import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

extension Color {
    /// Colours for symbols that carry meaning, at 4.5:1 or more against the window and
    /// the pill in both appearances (the system orange, green and red are near 2:1 on
    /// white). Darker in light mode, lighter in dark mode.
    static let attention = adaptive(light: (0.66, 0.31, 0.0), dark: (1.0, 0.66, 0.30))
    static let success = adaptive(light: (0.0, 0.47, 0.20), dark: (0.35, 0.85, 0.50))
    static let failure = adaptive(light: (0.75, 0.10, 0.10), dark: (1.0, 0.45, 0.42))

    private static func adaptive(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
}

extension ReadinessGrade {
    /// The badge's fill: dark enough under a white letter (C: light under a dark one).
    var fill: Color {
        switch self {
        case .A: Color(.sRGB, red: 0.0, green: 0.47, blue: 0.20)
        case .B: Color(.sRGB, red: 0.0, green: 0.42, blue: 0.48)
        case .C: Color(.sRGB, red: 0.98, green: 0.80, blue: 0.18)
        case .F: Color(.sRGB, red: 0.75, green: 0.10, blue: 0.10)
        }
    }

    var letterColor: Color { self == .C ? Color.black.opacity(0.85) : .white }
}

/// A small letter badge for a readiness grade. No letter (a dash) when nothing measured
/// or tested stands behind the grade (`ReadinessBanner.chipGrade` is nil).
struct GradeBadge: View {
    let grade: ReadinessGrade?
    /// Show "not tested" beside the dash (lists, where the legend is far away).
    var caption = false
    /// The setup cannot run now (it lacks its key): the letter on the dash's grey, never a
    /// green "A" beside "Needs a key".
    var neutral = false

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if let grade {
                    Text(grade.rawValue)
                        .font(.caption.weight(.bold).monospaced())
                        .foregroundStyle(neutral ? Color.primary : grade.letterColor)
                } else {
                    Image(systemName: "minus")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: 18, height: 18)
            .background(neutral ? Color.secondary.opacity(0.18) : grade?.fill ?? Color.secondary.opacity(0.18),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            if grade == nil, caption {
                Text("not tested").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(grade.map { "Grade \($0.rawValue)" } ?? "Not tested yet")
        .help(GradeBadge.legend)
    }

    /// What the grades mean, for the tooltip and the legend line.
    static let legend = "A: ready. B: ready, a little slower. C: may be slow or miss clicks. F: cannot drive the screen. A dash: not tested yet, so there is no grade."
}

/// What leads a readiness line (`ReadinessLead`): the grade badge while the setup is
/// ready, else the state's symbol in its colour. The headline beside it says the state, so
/// the symbol is not read out again.
struct ReadinessLeadView: View {
    let lead: ReadinessLead

    var body: some View {
        if case .grade(let g) = lead {
            GradeBadge(grade: g)
        } else if let symbol = lead.symbol {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 18) // where the badge would be, so the headline does not move
                .accessibilityHidden(true)
        }
    }

    private var tint: Color {
        switch lead {
        case .cannotRun: .failure
        case .needsKey: .attention
        case .checking, .grade: .secondary
        }
    }
}

/// A notice that stays readable: the words in the primary text colour, the meaning in
/// the symbol and its colour.
struct NoticeLabel: View {
    let text: String
    let symbol: String
    let tint: Color
    var font: Font = .caption

    var body: some View {
        Label {
            Text(text).foregroundStyle(.primary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(font)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Anthropic Fast  [A]" capsule.
struct SetupChip: View {
    let name: String
    let grade: ReadinessGrade?
    /// False for a setup that cannot run: no grade at all.
    var showsGrade = true

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "cpu")
                .foregroundStyle(.secondary)
            Text(name)
                .lineLimit(1)
            if showsGrade { GradeBadge(grade: grade) }
        }
        .font(.callout)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }
}

/// Yellow banner for grade C, red block for grade F (with "Run anyway"). The words use
/// the primary colour; the symbol and the border carry the colour. A setup that is not
/// tested yet is information, not a warning: the dash chip and plain text, no box.
struct ReadinessBannerView: View {
    let banner: ReadinessBanner
    var runAnyway: Binding<Bool>?
    var onUseRecommended: ((String) -> Void)?
    /// False where the headline already shows just above (the Settings Readiness row).
    var showsTitle = true
    /// What switching to the recommended setup would still need ("Needs an Anthropic key.").
    var recommendationNeeds: String?
    /// The readiness check is running: an untested setup's line leads with the check's
    /// symbol, not the dash (`ReadinessLead.checking`).
    var checking = false

    /// Something to show: a box with nothing in it is never drawn.
    private var hasContent: Bool {
        showsTitle || !banner.messages.isEmpty || (banner.recommendation != nil && onUseRecommended != nil)
            || (banner.allowsRunAnyway && runAnyway != nil)
    }

    var body: some View {
        if banner.style != .none, hasContent {
            if banner.notTested {
                content.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                content
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((banner.style == .blocked ? Color.red : Color.yellow).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder((banner.style == .blocked ? Color.red : Color.yellow).opacity(0.45)))
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showsTitle {
                if banner.notTested {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        ReadinessLeadView(lead: banner.lead(checking: checking))
                        Text(banner.title).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    NoticeLabel(text: banner.title, symbol: banner.style == .blocked ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                                tint: banner.style == .blocked ? .failure : .attention, font: .callout.weight(.semibold))
                }
            }
            ForEach(banner.messages.prefix(3), id: \.self) { m in
                Text(m).font(.callout).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            }
            let rec = onUseRecommended == nil ? nil : banner.recommendation
            if rec != nil || (banner.allowsRunAnyway && runAnyway != nil) {
                HStack(alignment: .firstTextBaseline) {
                    if let rec, let use = onUseRecommended {
                        // Why to switch, and what it would need, then the button: never a button on its own.
                        if let line = banner.recommendationLine {
                            Text([line, recommendationNeeds].compactMap { $0 }.joined(separator: " "))
                                .font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                        }
                        Button("Switch to \(rec.name)") { use(rec.id) }
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                    if banner.allowsRunAnyway, let runAnyway {
                        Toggle("Run anyway", isOn: runAnyway)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                    }
                }
            }
        }
    }
}

/// The readiness check's state, one line: why it cannot run, running, the result, or the error.
struct CheckStatusLine: View {
    let model: AppModel

    var body: some View {
        switch model.check {
        case .idle:
            if model.setupProblem != nil {
                Text("Choose a setup to check it.").font(.caption).foregroundStyle(.secondary)
            } else if model.serverProblem != nil || model.banner.needsKey != nil {
                EmptyView() // the card says it: "Fix the address above.", or what the key needs
            } else if let line = model.keyCommandDraft.checkLine {
                Text(line).font(.caption).foregroundStyle(.secondary)
            } else if let p = model.missingKeys.first {
                // Once: under "Needs a key" the headline's own line says which key.
                Text(KeyName.addToCheck(p, server: model.keyServer?.binding)).font(.caption).foregroundStyle(.secondary)
            }
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking: 10 test screens…").font(.caption).foregroundStyle(.secondary)
            }
        case .done(let grade, let summary):
            HStack(alignment: .firstTextBaseline) {
                GradeBadge(grade: grade)
                Text(summary).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        case .failed(let m):
            NoticeLabel(text: m, symbol: "xmark.octagon.fill", tint: .failure)
        }
    }
}

/// A scroll indicator that stays on screen while the content is longer than its box
/// (overlay scrollers hide until the user scrolls, so a long list did not show that it
/// scrolls). It only shows; the system scroller still appears for dragging.
struct VisibleScroller: ViewModifier {
    /// A soft fade at the bottom edge while more content is below, and at the top edge once
    /// scrolled: a list cut on a row boundary still shows that it goes on.
    var fadesEdges = false

    private struct Metrics: Equatable {
        var offset: CGFloat = 0
        var content: CGFloat = 0
        var container: CGFloat = 0
        /// Content above or below the visible part.
        var above = false
        var below = false
    }

    @State private var m = Metrics()

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.visible)
            .onScrollGeometryChange(for: Metrics.self) { g in
                Metrics(offset: g.contentOffset.y + g.contentInsets.top, content: g.contentSize.height, container: g.containerSize.height,
                        above: g.visibleRect.minY > 1, below: g.visibleRect.maxY < g.contentSize.height - 1)
            } action: { _, new in m = new }
            .overlay(alignment: .top) {
                if fadesEdges, m.above { EdgeFade(edge: .top) }
            }
            .overlay(alignment: .bottom) {
                if fadesEdges, m.below { EdgeFade(edge: .bottom) }
            }
            .overlay(alignment: .trailing) {
                if m.container > 0, m.content > m.container + 1 {
                    GeometryReader { geo in
                        let track = max(0, geo.size.height - 8)
                        let thumb = max(28, track * m.container / m.content)
                        let progress = min(1, max(0, m.offset / (m.content - m.container)))
                        ZStack(alignment: .top) {
                            Capsule().fill(Color.secondary.opacity(0.14))
                            Capsule().fill(Color.secondary.opacity(0.55))
                                .frame(height: thumb)
                                .offset(y: (track - thumb) * progress)
                        }
                        .frame(width: 5, height: track)
                        .padding(.vertical, 4)
                    }
                    .frame(width: 5)
                    .padding(.trailing, 3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

/// The window's background fading out from one edge of a scroll area, over the content
/// that runs past it, with a faint shade right at the edge, so the cue shows even where
/// the edge falls between two rows. It only shows; clicks go through.
private struct EdgeFade: View {
    let edge: VerticalEdge

    var body: some View {
        let bg = Color(nsColor: .windowBackgroundColor)
        let from: UnitPoint = edge == .top ? .top : .bottom
        let to: UnitPoint = edge == .top ? .bottom : .top
        ZStack(alignment: edge == .top ? .top : .bottom) {
            LinearGradient(colors: [bg, bg.opacity(0)], startPoint: from, endPoint: to)
            LinearGradient(colors: [Color.primary.opacity(0.10), Color.primary.opacity(0)], startPoint: from, endPoint: to)
                .frame(height: 10)
        }
        .frame(height: 36)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// See `VisibleScroller`. `fadesEdges`: the soft fade where content runs past an edge.
    func visibleScroller(fadesEdges: Bool = false) -> some View { modifier(VisibleScroller(fadesEdges: fadesEdges)) }
}

/// "Saved key" or "Key from a command" for one OpenAI-compatible server (Settings'
/// detail card and the welcome guide's step 3), named by its server ("Key for
/// gateway.example.com"). The command is plain app UI: only the user types it (the
/// agent's own input never reaches the app's windows, and the field refuses drops), it
/// is saved only by the Save button and only for this server, and Test command tries the
/// text in the field without ever showing the key. While a task runs it cannot change.
struct KeySourceEditor<SavedKey: View>: View {
    let model: AppModel
    let server: ServerBinding
    /// The label's font, the same as the "Server address" label above it.
    var labelFont: Font = .body.weight(.medium)
    @ViewBuilder var savedKey: () -> SavedKey
    @State private var useCommand = false
    @State private var command = ""


    private var saved: String? { model.settings.keyCommand(for: server) }
    private var trimmed: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var unsaved: Bool { !trimmed.isEmpty && trimmed != saved }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ServerKeyText.keyLabel(server)).font(labelFont)
                Spacer()
                Picker("Key", selection: $useCommand) {
                    Text("Saved key").tag(false)
                    Text("Key from a command").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(model.isRunning)
            }
            if useCommand {
                // The command takes the whole width (it truncates in the middle when it must);
                // its buttons sit under it, on the right.
                CommandTextField(text: $command, placeholder: "my-gateway-cli token", isEnabled: !model.isRunning)
                    .accessibilityLabel("Command")
                HStack {
                    Spacer()
                    Button("Test command") { model.testKeyCommand(command, for: server) }
                        .disabled(trimmed.isEmpty || model.keyTest.isRunning)
                        .help("Runs the command in the field now, saved or not, and says whether it printed a key. The key is never shown, and the server is not contacted.")
                        .fixedSize()
                    if saved != nil {
                        // Remove before Save, as elsewhere: the saved command goes, the field empties.
                        Button("Remove", role: .destructive) {
                            model.setKeyCommand(nil, for: server)
                            command = ""
                        }
                        .disabled(model.isRunning)
                        .help("Stop using a command for \(server.displayHost)")
                        .fixedSize()
                    }
                    Button("Save") { model.setKeyCommand(command, for: server) }
                        .disabled(!unsaved || model.isRunning)
                        .help("Use this command for \(server.displayHost)")
                        .fixedSize()
                }
                Text(KeyCommandText.caption)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if unsaved {
                    NoticeLabel(text: KeyCommandText.unsavedNotice, symbol: "square.and.arrow.down", tint: .attention)
                }
                testStatus
            } else {
                savedKey()
            }
        }
        .onAppear(perform: load)
        .onChange(of: server) { load() }
        // "Saved key" is a choice: the saved command goes, and the saved key is used again.
        .onChange(of: useCommand) { _, on in
            if !on, saved != nil { model.setKeyCommand(nil, for: server) }
            report()
        }
        .onChange(of: command) { report() }
        .onChange(of: model.settings.keyCommands) { report() }
        .onDisappear { model.noteKeyCommandDraft(.none) }
    }

    /// Tells the model whether the field holds text that is not saved (the check and
    /// the guide's Continue wait for Save), or nothing at all.
    private func report() {
        let draft: KeyCommandDraft = !useCommand ? .none : unsaved ? .unsaved : (trimmed.isEmpty && saved == nil ? .empty : .none)
        model.noteKeyCommandDraft(draft)
    }

    /// The result of a test of the text now in the field; a result for other text
    /// (the field was edited since) is not shown.
    @ViewBuilder private var testStatus: some View {
        // Only a test run since the window opened: an old "printed a key" is not news.
        if model.keyTest.command == trimmed, model.keyTestIsFresh || model.keyTest.isRunning {
            switch model.keyTest {
            case .idle:
                EmptyView()
            case .running:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Running the command…").font(.caption).foregroundStyle(.secondary)
                }
            case .passed(_, let n):
                NoticeLabel(text: "The command printed a key (\(n) characters). The server was not contacted.", symbol: "checkmark.circle.fill", tint: .success)
            case .failed(_, let m, _):
                HStack(alignment: .firstTextBaseline) {
                    NoticeLabel(text: m, symbol: "xmark.octagon.fill", tint: .failure)
                    Spacer(minLength: 8)
                    Button("Copy details") { model.copyKeyTestDetails() } // as tall as the buttons above it
                        .help("Copy the message and the exit status")
                        .fixedSize()
                }
                if let next = CommandKeyError.nextStep(for: m) {
                    Text(next).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func load() {
        let unsavedPreview = model.previewUnsavedKeyCommand
        useCommand = saved != nil || model.previewEmptyKeyCommand || unsavedPreview != nil
        command = unsavedPreview ?? saved ?? ""
        report()
    }
}

/// The key command's field: a monospaced one-line field that refuses drops
/// (`DropRefusingTextField`). Typing changes only this field; Save stores it.
struct CommandTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isEnabled: Bool

    func makeNSView(context: Context) -> DropRefusingTextField {
        let f = DropRefusingTextField(frame: .zero)
        f.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        f.placeholderString = placeholder
        f.stringValue = text
        f.delegate = context.coordinator
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // A command longer than the field shows its start and its end.
        f.usesSingleLineMode = true
        f.lineBreakMode = .byTruncatingMiddle
        f.cell?.lineBreakMode = .byTruncatingMiddle
        f.cell?.isScrollable = false
        return f
    }

    func updateNSView(_ f: DropRefusingTextField, context: Context) {
        context.coordinator.text = $text
        if f.stringValue != text { f.stringValue = text }
        if f.placeholderString != placeholder { f.placeholderString = placeholder }
        if f.isEnabled != isEnabled {
            // A task started mid-edit: end the edit first, so the field editor lets go.
            if !isEnabled, f.currentEditor() != nil { f.window?.makeFirstResponder(nil) }
            f.isEnabled = isEnabled
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ note: Notification) {
            guard let f = note.object as? NSTextField else { return }
            text.wrappedValue = f.stringValue
        }
    }
}

/// The OpenAI-compatible key saved for one server: saved (with Replace and Remove), or
/// the paste field. A key saved for another server never shows here, and is never sent
/// to this one.
struct CompatibleKeyField: View {
    let model: AppModel
    let server: ServerBinding
    /// Remove next to Replace.
    var allowsRemove = true
    @State private var text = ""
    @State private var replacing = false

    private var saved: Bool { model.savedCompatibleServers.contains(server) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if saved && !replacing {
                HStack {
                    NoticeLabel(text: "Key saved for \(server.displayHost)", symbol: "checkmark.seal.fill", tint: .success, font: .callout)
                    Spacer()
                    // Remove on the left, as on the API Keys tab.
                    if allowsRemove {
                        Button("Remove", role: .destructive) { model.removeKey(for: .openAICompatible) }
                    }
                    Button("Replace") { replacing = true }
                }
            } else {
                HStack {
                    SecureField(ServerKeyText.keyLabel(server), text: $text, prompt: Text(saved ? "New key" : "Paste key"))
                        .labelsHidden()
                        .accessibilityLabel(ServerKeyText.keyLabel(server))
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(save)
                    Button("Save", action: save).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || !server.roundTrips)
                }
                if !server.roundTrips {
                    NoticeLabel(text: ServerKeyText.cannotHoldKey, symbol: "xmark.octagon.fill", tint: .failure)
                } else if !saved, let note = ServerKeyText.keyNote(server, captionSaysNoKey: model.addressCaptionSaysNoKey) {
                    // Once: on this Mac's default address the caption above says it.
                    Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onChange(of: server) {
            text = ""
            replacing = false
        }
    }

    private func save() {
        if model.saveKey(text, for: .openAICompatible) {
            text = ""
            replacing = false
        }
    }
}

/// The selected setup's server address: the one the person saved for it, else its own
/// catalog address ("Set by this setup"), else the default on this Mac. Editing it saves an
/// address for this setup only (Return); "Reset to the default address" removes it. Text
/// that is not saved is never called saved: an edit says "Not saved yet", and an address that
/// is not valid says it was not saved and what a valid one is, while the Readiness card says
/// the setup cannot run (`AppModel.addressDraftProblem`).
struct ServerAddressField: View {
    let model: AppModel
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Server address", text: $text, prompt: Text(verbatim: model.defaultServerAddress), axis: .vertical)
                .lineLimit(1...3) // a long address wraps instead of running out of the field
                .labelsHidden()
                .accessibilityLabel("Server address") // a field that wraps loses its own label outside a form
                .multilineTextAlignment(.leading)
                .textFieldStyle(.roundedBorder)
                .onSubmit { error = model.setServerAddress(text) }
            HStack(alignment: .firstTextBaseline) {
                if let kept = keptButRefused {
                    // One line: it is stored, and why it is not used, never "Saved" over a refusal.
                    NoticeLabel(text: kept, symbol: "xmark.octagon.fill", tint: .failure)
                } else if let caption {
                    Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if model.savedServerAddress != nil {
                    Button("Reset to the default address") {
                        model.resetServerAddress()
                        text = model.defaultServerAddress
                        error = nil
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Use \(model.defaultServerAddress) for this setup")
                }
            }
            if keptButRefused != nil {
                EmptyView() // said in the status line above
            } else if let problem = error ?? model.serverProblem {
                NoticeLabel(text: problem, symbol: "xmark.octagon.fill", tint: .failure)
            } else if let s = model.server, s.keyUse == .notOverHTTP(blocksRun: false) {
                // On the local network the run goes on, without a key: say what will happen.
                NoticeLabel(text: ServerKeyText.networkWithoutKey, symbol: "info.circle", tint: .secondary)
            }
        }
        .onAppear(perform: load)
        .onChange(of: model.selectedPresetID) { load() }
        .onChange(of: text) {
            // The refusal stays while the text is still not an address.
            guard error != nil, edited == false || ServerAddress.parse(text, source: .settings).isValid else { return }
            error = nil
            model.clearAddressDraft()
        }
    }

    /// The address the setup uses now.
    private var current: String { model.savedServerAddress ?? model.defaultServerAddress }
    /// The field holds other text than that address.
    private var edited: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines) != current }

    /// The address in force is stored (saved for this setup, or set by it) but refused: plain
    /// http elsewhere, or a host a key cannot be saved for. One line says both
    /// (`ServerKeyText.keptButNotUsed`). Nil otherwise, and while the field holds other text.
    private var keptButRefused: String? {
        guard error == nil, !edited, let problem = model.serverProblem else { return nil }
        let saved = model.savedServerAddress != nil
        guard saved || model.preset?.baseURL != nil else { return nil }
        return ServerKeyText.keptButNotUsed(problem, saved: saved)
    }

    /// Where the address comes from, and the no-key hint only for this Mac. None while the
    /// field holds a refused address (its notice says it was not saved).
    private var caption: String? {
        if error != nil { return nil }
        if edited { return "Not saved yet. Press Return to save it." }
        if model.savedServerAddress != nil { return "Saved for this setup." }
        if model.preset?.baseURL != nil { return "Set by this setup." }
        return ServerKeyText.addressCaption(model.keyServer)
    }

    private func load() {
        text = current
        error = nil
        model.clearAddressDraft()
        if let draft = model.previewAddressDraft { // `--render-screens`: the text as typed and committed
            text = draft
            error = model.setServerAddress(draft)
        }
    }
}

/// Keeps a text field from taking first focus, with its text selected, when a screen
/// opens: the window itself keeps the focus until the person clicks a field (or presses
/// Tab). It acts when the view enters a window and when that window becomes key, the two
/// moments AppKit and SwiftUI pick a first field.
struct NoInitialFieldFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { FocusKeeper() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class FocusKeeper: NSView {
        private var observer: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let w = window else { return }
            clear(w)
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let w = self.window else { return }
                    self.clear(w)
                    if let o = self.observer { NotificationCenter.default.removeObserver(o) }
                    self.observer = nil // once: a field the person clicks keeps its focus
                }
            }
        }

        /// On the next turns of the run loop: SwiftUI assigns its first focus after layout.
        private func clear(_ w: NSWindow) {
            for delay in [0.0, 0.15] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak w] in
                    guard let w, Self.isTextField(w.firstResponder) else { return }
                    w.makeFirstResponder(nil)
                }
            }
        }

        static func isTextField(_ r: NSResponder?) -> Bool {
            if let t = r as? NSTextView { return t.isFieldEditor || t.delegate is NSTextField }
            return r is NSTextField
        }
    }
}
