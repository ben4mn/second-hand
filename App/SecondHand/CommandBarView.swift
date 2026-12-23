import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

/// The floating command bar opened with the global hotkey. Type a task, or press the
/// microphone (⌘L) and say it: the live transcript fills the field, the volatile tail
/// dimmer, and the task runs when you stop talking (if that setting is on).
struct CommandBarView: View {
    @Bindable var model: AppModel
    var onRun: (String) -> Void
    var onClose: () -> Void
    var onOpenSettings: () -> Void
    var onOpenPermissions: () -> Void
    @FocusState private var focused: Bool
    @State private var showPresets = false
    /// The user clicked the microphone while voice cannot run: say why.
    @State private var explainVoice = false

    init(model: AppModel, onRun: @escaping (String) -> Void, onClose: @escaping () -> Void,
         onOpenSettings: @escaping () -> Void, onOpenPermissions: @escaping () -> Void) {
        self.model = model
        self.onRun = onRun
        self.onClose = onClose
        self.onOpenSettings = onOpenSettings
        self.onOpenPermissions = onOpenPermissions
    }

    private var banner: ReadinessBanner { model.banner }
    private var voice: VoiceCaption { model.voice }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if voice.isListening {
                    VoiceOrb(level: voice.level, speaking: voice.isSpeaking)
                        .frame(width: 26, height: 26)
                } else {
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: 26)
                }
                ZStack(alignment: .leading) {
                    // Grows to four lines, then scrolls: the user can read what Run will do.
                    TextField(voice.isListening ? "Listening…" : model.waitsForNextRequest ? "What's next?" : "What should I do?",
                              text: $model.commandText, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.plain)
                        .font(.title2)
                        .focused($focused)
                        .accessibilityLabel("Task") // the placeholder is not a name
                        .onSubmit(run)
                        .opacity(liveDraft ? 0 : 1)
                    if liveDraft {
                        LiveTranscript(draft: voice.draft)
                            .font(.title2)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                micButton
                Button(action: run) {
                    Label("Run", systemImage: "play.fill")
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 4)
                }
                // Blocked by the setup: the plain grey button, never a dimmed blue one (and
                // no Return shortcut, which would draw it as the default button; the field's
                // Return still reaches `run`, which refuses).
                .runButtonStyle(blocked: setupBlocksRun)
                .controlSize(.large)
                .disabled(!model.canRun(model.commandText))
            }

            if let notice = model.permissionNotice {
                HStack(spacing: 8) {
                    Label {
                        Text(notice.text).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: notice.action == .restart ? "arrow.clockwise.circle.fill" : "lock.shield.fill")
                            .foregroundStyle(Color.attention)
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    switch notice.action {
                    case .openPermissions:
                        Button("Open Permissions", action: onOpenPermissions)
                    case .restart:
                        Button("Restart") { AppRestart.relaunch(resume: nil) }
                    }
                }
                .controlSize(.small)
                .padding(8)
                .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.orange.opacity(0.35)))
            }

            if showsRecent {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Recent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 2)
                    ForEach(model.recent.latest()) { run in
                        RecentRunRow(run: run) {
                            model.useRecent(run)
                            focused = true
                        }
                    }
                }
                .padding(.leading, 30)
            }

            Divider().opacity(0.5)

            HStack(spacing: 8) {
                Button { showPresets.toggle() } label: {
                    SetupChip(name: model.setupName, grade: banner.chipGrade, showsGrade: banner.showsGrade)
                }
                .buttonStyle(.plain)
                .fixedSize() // the setup's name is never cut
                .help("Change the model setup. \(model.screenLine).")
                .popover(isPresented: $showPresets, arrowEdge: .bottom) {
                    PresetMenu(model: model, onPick: { showPresets = false }, onOpenSettings: {
                        showPresets = false
                        onOpenSettings()
                    })
                }

                if let line = voiceLine {
                    Label(line.text, systemImage: line.symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                } else if model.check == .running {
                    CheckStatusLine(model: model)
                } else if let hint = model.runHint {
                    if hint == ReadinessBanner.notTestedTitle {
                        // Information, not a warning: plain words beside the dash chip, short
                        // enough for one line; the "Check this setup" button says the rest.
                        Text("Not tested yet.")
                            .font(.caption)
                            .fixedSize()
                            .help(hint)
                    } else {
                        let blocking = banner.style == .blocked || !model.missingKeys.isEmpty || model.serverProblem != nil
                        NoticeLabel(text: hint, symbol: blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                                    tint: blocking ? .failure : .attention)
                            .lineLimit(3)
                            .layoutPriority(1)
                            .help(hint)
                        if model.serverProblem != nil {
                            // The fix is the address, in Settings.
                            Button("Open Settings") {
                                model.showSettingsTab(.setup)
                                onOpenSettings()
                            }
                            .controlSize(.small)
                            .fixedSize()
                            .help("Change the server address on the Setup tab")
                        } else if banner.style != .none, model.missingKeys.isEmpty {
                            // The next step for a weak setup: another one.
                            Button("Change setup") { showPresets = true }
                                .controlSize(.small)
                                .fixedSize()
                                .help("Pick another setup")
                        }
                    }
                }
                Spacer(minLength: 4)
                if banner.allowsRunAnyway {
                    Toggle("Run anyway", isOn: $model.runAnyway)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                }
                if model.banner.notTested, model.missingKeys.isEmpty, model.serverProblem == nil, model.check != .running {
                    // The hint asks for the check: run it from here.
                    Button("Check this setup") { model.runCheck() }
                        .controlSize(.small)
                        .fixedSize()
                        .help("Sends 10 drawn test screens to the actor model and times its clicks. Never touches your screen.")
                }
                Text("esc to close")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Button(action: onOpenSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Settings")
                    .accessibilityLabel("Settings")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 700)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .onAppear { focused = true }
        .onChange(of: model.commandBarOpenCount) {
            // The view is built once and reused: each open starts fresh.
            showPresets = false
            explainVoice = false
            focused = true
        }
        .onExitCommand(perform: onClose)
    }

    /// The transcript replaces the field while the user is speaking.
    private var liveDraft: Bool { voice.isListening && voice.isSpeaking && !voice.draft.isEmpty }

    /// The setup keeps any task from running (its address, a missing key, grade F without
    /// "Run anyway"), not just an empty field: Run looks blocked.
    private var setupBlocksRun: Bool {
        model.serverProblem != nil || !model.missingKeys.isEmpty || !banner.mayRun(runAnyway: model.runAnyway)
    }

    /// Earlier tasks show under an empty field (not while the user talks).
    private var showsRecent: Bool {
        !voice.isListening && !model.recent.runs.isEmpty
            && model.commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// When voice cannot run the button looks dimmed but still answers a click (or ⌘L)
    /// with the reason, shown under the field: a disabled button would say nothing.
    private var micButton: some View {
        Button {
            if model.canUseVoice { model.toggleListening() } else { explainVoice = true }
        } label: {
            Image(systemName: voice.isListening ? "mic.fill" : "mic")
                .font(.title3)
                .foregroundStyle(voice.isListening ? Color.red : Color.secondary.opacity(model.canUseVoice ? 1 : 0.45))
                .frame(width: 22)
        }
        .buttonStyle(.borderless)
        .keyboardShortcut("l", modifiers: .command)
        .help(micHelp)
        .accessibilityLabel(voice.isListening ? "Stop listening" : "Talk")
        .accessibilityHint(VoiceNotice.caption(model.voiceAvailability) ?? "")
    }

    private var micHelp: String {
        if let reason = model.voiceUnavailableReason { return "Voice: \(reason)" }
        return voice.isListening ? "Stop listening (⌘L)" : "Talk instead of typing (⌘L)"
    }

    /// Voice status under the field: why voice is off (after a click on the mic),
    /// downloading, or listening.
    private var voiceLine: (text: String, symbol: String)? {
        if explainVoice, !model.canUseVoice, let reason = VoiceNotice.caption(model.voiceAvailability) {
            return (reason, "mic.slash")
        }
        if let e = voice.error { return (e, "waveform") }
        if case .preparing = voice.availability, let s = voice.availability?.summary { return (s, "waveform") }
        if voice.isListening, model.waitsForNextRequest {
            // The session takes what is said as its next request when the utterance ends.
            return ("Listening. What you say next runs when you stop talking.", "waveform")
        }
        if voice.isListening {
            return (model.settings.voice.runWhenUserStopsTalking ? "Listening. The task runs when you stop talking." : "Listening. Press Run when you are done.",
                    "waveform")
        }
        return nil
    }

    private func run() {
        let task = model.commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.canRun(task) else { return }
        onRun(task)
    }
}

/// The setup chip's popover: the presets in their own scroll area (any number fits),
/// a legend for the grades, and a way to Settings pinned below them.
struct PresetMenu: View {
    let model: AppModel
    var onPick: () -> Void
    var onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.presetOptions.filter(\.runnable)) { p in
                        Button {
                            model.update { $0.selectPreset(p.id) }
                            onPick()
                        } label: {
                            HStack {
                                Image(systemName: "checkmark").opacity(p.id == model.selectedPresetID ? 1 : 0)
                                Text(p.name)
                                    .lineLimit(1) // a name stays on one line
                                Spacer(minLength: 16)
                                GradeBadge(grade: p.chipGrade, caption: true)
                                    .frame(width: 84, alignment: .leading) // chips line up
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            .visibleScroller() // a long list shows that it scrolls
            Divider().padding(.vertical, 4)
            Text(GradeBadge.legend)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
            Divider().padding(.vertical, 4)
            Button("Change models in Settings…", action: onOpenSettings)
                .buttonStyle(.plain)
                .padding(.horizontal, 8).padding(.bottom, 4)
        }
        .padding(8)
        .frame(width: 320)
    }
}

/// One earlier task under the field: its outcome, the task, how long it took and when.
/// Clicking it puts the task back in the field.
private struct RecentRunRow: View {
    let run: RecentRun
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: run.symbol)
                    .foregroundStyle(tint)
                    .frame(width: 18)
                    .help(run.result.headline)
                    .accessibilityLabel(run.result.headline)
                Text(run.task)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .help("\(run.task)\n\(run.summary)") // the whole task when it is cut
                Spacer(minLength: 12)
                Text(run.detail())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(run.durationHelp)
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(hovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(run.task). \(run.summary). \(run.durationHelp)")
    }

    private var tint: Color {
        switch run.outcome {
        case .done: .success
        case .failed: .failure
        case .stopped: .secondary
        }
    }
}

