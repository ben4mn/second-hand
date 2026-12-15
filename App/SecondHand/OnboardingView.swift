import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

/// First launch: permissions, a preset, a key, and a short test run.
struct OnboardingView: View {
    let model: AppModel
    var onFinish: () -> Void
    var onTestRun: (String) -> Void
    @State private var step = 0
    @State private var key = ""

    static let testTask = "open TextEdit and type hello"
    private let titles = ["Permissions", "Pick a setup", "Add your key", "Try it"]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "hand.point.up.left.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Second Hand").font(.title2.bold())
                    Text("An assistant that uses your Mac with you. Your mouse and keyboard always win.")
                        .foregroundStyle(.secondary)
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

            Group {
                switch step {
                case 0: permissionsStep
                case 1: presetStep
                case 2: keyStep
                default: testStep
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)
            HStack {
                if step > 0 { Button("Back") { step -= 1 } }
                Spacer()
                Button("Skip setup") { finish() }.buttonStyle(.borderless)
                if step < titles.count - 1 {
                    Button("Continue") { step += 1 }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") { finish() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 580, height: 560)
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            PermissionsView(model: model.permissions, embedded: true)
            if !model.permissions.allGranted {
                Text("You can continue now and grant these later from the menu bar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var presetStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(SetupPicker.presets(model.catalog).filter(\.runnable)) { p in
                Button {
                    model.update { $0.selectPreset(p.id) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: p.id == model.settings.presetID ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(p.id == model.settings.presetID ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack { Text(p.name).font(.body.weight(.medium)); GradeBadge(grade: p.grade, untested: p.untested) }
                            Text(p.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(8)
                    .background(p.id == model.settings.presetID ? Color.accentColor.opacity(0.08) : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text("You can change models per role later in Settings.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var keyStep: some View {
        let needed = model.settings.providersNeedingKeys(catalog: model.catalog)
        if needed.isEmpty {
            Label("This setup runs on a local server and needs no key.", systemImage: "checkmark.circle")
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(needed) { p in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(p.displayName).font(.body.weight(.medium))
                            Spacer()
                            if model.storedKeys.contains(p) {
                                Label("Saved in Keychain", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.caption)
                            } else if let url = p.keyHelpURL {
                                Link("Get a key", destination: url).font(.caption)
                            }
                        }
                        HStack {
                            SecureField("Paste your \(p.displayName) key", text: $key)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { if model.saveKey(key, for: p) { key = "" } }
                            Button("Save") { if model.saveKey(key, for: p) { key = "" } }
                                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                }
                Text("Keys stay in your macOS Keychain.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var testStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Run a short test. Second Hand will open TextEdit and type “hello”. Move your mouse or press a key at any time to take over; press Esc twice to stop.")
                .fixedSize(horizontal: false, vertical: true)
            ReadinessBannerView(banner: model.banner, runAnyway: Binding(get: { model.runAnyway }, set: { model.runAnyway = $0 }))
            if let hint = model.runHint, model.banner.style == .none {
                Label(hint, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Button {
                model.update { $0.onboardingDone = true }
                onTestRun(Self.testTask)
            } label: {
                Label("Run the test", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!model.canRun(Self.testTask))
            Text("Afterwards, press \(model.settings.hotkey.display) anywhere to give Second Hand a task.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func finish() {
        model.update { $0.onboardingDone = true }
        onFinish()
    }
}
