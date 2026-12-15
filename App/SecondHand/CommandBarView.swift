import SecondHandRuntime
import SwiftUI

/// The floating command bar opened with the global hotkey.
struct CommandBarView: View {
    @Bindable var model: AppModel
    var onRun: (String) -> Void
    var onClose: () -> Void
    var onOpenSettings: () -> Void
    @State private var task: String
    @FocusState private var focused: Bool
    @State private var showPresets = false

    init(model: AppModel, initialTask: String = "", onRun: @escaping (String) -> Void, onClose: @escaping () -> Void,
         onOpenSettings: @escaping () -> Void) {
        self.model = model
        self.onRun = onRun
        self.onClose = onClose
        self.onOpenSettings = onOpenSettings
        _task = State(initialValue: initialTask)
    }

    private var banner: ReadinessBanner { model.banner }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "hand.point.up.left.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                TextField("What should I do?", text: $task)
                    .textFieldStyle(.plain)
                    .font(.title2)
                    .focused($focused)
                    .onSubmit(run)
                Button(action: run) {
                    Label("Run", systemImage: "play.fill")
                        .labelStyle(.titleAndIcon)
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canRun(task))
                .keyboardShortcut(.return, modifiers: [])
            }

            Divider().opacity(0.5)

            HStack(spacing: 8) {
                Button { showPresets.toggle() } label: {
                    SetupChip(name: model.setupName, grade: banner.grade, untested: banner.untested)
                }
                .buttonStyle(.plain)
                .help("Change the model setup")
                .popover(isPresented: $showPresets, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(SetupPicker.presets(model.catalog).filter(\.runnable)) { p in
                            Button {
                                model.update { $0.selectPreset(p.id) }
                                showPresets = false
                            } label: {
                                HStack {
                                    Image(systemName: "checkmark").opacity(p.id == model.settings.presetID ? 1 : 0)
                                    Text(p.name)
                                    Spacer(minLength: 16)
                                    GradeBadge(grade: p.grade, untested: p.untested)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        Divider().padding(.vertical, 4)
                        Button("Setup Settings…") {
                            showPresets = false
                            onOpenSettings()
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8).padding(.bottom, 4)
                    }
                    .padding(8)
                    .frame(width: 240)
                }

                if let hint = model.runHint {
                    Label(hint, systemImage: banner.style == .blocked || !model.missingKeys.isEmpty ? "xmark.octagon" : "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(banner.style == .blocked || !model.missingKeys.isEmpty ? Color.red : Color.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if banner.allowsRunAnyway {
                    Toggle("Run anyway", isOn: $model.runAnyway)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                }
                Text("esc to close")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Button(action: onOpenSettings) { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Settings")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 660)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .onAppear { focused = true }
        .onExitCommand(perform: onClose)
    }

    private func run() {
        guard model.canRun(task) else { return }
        onRun(task.trimmingCharacters(in: .whitespacesAndNewlines))
        task = ""
    }
}