/// Finalized words in full color, the volatile tail dimmer.
struct LiveTranscript: View {
    let draft: VoiceDraft

    var body: some View {
        Text(styled).accessibilityLabel(draft.text)
    }

    private var styled: AttributedString {
        let finalized = draft.finalized.trimmingCharacters(in: .whitespaces)
        let volatile = draft.volatile.trimmingCharacters(in: .whitespaces)
        var tail = AttributedString(finalized.isEmpty || volatile.isEmpty ? volatile : " " + volatile)
        tail.foregroundColor = .secondary
        return AttributedString(finalized) + tail
    }
}

/// A small orb that swells with the microphone level while listening.
struct VoiceOrb: View {
    let level: Double
    var speaking = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.18))
                .scaleEffect(0.55 + 0.45 * min(1, max(0, level)))
            Circle()
                .fill(speaking ? Color.accentColor : Color.accentColor.opacity(0.6))
                .frame(width: 10, height: 10)
        }
        .animation(.easeOut(duration: 0.12), value: level)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(speaking ? "Hearing you" : "Listening")
    }
}

private extension View {
    /// Run's look: the main blue button with Return, or the plain one while the setup
    /// blocks every run.
    @ViewBuilder
    func runButtonStyle(blocked: Bool) -> some View {
        if blocked { buttonStyle(.bordered) } else { buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: []) }
    }
}
