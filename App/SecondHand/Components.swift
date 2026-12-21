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
        .help(GradeBadge.legend)
    }

    /// What the grades mean, for the tooltip and the legend line.
    static let legend = "A: ready. B: ready, a little slower. C: may be slow or miss clicks. F: cannot drive the screen. Untested: its speed and click accuracy have not been measured yet."
}

/// A notice that stays readable: the words in the primary text colour, the meaning in
/// the symbol and its colour.
struct NoticeLabel: View {
    let text: String
    let symbol: String
    let tint: Color
    var font: Font = .caption

    var body: some View {
        Label {
            Text(text).foregroundStyle(.primary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(font)
        .fixedSize(horizontal: false, vertical: true)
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

/// Yellow banner for grade C, red block for grade F (with "Run anyway"). The words use
/// the primary colour; the symbol and the border carry the colour.
struct ReadinessBannerView: View {
    let banner: ReadinessBanner
    var runAnyway: Binding<Bool>?
    var onUseRecommended: ((String) -> Void)?
    /// False where the headline already shows just above (the Settings Readiness row).
    var showsTitle = true

    var body: some View {
        if banner.style != .none {
            VStack(alignment: .leading, spacing: 6) {
                if showsTitle {
                    NoticeLabel(text: banner.title, symbol: banner.style == .blocked ? "xmark.octagon.fill" : "exclamationmark.triangle.fill",
                                tint: banner.style == .blocked ? .red : .orange, font: .callout.weight(.semibold))
                }
                ForEach(banner.messages.prefix(3), id: \.self) { m in
                    Text(m).font(.caption).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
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

/// The readiness check's state, one line: why it cannot run, running, the result, or the error.
struct CheckStatusLine: View {
    let model: AppModel

    var body: some View {
        switch model.check {
        case .idle:
            if let p = model.missingKeys.first {
                Text("Add the \(p.displayName) key to run the check.").font(.caption).foregroundStyle(.secondary)
            }
        case .running:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking: 10 test screens…").font(.caption).foregroundStyle(.secondary)
            }
        case .done(let grade, let summary):
            HStack(alignment: .firstTextBaseline) {
                GradeBadge(grade: grade)
                Text(summary).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        case .failed(let m):
            NoticeLabel(text: m, symbol: "xmark.octagon.fill", tint: .red)
        }
    }
}
