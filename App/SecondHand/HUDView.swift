import AppKit
import SecondHandRuntime
import SwiftUI

/// The pill shown near the top of the screen while the agent works: state, the
/// current command, elapsed time, Pause/Stop, inline prompts (no modal dialogs) and,
/// while voice is on, a listening orb with the live caption and a mic toggle.
struct HUDView: View {
    let model: AppModel
    @State private var answer = ""

    private var hud: HUDState { model.hud }
    /// The HUD's voice state comes from the session's events; before the first one
    /// arrives, the command bar's.
    private var voice: VoiceCaption { hud.voice.isListening || !model.voice.isListening ? hud.voice : model.voice }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let say = hud.sayLine {
                sayRow(say)
            }
            if hud.isActive, voice.isListening, !voice.caption.isEmpty {
                captionRow
            }
            if let detail = hud.result?.detail {
                Text(detail)
                    .font(.callout)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            switch hud.mode {
            case .waiting(.confirm(let reason)):
                confirmRow(reason)
            case .waiting(.question(let q)):
                questionRow(q)
            case .paused(let p):
                pausedRow(p)
            default:
                EmptyView()
            }
            if let w = hud.warning, hud.isActive {
                Label(w, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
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
            if voice.isListening, hud.isActive {
                VoiceOrb(level: voice.level, speaking: voice.isSpeaking)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: hud.symbol)
                    .font(.title3)
                    .foregroundStyle(symbolColor)
                    .symbolEffect(.pulse, isActive: hud.mode == .running || hud.mode == .preparing)
                    .frame(width: 24)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(hud.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if hud.subtitleIsCommand {
                    Text(hud.subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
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
                Text(HUDState.formatElapsed(hud.elapsed(now: ctx.date)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if hud.isActive {
                if model.canUseVoice {
                    Button { model.toggleListening() } label: {
                        Image(systemName: model.isListening ? "mic.fill" : "mic.slash")
                    }
                    .tint(model.isListening ? .red : nil)
                    .help(model.isListening ? "Stop listening" : "Listen, so you can talk over the agent")
                }
                if hud.mode == .running {
                    Button { model.pause() } label: { Image(systemName: "pause.fill") }
                        .help("Pause")
                }
                Button(role: .destructive) { model.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .tint(.red)
                .help("Stop (or press Esc twice)")
            } else {
                if hud.result?.staysUntilClosed == true {
                    Button { model.copyResult() } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .help("Copy the full message")
                }
                Button { model.dismissHUD() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var symbolColor: Color {
        switch hud.mode {
        case .waiting, .paused: .orange
        case .finished:
            switch hud.result?.kind {
            case .done?: .green
            case .stopped?: .secondary
            default: .red
            }
        default: .accentColor
        }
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

    private func confirmRow(_ reason: String) -> some View {
        HStack(spacing: 8) {
            Text(reason)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Deny") { answerConfirmation(false) }
                .keyboardShortcut(.cancelAction)
            Button("Allow") { answerConfirmation(true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.allowArmed) // half a second after the prompt appears; never right after an answer
        }
        .controlSize(.regular)
        .padding(8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Return (Allow) and Escape (Deny) work only while the pill has keyboard focus, as a
    /// click on it gives. The agent posts no input while it waits here, and an event it
    /// posted just before the prompt appeared is refused: it carries the agent's tag.
    private func answerConfirmation(_ approved: Bool) {
        guard SyntheticInput.mayAnswerPrompt(triggeredBy: NSApp.currentEvent?.cgEvent) else { return }
        model.confirm(approved)
    }

    private func questionRow(_ q: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(q).font(.callout)
            HStack {
                TextField("Your answer", text: $answer)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendAnswer)
                Button("Answer", action: sendAnswer)
                    .buttonStyle(.borderedProminent)
                    .disabled(answer.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(8)
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func sendAnswer() {
        let a = answer.trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty else { return }
        model.answer(a)
        answer = ""
    }

    private func pausedRow(_ p: PauseInfo) -> some View {
        HStack(spacing: 8) {
            switch p {
            case .userTookOver: Text("You took over. Resume when you're done?")
            case .requested: Text("Paused. Resume?")
            case .error(let m): Text(m).lineLimit(2)
            }
            Spacer()
            Button("Stop") { model.stop() }
            Button("Resume") { model.resume() }
                .buttonStyle(.borderedProminent)
        }
        .font(.callout)
        .padding(8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
