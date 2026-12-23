import Foundation
import SecondHandCore

/// How ready a model setup is. A is best; F means it will not work.
public enum ReadinessGrade: String, Hashable, Sendable, Codable, Comparable, CaseIterable {
    case A, B, C, F

    /// `A < B < C < F`: lower is better.
    public static func < (l: ReadinessGrade, r: ReadinessGrade) -> Bool {
        allCases.firstIndex(of: l)! < allCases.firstIndex(of: r)!
    }

    /// C and F need a warning banner.
    public var needsBanner: Bool { self >= .C }
}

/// One reason a setup is not grade A.
public struct ReadinessWarning: Hashable, Sendable {
    public enum Severity: String, Hashable, Sendable { case info, warning, critical }
    public var severity: Severity
    /// The role this is about, if it is role-specific.
    public var role: ModelRole?
    /// Plain-language reason for the UI, e.g. "Actor model has no vision".
    public var message: String
    /// The grade this problem caps the setup at.
    public var caps: ReadinessGrade

    public init(_ severity: Severity, role: ModelRole? = nil, _ message: String, caps: ReadinessGrade) {
        self.severity = severity
        self.role = role
        self.message = message
        self.caps = caps
    }
}

/// Measured results of the readiness check (Phase 3/4 runs it).
public struct ReadinessCheckResult: Hashable, Sendable, Codable {
    public var setup: ModelSetup
    /// Actor time to first token, p50, ms.
    public var actorFirstTokenP50Ms: Double
    /// Frame captured → first command parsed, p50, ms. The headline latency.
    public var frameToFirstCommandP50Ms: Double
    /// Proving-ground clicks that landed on their target.
    public var groundingHits: Int
    /// Proving-ground targets tried.
    public var groundingTargets: Int
    /// Basic checks that failed (no image accepted, no streamed output, no parseable
    /// command, auth error...). Any entry means grade F.
    public var basicFailures: [String]
    public var measuredAt: Date
    /// The OpenAI-compatible server the actor ran on (`scheme://host:port`, as keys are
    /// bound), nil when the actor is on no such server. A check says nothing about another
    /// server. Older records have none.
    public var server: String?

    public init(setup: ModelSetup, actorFirstTokenP50Ms: Double, frameToFirstCommandP50Ms: Double,
                groundingHits: Int, groundingTargets: Int, basicFailures: [String] = [], measuredAt: Date = Date(),
                server: String? = nil) {
        self.server = server
        self.setup = setup
        self.actorFirstTokenP50Ms = actorFirstTokenP50Ms
        self.frameToFirstCommandP50Ms = frameToFirstCommandP50Ms
        self.groundingHits = groundingHits
        self.groundingTargets = groundingTargets
        self.basicFailures = basicFailures
        self.measuredAt = measuredAt
    }

    /// Hit rate 0...1 (0 when nothing was tried).
    public var groundingAccuracy: Double {
        groundingTargets > 0 ? Double(groundingHits) / Double(groundingTargets) : 0
    }
}

/// Grade limits. Latency is frame → first command, p50.
public struct ReadinessThresholds: Hashable, Sendable, Codable {
    public var gradeAMaxMs: Double
    public var gradeAMinGrounding: Double
    public var gradeBMaxMs: Double
    public var gradeBMinGrounding: Double
    /// Fewer proving-ground targets than this is not a valid check (grade F).
    public var minGroundingTargets: Int

    public init(gradeAMaxMs: Double = 1500, gradeAMinGrounding: Double = 0.90,
                gradeBMaxMs: Double = 3000, gradeBMinGrounding: Double = 0.75, minGroundingTargets: Int = 10) {
        self.gradeAMaxMs = gradeAMaxMs
        self.gradeAMinGrounding = gradeAMinGrounding
        self.gradeBMaxMs = gradeBMaxMs
        self.gradeBMinGrounding = gradeBMinGrounding
        self.minGroundingTargets = minGroundingTargets
    }

    public static let standard = ReadinessThresholds()

    /// Grade for a latency and grounding pair: A if both meet A, B if both meet B, else C.
    public func grade(frameToFirstCommandMs ms: Double, grounding: Double) -> ReadinessGrade {
        if ms < gradeAMaxMs, grounding >= gradeAMinGrounding { return .A }
        if ms < gradeBMaxMs, grounding >= gradeBMinGrounding { return .B }
        return .C
    }
}

/// A grade plus every reason behind it.
public struct SetupReadiness: Hashable, Sendable {
    public enum Basis: String, Hashable, Sendable { case catalog, measured }

