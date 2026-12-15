import SwiftUI

struct PermissionsView: View {
    let model: PermissionsModel
    /// Inside another screen (onboarding): no title, no outer padding.
    var embedded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !embedded {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Second Hand needs a few permissions")
                        .font(.title2.bold())
                    Text("Status updates live. Some changes take effect after you quit and reopen the app.")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                ForEach(PermissionKind.allCases) { kind in
                    PermissionRow(kind: kind, state: model.state(kind), model: model)
                    if kind != PermissionKind.allCases.last { Divider() }
                }
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))

            Text("Screen frames go only to the model provider you choose, using your own API key. Speech is turned into text on this Mac; audio never leaves it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(embedded ? 0 : 24)
        .frame(width: embedded ? nil : 520)
    }
}

private struct PermissionRow: View {
    let kind: PermissionKind
    let state: PermissionState
    let model: PermissionsModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.title2)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.headline)
                Text(kind.detail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Label(state.label, systemImage: state == .granted ? "checkmark.circle.fill" : "xmark.circle")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(state == .granted ? .green : .secondary)
                .font(.subheadline)
            if state != .granted {
                Button("Grant") { model.request(kind) }
            }
            Button {
                model.openSettings(kind)
            } label: {
                Image(systemName: "gear")
            }
            .buttonStyle(.borderless)
            .help("Open System Settings")
        }
        .padding(12)
    }
}
