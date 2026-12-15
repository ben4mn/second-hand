import SecondHandRuntime
import SwiftUI

/// The pill shown near the top of the screen while the agent works: state, the
/// current command, elapsed time, Pause/Stop, and inline prompts (no modal dialogs).
struct HUDView: View {
    let model: AppModel
    @State private var answer = ""

    private var hud: HUDState { model.hud }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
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
            Image(systemName: hud.symbol)
                .font(.title3)
                .foregroundStyle(symbolColor)
                .symbolEffect(.pulse, isActive: hud.mode == .running || hud.mode == .preparing)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(hud.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(HUDState.formatElapsed(hud.elapsed(now: ctx.date)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if hud.isActive {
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
                Button { model.dismissHUD() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var subtitle: String {
        switch hud.mode {
        case .finished: hud.task
        default: hud.currentCommand ?? (hud.task.isEmpty ? "Starting…" : hud.task)
        }
    }

    private var symbolColor: Color {
        switch hud.mode {
        case .waiting, .paused: .orange
        case .finished(.done): .green
        case .finished(.stopped): .secondary
        case .finished: .red
        default: .accentColor
        }
    }

    private func confirmRow(_ reason: String) -> some View {
        HStack(spacing: 8) {
            Text(reason)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Deny") { model.confirm(false) }
                .keyboardShortcut(.cancelAction)
            Button("Allow") { model.confirm(true) }
                .buttonStyle(.borderedProminent)
        }
        .controlSize(.regular)
        .padding(8)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