    public var grade: ReadinessGrade
    /// Worst first.
    public var warnings: [ReadinessWarning]
    public var basis: Basis
    /// A better preset from the catalog, set when `grade.needsBanner`.
    public var recommendedPresetID: String?
    /// True while the actor's speed or accuracy has never been measured (catalog
    /// basis only). The UI shows "untested" next to the grade; such a setup is
    /// capped at C until a readiness check or bench run measures it.
    public var untested: Bool = false
}

/// Computes `SetupReadiness`. Rules are in docs/model-setups.md.
public enum SetupGrader {
    /// Assumed cost of capture + encode + upload on top of first-token latency when
    /// estimating frame → first command from catalog numbers.
    public static let catalogOverheadMs: Double = 300

    /// Grades a setup. One that is exactly a catalog preset's is graded as that preset, so
    /// a run uses the same test results (good or bad) as the picker.
    public static func grade(_ setup: ModelSetup, catalog: ModelCatalog, measured: ReadinessCheckResult? = nil,
                             thresholds: ReadinessThresholds = .standard) -> SetupReadiness {
        if let preset = catalog.presets.first(where: { $0.setup == setup }) {
            return grade(preset: preset, catalog: catalog, measured: measured, thresholds: thresholds)
        }
        return grade(setup, catalog: catalog, measured: measured, thresholds: thresholds, recommend: true, weakPreset: false)
    }

    /// Grades a catalog preset. Same as grading its setup, plus the preset's
    /// end-to-end `taskResults` and its `weak` flag (always capped at C).
    public static func grade(preset: CatalogPreset, catalog: ModelCatalog, measured: ReadinessCheckResult? = nil,
                             thresholds: ReadinessThresholds = .standard) -> SetupReadiness {
        grade(preset.setup, catalog: catalog, measured: measured, thresholds: thresholds, recommend: true,
              weakPreset: preset.weak == true, tasks: preset.taskResults, presetRules: true)
    }

    /// Pass rate at or above this, with measured latency, is the only way to grade A.
    public static let taskPassA = 0.90
    /// Pass rate below this caps the setup at C.
    public static let taskPassB = 0.75

    private static func grade(_ setup: ModelSetup, catalog: ModelCatalog, measured: ReadinessCheckResult?,
                              thresholds: ReadinessThresholds, recommend: Bool, weakPreset: Bool,
                              tasks: TaskResults? = nil, presetRules: Bool = false) -> SetupReadiness {
        var warnings = hardRuleWarnings(setup, catalog: catalog)
        if weakPreset {
            warnings.append(.init(.warning, role: .actor, "This preset is flagged as weak: it may be slow or inaccurate", caps: .C))
        }
        let taskRate: Double? = tasks.flatMap { $0.total > 0 ? Double($0.passed) / Double($0.total) : nil }
        if let t = tasks, let rate = taskRate {
            // Real-task evidence counts the same with or without a readiness check:
            // a check does not run tasks, so it cannot hide failing ones.
            let msg = "Passed \(t.passed) of \(t.total) test tasks"
            if rate < taskPassB { warnings.append(.init(.warning, role: .actor, msg, caps: .C)) }
            else if rate < taskPassA { warnings.append(.init(.info, role: .actor, msg, caps: .B)) }
        }

        if let m = measured, m.setup == setup {
            if !m.basicFailures.isEmpty {
                for f in m.basicFailures { warnings.append(.init(.critical, role: .actor, "Readiness check failed: \(f)", caps: .F)) }
            } else if m.groundingTargets < thresholds.minGroundingTargets {
                warnings.append(.init(.critical, role: .actor, "Readiness check incomplete: \(m.groundingTargets) of \(thresholds.minGroundingTargets) targets tried", caps: .F))
            } else {
                let g = thresholds.grade(frameToFirstCommandMs: m.frameToFirstCommandP50Ms, grounding: m.groundingAccuracy)
                if g != .A {
                    let pct = Int((m.groundingAccuracy * 100).rounded())
                    let secs = String(format: "%.1f", m.frameToFirstCommandP50Ms / 1000)
                    warnings.append(.init(g == .C ? .warning : .info, role: .actor,
                                          "Measured: first action after \(secs) s, \(pct)% of clicks on target", caps: g))
                }
            }
            // The check measures speed and clicks, not tasks: without passing task
            // results it lifts "untested" to B at most.
            if taskRate == nil, presetRules {
                warnings.append(.init(.info, role: .actor, "No end-to-end test results yet; a readiness check alone cannot reach A", caps: .B))
            }
            return finish(warnings, basis: .measured, catalog: catalog, setup: setup, thresholds: thresholds, recommend: recommend)
        }

        var untested = false
        let actor = catalog.model(setup.actor)
        if let rate = taskRate, let t = tasks {
            if rate >= taskPassA {
                // A needs measured first-command latency as well as the pass rate.
                let latency: Double? = t.firstCommandP50Ms.map(Double.init)
                    ?? (actor?.verified == true ? actor?.firstTokenMs.map { Double($0) + catalogOverheadMs } : nil)
                if let l = latency {
                    if l >= thresholds.gradeAMaxMs {
                        let secs = String(format: "%.1f", l / 1000)
                        warnings.append(.init(.info, role: .actor, "First action after \(secs) s on real tasks",
                                              caps: l < thresholds.gradeBMaxMs ? .B : .C))
                    }
                } else {
                    warnings.append(.init(.info, role: .actor, "First-command latency has not been measured", caps: .B))
                }
            }
        } else if let actor {
            // No task evidence: catalog numbers decide, never above B.
            if let ms = actor.firstTokenMs, let tier = actor.grounding {
                let est = thresholds.grade(frameToFirstCommandMs: Double(ms) + catalogOverheadMs, grounding: groundingEstimate(tier, thresholds))
                if est != .A {
                    warnings.append(.init(est == .C ? .warning : .info, role: .actor,
                                          "\(actor.displayName) is expected to be slow or imprecise for driving the screen", caps: est))
                }
            }
            if actor.verified {
                // Presets without task results never reach A; a bare setup has no place to keep them.
                if presetRules { warnings.append(.init(.info, role: .actor, "No end-to-end test results yet", caps: .B)) }
            } else {
                untested = true
                warnings.append(.init(.warning, role: .actor, "\(actor.displayName) is untested: its speed and click accuracy have not been measured; run the readiness check", caps: .C))
            }
        } else {
            untested = true // not in the catalog: hardRuleWarnings already capped it at C
        }
        return finish(warnings, basis: .catalog, catalog: catalog, setup: setup, thresholds: thresholds, recommend: recommend, untested: untested)
    }

