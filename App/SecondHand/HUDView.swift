import AppKit
import SecondHandAgent
import SecondHandRuntime
import SwiftUI

/// The pill shown near the top of the screen while the agent works: state, the
/// current command, elapsed time, Pause/Stop, inline prompts (no modal dialogs) and,
/// while voice is on, a listening orb with the live caption and a mic toggle. In a session
/// that stays open after a task it shows the result while the session waits for the next
/// request: "Listening" with the microphone on, with a mic toggle and Close.
struct HUDView: View {
    let model: AppModel

    private var hud: HUDState { model.hud }
    /// The HUD's voice state comes from the session's events; before the first one
    /// arrives, the command bar's.
    private var voice: VoiceCaption { hud.voice.isListening || !model.voice.isListening ? hud.voice : model.voice }
    /// While the session waits for the next request: what the pill says (nil otherwise).
    private var look: NextRequestLook? {
        hud.nextRequestLook(listening: model.isListening, endsIn: model.nextRequestEndsIn, hotkey: model.settings.hotkey,
                            hotkeyAvailable: model.hotkeyAvailable)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let say = hud.sayLine {
                sayRow(say)
            }
            if hud.isActive, voice.isListening, !voice.caption.isEmpty {
                captionRow
            }
            if let note = hud.resultNote {
                Text(note) // how far to trust the result, before the summary; not between requests
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = hud.result?.detail {
                Text(detail)
                    .font(.callout)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let look {
                // What the person says now, under the result it follows; then what to do.
                if voice.isListening, voice.isSpeaking, !voice.draft.isEmpty {
                    captionRow
                }
                hintRow(look)
            }
            if let result = hud.result, result.staysUntilClosed {
                // Their own row, so the header keeps room for the task. A key problem is
                // fixed in Settings, so that is the main button; Try again alone would fail again.
                HStack {
                    Spacer()
                    Button { model.copyResult() } label: { Label("Copy details", systemImage: "doc.on.doc") }
                        .help("Copy the message and the provider's own words")
                    if let place = result.fixInSettings, result.mainActionIsSettings {
                        Button { model.tryAgain() } label: { Label("Try again", systemImage: "arrow.clockwise") }
                            .help("Run the same task again")
                        Button { model.openSettings(place) } label: { Label("Open Settings", systemImage: "gearshape") }
                            .buttonStyle(.borderedProminent)
                            .help(place == .setup ? "Open Settings at the key command" : "Open Settings at the API keys")
                    } else if let place = result.fixInSettings {
                        // The fix is outside the app (sign in with the tool): Try again stays first.
                        Button { model.openSettings(place) } label: { Label("Open Settings", systemImage: "gearshape") }
                            .help("Open Settings at the key command")
                        Button { model.tryAgain() } label: { Label("Try again", systemImage: "arrow.clockwise") }
                            .buttonStyle(.borderedProminent)
                            .help("Run the same task again")
                    } else {
                        Button { model.tryAgain() } label: { Label("Try again", systemImage: "arrow.clockwise") }
                            .buttonStyle(.borderedProminent)
                            .help("Run the same task again")
                    }
                }
                .controlSize(.small)
            }
            switch hud.mode {
            case .waiting(.confirm(let reason)):
                // Its own view per prompt: a button press can only answer the prompt it was drawn for.
                confirmRow(reason, id: hud.answerablePromptID)
                    .id(hud.answerablePromptID)
            case .waiting(.question(let q)):
                QuestionRow(question: q, id: hud.answerablePromptID) { text, id in model.answer(text, id: id) }
                    .id(hud.answerablePromptID) // a new prompt id starts with an empty field, even for the same words
            case .paused(let p):
                pausedRow(p)
            default:
                EmptyView()
            }
            if let w = hud.warning, hud.isActive {
                NoticeLabel(text: w, symbol: "exclamationmark.triangle.fill", tint: .attention)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 520, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .animation(.snappy(duration: 0.2), value: hud.mode)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if voice.isListening, hud.isActive || (look != nil && model.isListening) {
                VoiceOrb(level: voice.level, speaking: voice.isSpeaking)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: hud.symbol)
                    .font(.title3)
                    .foregroundStyle(symbolColor) // steady: a pulse dimmed it below a readable contrast
                    .frame(width: 24)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(look?.title ?? hud.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if let look {
                    // The result's headline (listening) or the task: it wraps, never cut.
                    Text(look.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(look.subtitle)
                } else if hud.subtitleIsCommand {
                    Text(hud.subtitle) // what it is doing, in plain words
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    // The task: it wraps, so its meaning is never cut.
                    Text(hud.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(hud.subtitle)
                }
            }
            Spacer(minLength: 8)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(HUDState.formatElapsed(hud.elapsed(now: model.previewNow ?? ctx.date)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if look != nil {
                // Waiting for the next request: the microphone, and Close, which ends the session.
                if model.canUseVoice {
                    Button {
                        model.pillPressed(.toggleMicrophone)
                        model.toggleListening()
                    } label: {
                        Image(systemName: model.isListening ? "mic.fill" : "mic")
                    }
                    .tint(model.isListening ? .red : nil)
                    .help(model.isListening ? NextRequestCopy.stopListeningHelp : NextRequestCopy.listenHelp)
                    .accessibilityLabel(model.isListening ? "Stop listening" : "Listen")
                }
                Button { model.endConversation() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(NextRequestCopy.closeHelp)
                    .accessibilityLabel("Close")
            } else if hud.isActive {
                if model.canUseVoice {
                    Button {
                        model.pillPressed(.toggleMicrophone)
                        model.toggleListening()
                    } label: {
                        Image(systemName: model.isListening ? "mic.fill" : "mic.slash")
                    }
                    .tint(model.isListening ? .red : nil)
                    .help(model.isListening ? "Stop listening" : "Listen, so you can talk over the agent")
                    .accessibilityLabel(model.isListening ? "Stop listening" : "Listen")
                }
                if hud.mode == .running {
                    Button { model.pause() } label: { Image(systemName: "pause.fill") }
                        .help("Pause")
                        .accessibilityLabel("Pause")
                }
                Button(role: .destructive) { model.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent) // white on red: readable
                .tint(.red)
                .help("Stop (or press Esc twice)")
            } else {
                Button { model.dismissHUD() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close")
                    .accessibilityLabel("Close")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var symbolColor: Color {
        switch hud.mode {
        case .waiting, .paused: .attention
        case .finished:
            switch hud.result?.kind {
            case .done?: hud.result?.unchecked == true ? .primary : .success
            case .stopped?: .secondary
            default: .failure
            }
        default: .primary // the state symbols in the label colour: the accent was near 2:1 on the pill
        }
    }

    /// While the session waits for the next request: what to do, or the last seconds.
    private func hintRow(_ look: NextRequestLook) -> some View {
        Label {
            Text(look.hint)
                .font(look.endsSoon ? .callout.monospacedDigit().weight(.medium) : .callout)
                .foregroundStyle(look.endsSoon ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: look.endsSoon ? "timer" : model.isListening ? "waveform" : "keyboard")
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }

    /// What the agent last said to the user.
    private func sayRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "text.bubble")
                .foregroundStyle(.secondary)
            Text(text)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    /// What the user is saying (volatile words dimmer), or what they last said.
    private var captionRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "quote.bubble")
                .foregroundStyle(.secondary)
            if voice.isSpeaking {
                LiveTranscript(draft: voice.draft)
            } else {
                Text(voice.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .lineLimit(2)
        .truncationMode(.head)
    }

    private func confirmRow(_ reason: String, id: PromptID?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(reason)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { answerConfirmation(false, id: id) } label: { Label("Deny", systemImage: "xmark") }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .help("Deny (Esc)")
                Button { answerConfirmation(true, id: id) } label: { Label("Allow", systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help("Allow (Return)")
                    .disabled(!model.allowArmed || id == nil) // half a second after the prompt appears; never right after an answer
            }
            // What Deny really does (the run goes on), and Stop.
            Text(ConfirmCopy.denyCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .controlSize(.regular)
        .padding(8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Return (Allow) and Escape (Deny) work only while the pill has keyboard focus, which
    /// it takes only for the answer field (`becomesKeyOnlyIfNeeded`): a click on a button
    /// answers without taking it. The agent posts no input while it waits here, and an
    /// event it posted just before the prompt appeared is refused: it carries the agent's tag.
    private func answerConfirmation(_ approved: Bool, id: PromptID?) {
        guard SyntheticInput.mayAnswerPrompt(triggeredBy: NSApp.currentEvent?.cgEvent) else { return }
        model.confirm(approved, id: id)
    }

    private func pausedRow(_ p: PauseInfo) -> some View {
        HStack(spacing: 8) {
            // The headline says why it paused, and Stop is in the header: once each.
            switch p {
            case .userTookOver, .requested: Text("Resume when you're ready.")
            case .error(let m): Text(hud.pausedErrorText ?? m).fixedSize(horizontal: false, vertical: true)
            case .targetChanged(let m): Text(m).fixedSize(horizontal: false, vertical: true) // what to do, then Resume
            }
            Spacer()
            Button("Resume") { model.resume() }
                .buttonStyle(.borderedProminent)
        }
        .font(.callout)
        .padding(8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// A question and the answer field. Built once per prompt (`.id`), so text typed for
/// one question never goes to the next. Like Allow, Answer refuses an event the agent
/// posted, and sends the id of the question it was drawn for.
private struct QuestionRow: View {
    let question: String
    let id: PromptID?
    let send: (String, PromptID?) -> Void
    @State private var answer = ""

    private var empty: Bool { answer.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(question).font(.callout)
            HStack {
                TextField("Your answer", text: $answer)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Your answer")
                    .onSubmit(submit)
                Button("Answer", action: submit)
                    .buttonStyle(.bordered)
                    .disabled(empty || id == nil)
                    // The standard disabled look, with its outline kept so the button still shows.
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(empty || id == nil ? 0.55 : 0)))
            }
        }
        .padding(8)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func submit() {
        guard SyntheticInput.mayAnswerPrompt(triggeredBy: NSApp.currentEvent?.cgEvent) else { return }
        let a = answer.trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty else { return }
        send(a, id)
        answer = ""
    }
}
