import SecondHandRuntime
import SwiftUI

/// The permission list, the same in the Permissions window, the guide's step 1 and the
/// Settings tab: a one-line headline with a small three-part progress, one row per
/// permission (its name, one line, one thing on the right), a one-line footer and, when a
/// grant waits for it, one Restart button for every row.
struct PermissionsView: View {
    let center: PermissionCenter
    /// Inside another screen (onboarding, the Settings tab): no outer padding, a smaller
    /// headline, and Return stays with the screen's own main button.
    var embedded = false
    var onRestart: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PermissionHeader(center: center, embedded: embedded)
            PermissionCard(permissions: PermissionGroups.needed, center: center)
            // The microphone apart, tagged Optional: the headline is about the needed ones only.
            PermissionCard(permissions: PermissionGroups.optional, center: center)
            Text(PermissionCopy.footer)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if center.showsRestart {
                HStack {
                    Spacer()
                    Button(action: onRestart) {
                        Text(PermissionCopy.restartTitle).padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .help(PermissionCopy.restartHelp)
                    .modifier(DefaultActionUnless(embedded: embedded))
                }
            }
        }
        .padding(embedded ? 0 : 24)
        .frame(width: embedded ? nil : 580)
    }
}

/// Return presses Restart in the Permissions window; inside another screen its own main
/// button keeps Return.
private struct DefaultActionUnless: ViewModifier {
    let embedded: Bool
    func body(content: Content) -> some View {
        if embedded { content } else { content.keyboardShortcut(.defaultAction) }
    }
}

/// "2 permissions left", the three segments, and after an update why macOS asks again.
private struct PermissionHeader: View {
    let center: PermissionCenter
    let embedded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if PermissionHeading.isAllSet(center) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.success)
                        .accessibilityHidden(true)
                }
                Text(PermissionHeading.title(center))
            }
            .font(embedded ? .title3.weight(.semibold) : .title2.weight(.semibold))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            PermissionProgressBar(progress: center.progress)
            if center.showsUpdateCaption {
                Text(PermissionCopy.updateCaption)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One segment per needed permission: green when on, amber while it waits for a restart.
private struct PermissionProgressBar: View {
    let progress: PermissionProgress

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(progress.segments.enumerated()), id: \.offset) { _, segment in
                Capsule()
                    .fill(color(segment))
                    .frame(width: 32, height: 5)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PermissionProgress.label)
        .accessibilityValue(progress.accessibilityValue)
    }

    private func color(_ s: PermissionProgress.Segment) -> Color {
        switch s {
        case .on: .success
        case .restart: .attention
        case .off: Color.secondary.opacity(0.25)
        }
    }
}

private struct PermissionCard: View {
    let permissions: [AppPermission]
    let center: PermissionCenter

    var body: some View {
        VStack(spacing: 0) {
            ForEach(permissions) { p in
                PermissionRow(permission: p, center: center)
                if p != permissions.last { Divider().padding(.leading, 54) }
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
    }
}

/// The name and one line on the left; on the right exactly one of: Turn on, the spinner
/// with Waiting… (and Fix after a while), Restart needed, On.
private struct PermissionRow: View {
    let permission: AppPermission
    let center: PermissionCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The right-hand column has one width in every row, so the states line up.
    static let trailingWidth: CGFloat = 150

    var body: some View {
        let look = center.look(permission)
        HStack(spacing: 12) {
            Image(systemName: permission.symbol)
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(look.title).font(.headline)
                    if look.isOptional { OptionalTag() }
                }
                Text(look.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Read as one: "Screen Recording, on", then the line.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(look.accessibilityLabel)
            .accessibilityHint(look.detail)
            trailing(look)
                .fixedSize()
                .frame(minWidth: Self.trailingWidth, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 60)
    }

    @ViewBuilder
    private func trailing(_ look: PermissionRowLook) -> some View {
        switch look.trailing {
        case .turnOn:
            Button(PermissionRowLook.turnOnTitle) {
                Task { await center.grant(permission) }
            }
            .accessibilityLabel(look.turnOnLabel)
            .help(look.turnOnLabel)
        case .waiting:
            HStack(spacing: 8) {
                Group {
                    if reduceMotion, let symbol = look.symbol {
                        Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .accessibilityHidden(true)
                Text(look.statusText ?? "")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true) // the row says "waiting"
                if look.showsFix {
                    Button(PermissionRowLook.fixTitle) {
                        Task { await center.fix(permission) }
                    }
                    .controlSize(.small)
                    .disabled(!center.canFix) // never every app's entry
                    .help(PermissionRowLook.fixHelp)
                    .accessibilityLabel(PermissionRowLook.fixHelp)
                }
            }
        case .restartNeeded, .on:
            HStack(spacing: 6) {
                if let symbol = look.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 18))
                        .foregroundStyle(look.tone == .green ? Color.success : Color.attention)
                }
                Text(look.statusText ?? "")
            }
            .accessibilityHidden(true) // the row says the state
        }
    }
}

private struct OptionalTag: View {
    var body: some View {
        Text(PermissionCopy.optionalTag)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.14)))
    }
}