    /// Rules that apply with or without measurements.
    static func hardRuleWarnings(_ setup: ModelSetup, catalog: ModelCatalog) -> [ReadinessWarning] {
        var w: [ReadinessWarning] = []
        for role in ModelRole.allCases {
            let choice = setup.choice(for: role)
            if role != .actor, setup.explicitChoice(for: role) == nil { continue } // fallback: judged as actor
            guard let m = catalog.model(choice) else {
                w.append(.init(.warning, role: role, "\(choice) is untested; run the readiness check", caps: role == .actor ? .C : .B))
                continue
            }
            if !m.vision {
                if role == .actor {
                    w.append(.init(.critical, role: role, "\(m.displayName) cannot see images, so it cannot act on the screen", caps: .F))
                } else if role == .watcher || role == .planner {
                    w.append(.init(.warning, role: role, "\(m.displayName) cannot see images; the \(role.rawValue) needs frames", caps: .C))
                }
            }
            if !m.streaming {
                w.append(.init(.warning, role: role, "\(m.displayName) does not stream output; actions wait for the whole reply", caps: .B))
            }
        }
        return w
    }

    static func groundingEstimate(_ tier: GroundingTier, _ t: ReadinessThresholds) -> Double {
        switch tier {
        case .A: t.gradeAMinGrounding
        case .B: t.gradeBMinGrounding
        case .C: 0
        }
    }

    private static func finish(_ warnings: [ReadinessWarning], basis: SetupReadiness.Basis, catalog: ModelCatalog,
                               setup: ModelSetup, thresholds: ReadinessThresholds, recommend: Bool,
                               untested: Bool = false) -> SetupReadiness {
        let sorted = warnings.sorted { $0.caps > $1.caps }
        let grade = sorted.map(\.caps).max() ?? .A
        var rec: String?
        if recommend, grade.needsBanner {
            rec = recommendedPreset(excluding: setup, catalog: catalog, thresholds: thresholds)
        }
        return SetupReadiness(grade: grade, warnings: sorted, basis: basis, recommendedPresetID: rec, untested: untested)
    }

    /// The first catalog preset (catalog order) with the best catalog grade, other than `setup`.
    public static func recommendedPreset(excluding setup: ModelSetup?, catalog: ModelCatalog,
                                         thresholds: ReadinessThresholds = .standard) -> String? {
        var best: (ReadinessGrade, String)?
        for p in catalog.presets where p.setup != setup {
            let g = grade(p.setup, catalog: catalog, measured: nil, thresholds: thresholds, recommend: false,
                          weakPreset: p.weak == true, tasks: p.taskResults, presetRules: true).grade
            if best == nil || g < best!.0 { best = (g, p.id) }
        }
        return best?.1
    }
}
