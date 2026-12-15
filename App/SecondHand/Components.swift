import SecondHandProtocol
import SecondHandRuntime
import SwiftUI

extension ReadinessGrade {
    var tint: Color {
        switch self {
        case .A: .green
        case .B: .teal
        case .C: .yellow
        case .F: .red
        }
    }
}

/// A small letter badge for a readiness grade.
struct GradeBadge: View {
    let grade: ReadinessGrade
    var untested = false

    var body: some View {
        HStack(spacing: 4) {
            Text(grade.rawValue)
                .font(.caption.weight(.bold).monospaced())
                .foregroundStyle(grade == .C ? Color.black.opacity(0.75) : .white)
                .frame(width: 18, height: 18)
                .background(grade.tint.gradient, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            if untested {
                Text("untested").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(untested ? "Grade \(grade.rawValue), untested" : "Grade \(grade.rawValue)")
    }
}

/// "Anthropic Fast  [A]" capsule.
struct SetupChip: View {
    let name: String
    let grade: ReadinessGrade
    var untested = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "cpu")
                .foregroundStyle(.secondary)
            Text(name)
                .lineLimit(1)
            GradeBadge(grade: grade, untested: untested)
        }
        .font(.callout)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }
}

/// Yellow banner for grade C, red block for grade F (with "Run anyway").
struct ReadinessBannerView: View {
    let banner: ReadinessBanner
    var runAnyway: Binding<Bool>?
    var onUseRecommended: ((String) -> Void)?

    var body: some View {
        if banner.style != .none {
            VStack(alignment: .leading, spacing: 6) {
                Label(banner.title, systemImage: banner.style == .blocked ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(banner.style == .blocked ? Color.red : Color.orange)
                ForEach(banner.messages.prefix(3), id: \.self) { m in
                    Text(m).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if let rec = banner.recommendation, let use = onUseRecommended {
                        Button("Switch to \(rec.name)") { use(rec.id) }
                            .controlSize(.small)
                    }
                    Spacer()
                    if banner.allowsRunAnyway, let runAnyway {
                        Toggle("Run anyway", isOn: runAnyway)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((banner.style == .blocked ? Color.red : Color.yellow).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder((banner.style == .blocked ? Color.red : Color.yellow).opacity(0.45)))
        }
    }
}
