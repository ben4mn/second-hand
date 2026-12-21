import SecondHandRuntime
import SwiftUI

/// The permissions and their flow: not granted, waiting for you (with steps), granted
/// but restart needed (with Restart), granted. Words use the primary or secondary text
/// colour; the symbol carries the colour.
struct PermissionsView: View {
    let center: PermissionCenter
    /// Inside another screen (onboarding, the Settings tab): no title, no outer padding.
    var embedded = false
    /// A grant began: the window remembers where to come back after a restart.
    var onGrantStarted: () -> Void = {}
    var onRestart: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !embedded {
                VStack(alignment: .leading, spacing: 4) {
                    Text(PermissionHeading.title(center)) // follows the state: one left, restart, done
                        .font(.title2.bold())
                    Text("Status updates while this window is open.")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                ForEach(AppPermission.allCases) { p in
                    PermissionRow(permission: p, center: center, onGrantStarted: onGrantStarted, onRestart: onRestart)
                    if p != AppPermission.allCases.last { Divider() }
                }
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))

            // Where there is no heading to say it. A restart is said by its row only.
            if embedded, let line = PermissionSummary.line(center) {
                Label {
                    Text(line).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(Color.success)
                }
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            }

            Text("Screen frames go only to the model provider you choose, using your own API key. Speech is turned into text on this Mac; audio never leaves it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(embedded ? 0 : 24)
        .frame(width: embedded ? nil : 580)
    }
}

private struct PermissionRow: View {
    let permission: AppPermission
    let center: PermissionCenter
    var onGrantStarted: () -> Void
    var onRestart: () -> Void

    var body: some View {
        let look = center.look(permission)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: permission.symbol)
                    .font(.title2)
                    .frame(width: 32)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(permission.title).font(.headline)
                    Text(permission.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                status(look)
                switch look.action {
                case .grant?:
                    Button("Grant") {
                        center.grant(permission)
                        onGrantStarted()
                    }
                    .fixedSize() // buttons never shrink
                case .restart?:
                    // One Restart button however many rows wait for it.
                    if PermissionSummary.restartRow(center) == permission {
                        Button("Restart", action: onRestart)
                            .buttonStyle(.borderedProminent)
                            .fixedSize()
                    }
                case nil:
                    EmptyView()
                }
                if look.showsProgress {
                    // Grant became a spinner: the way to System Settings stays plain to see.
                    Button("Open System Settings") { center.openSettings(permission) }
                        .help("Open \(permission.title) in System Settings")
                        .fixedSize()
                } else {
                    Button("Open Settings") { center.openSettings(permission) }
                        .buttonStyle(.link)
                        .help("Open \(permission.title) in System Settings")
                        .accessibilityLabel("Open \(permission.title) in System Settings")
                        .fixedSize()
                }
            }
            if !look.steps.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(look.steps, id: \.self) { Text($0) }
                }
                .font(.callout)
                .padding(.leading, 44)
            }
            if let help = look.help {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label {
                        Text(help).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: "questionmark.circle").foregroundStyle(Color.attention)
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Reset") {
                        let id = Bundle.main.bundleIdentifier ?? ""
                        Task { await center.reset(permission, bundleID: id) }
                    }
                    .help("Clears Second Hand's \(permission.title) entry (tccutil reset) and asks again")
                }
                .padding(.leading, 44)
            }
        }
        .padding(12)
    }

    private func status(_ look: PermissionRowLook) -> some View {
        HStack(spacing: 6) {
            if look.showsProgress {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: look.symbol).foregroundStyle(tint(look.tone))
            }
            Text(look.statusText)
                .foregroundStyle(look.tone == .neutral ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        // Room for "Not granted" on one line; the long restart line wraps.
        .frame(minWidth: 110, maxWidth: 190, alignment: .trailing)
        .accessibilityElement(children: .combine)
    }

    private func tint(_ tone: PermissionRowLook.Tone) -> Color {
        switch tone {
        case .neutral: .secondary
        case .amber: .attention
        case .green: .success
        }
    }
}
