import Foundation
import Testing
@testable import SecondHandProtocol

private let placeholderWords = ["todo", "tbd", "placeholder", "example", "lorem", "xxx", "changeme", "foo", "dummy", "fake"]

@Test func catalogModelIDsAreUnique() throws {
    let cat = try ModelCatalog.bundled()
    let ids = cat.models.map { "\($0.provider.rawValue)/\($0.modelID)" }
    #expect(Set(ids).count == ids.count, "duplicate model entries: \(ids)")
    let presets = cat.presets.map(\.id)
    #expect(Set(presets).count == presets.count, "duplicate preset ids")
}

@Test func everyPresetRoleReferencesACatalogModel() throws {
    let cat = try ModelCatalog.bundled()
    for p in cat.presets {
        for role in ModelRole.allCases {
            guard let choice = p.setup.explicitChoice(for: role) else { continue }
            #expect(cat.model(choice) != nil, "preset \(p.id) role \(role.rawValue) uses \(choice), not in the catalog")
        }
    }
}

@Test func catalogHasNoPlaceholderNames() throws {
    let cat = try ModelCatalog.bundled()
    for m in cat.models {
        for field in [m.modelID, m.displayName] {
            let lower = field.lowercased()
            #expect(!field.trimmingCharacters(in: .whitespaces).isEmpty, "empty name on \(m.modelID)")
            for w in placeholderWords { #expect(!lower.contains(w), "\(field) looks like a placeholder (\(w))") }
        }
        #expect(!m.notes.isEmpty)
    }
    for p in cat.presets {
        #expect(!p.name.isEmpty && !p.summary.isEmpty)
        for w in placeholderWords { #expect(!(p.name + p.summary).lowercased().contains(w)) }
    }
}

@Test func cloudModelsStayUnverifiedUntilMeasured() throws {
    let cat = try ModelCatalog.bundled()
    #expect(cat.models.filter { $0.provider != .openAICompatible }.allSatisfy { !$0.verified })
    #expect(cat.models.filter { $0.provider == .openAICompatible }.allSatisfy { $0.verified })
}

// MARK: - Grading rule

@Test func untestedActorIsCappedAtCAndFlagged() {
    let r = SetupGrader.grade(ModelSetup(actor: m("unverified")), catalog: testCatalog())
    #expect(r.grade == .C)
    #expect(r.untested)
    #expect(r.basis == .catalog)
    #expect(r.warnings.contains { $0.message.contains("untested") })
    // Verified numbers are not flagged.
    let ok = SetupGrader.grade(ModelSetup(actor: m("fast-a")), catalog: testCatalog())
    #expect(ok.grade == .A && !ok.untested)
}

@Test func weakPresetIsCappedAtCEvenWithVerifiedModels() {
    let cat = testCatalog()
    let weak = CatalogPreset(id: "weak", name: "Weak", summary: "s", setup: ModelSetup(actor: m("fast-a")), weak: true)
    let r = SetupGrader.grade(preset: weak, catalog: cat)
    #expect(r.grade == .C)
    #expect(!r.untested)
    // A measurement replaces the estimate and lifts the cap.
    let good = ReadinessCheckResult(setup: weak.setup, actorFirstTokenP50Ms: 500, frameToFirstCommandP50Ms: 900, groundingHits: 19, groundingTargets: 20)
    #expect(SetupGrader.grade(preset: weak, catalog: cat, measured: good).grade == .A)
}

@Test func untestedPresetNeverRecommendedAboveMeasuredOne() {
    var cat = testCatalog()
    cat.presets.append(CatalogPreset(id: "u", name: "U", summary: "s", setup: ModelSetup(actor: m("unverified"))))
    #expect(SetupGrader.recommendedPreset(excluding: ModelSetup(actor: m("slow-c")), catalog: cat) == "good")
}

@Test func bundledBudgetPresetIsNotAboveCUntilMeasured() throws {
    let cat = try ModelCatalog.bundled()
    let budget = try #require(cat.preset(id: "budget"))
    #expect(budget.warning != nil && budget.weak == true)
    let r = SetupGrader.grade(preset: budget, catalog: cat)
    #expect(r.grade >= .C)
    #expect(r.untested)
}

@Test func everyUnmeasuredBundledPresetIsCappedAtC() throws {
    let cat = try ModelCatalog.bundled()
    for p in cat.presets {
        guard let actor = cat.model(p.setup.actor) else { continue }
        let r = SetupGrader.grade(preset: p, catalog: cat)
        if !actor.verified { #expect(r.grade >= .C, "\(p.id) must not exceed C while its actor is unmeasured") }
    }
}

@Test func localPresetsAreGradeABackedByBenchmark() throws {
    let cat = try ModelCatalog.bundled()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "docs/benchmarks/local-models-2026-12-14.json"))
    let bench = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    for id in ["local", "local-budget"] {
        let p = try #require(cat.preset(id: id))
        let actor = p.setup.actor
        let entry = try #require(bench[actor.modelID] as? [String: Any], "\(actor.modelID) missing from the benchmark")
        let run = try #require(entry["actor_1280"] as? [String: Any])
        let latency = try #require((run["latency"] as? [String: Any])?["first_line_p50"] as? Double)
        let acc = try #require((run["acc_by_convention"] as? [String: Double])?.values.max())
        let t = ReadinessThresholds.standard
        #expect(t.grade(frameToFirstCommandMs: latency * 1000 + SetupGrader.catalogOverheadMs, grounding: acc) == .A, "\(id) is not A by the measured numbers")
        #expect(cat.model(actor)?.verified == true)
        #expect(SetupGrader.grade(preset: p, catalog: cat).grade == .A, "\(id)")
    }
}
