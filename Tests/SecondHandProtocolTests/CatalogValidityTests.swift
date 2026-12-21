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

/// A run grades the bare setup. It used to miss the preset's test results: the suggested
/// setup showed as untested, and Local hid that it fails most tasks.
@Test func aPresetsSetupGradesLikeThePreset() throws {
    let cat = try ModelCatalog.bundled()
    for p in cat.presets { #expect(SetupGrader.grade(p.setup, catalog: cat) == SetupGrader.grade(preset: p, catalog: cat), "\(p.id)") }
    let fast = try #require(cat.preset(id: "anthropic-fast"))
    let r = SetupGrader.grade(fast.setup, catalog: cat)
    #expect(r.grade == .A && !r.untested)
    let local = try #require(cat.preset(id: "local"))
    #expect(SetupGrader.grade(local.setup, catalog: cat).warnings.contains { $0.message == "Passed 5 of 20 test tasks" })
}

@Test func weakPresetIsCappedAtCEvenWithVerifiedModelsAndAMeasurement() {
    let cat = testCatalog()
    let weak = CatalogPreset(id: "weak", name: "Weak", summary: "s", setup: ModelSetup(actor: m("fast-a")), weak: true,
                             taskResults: TaskResults(suite: "t", passed: 10, total: 10, date: "2026-12-14", firstCommandP50Ms: 800))
    #expect(SetupGrader.grade(preset: weak, catalog: cat).grade == .C)
    let good = ReadinessCheckResult(setup: weak.setup, actorFirstTokenP50Ms: 500, frameToFirstCommandP50Ms: 900, groundingHits: 19, groundingTargets: 20)
    #expect(SetupGrader.grade(preset: weak, catalog: cat, measured: good).grade == .C)
}

private func preset(_ actor: String, _ tasks: TaskResults?) -> CatalogPreset {
    CatalogPreset(id: "p", name: "P", summary: "s", setup: ModelSetup(actor: m(actor)), taskResults: tasks)
}
private func tasks(_ passed: Int, _ total: Int, ms: Int? = 900) -> TaskResults {
    TaskResults(suite: "proving-ground", passed: passed, total: total, date: "2026-12-14", firstCommandP50Ms: ms)
}

@Test func taskEvidenceDecidesTheGrade() {
    let cat = testCatalog()
    // >= 90% with measured latency under the A limit: A, even if the model's own numbers are unverified.
    #expect(SetupGrader.grade(preset: preset("unverified", tasks(20, 20)), catalog: cat).grade == .A)
    #expect(SetupGrader.grade(preset: preset("fast-a", tasks(9, 10)), catalog: cat).grade == .A)
    // 90%+ but latency unknown or too slow: B.
    #expect(SetupGrader.grade(preset: preset("unverified", tasks(10, 10, ms: nil)), catalog: cat).grade == .B)
    #expect(SetupGrader.grade(preset: preset("fast-a", tasks(10, 10, ms: 2000)), catalog: cat).grade == .B)
    // 75-90%: B. Below 75%: C with the plain reason.
    #expect(SetupGrader.grade(preset: preset("fast-a", tasks(8, 10)), catalog: cat).grade == .B)
    let failing = SetupGrader.grade(preset: preset("fast-a", tasks(0, 10)), catalog: cat)
    #expect(failing.grade == .C)
    #expect(failing.warnings.first?.message == "Passed 0 of 10 test tasks")
    #expect(SetupGrader.grade(preset: preset("fast-a", tasks(7, 10)), catalog: cat).grade == .C)
}

@Test func noTaskEvidenceCapsAtBOrC() {
    let cat = testCatalog()
    // Latency and grounding measured: B at most. Unmeasured: C and "untested".
    let measured = SetupGrader.grade(preset: preset("fast-a", nil), catalog: cat)
    #expect(measured.grade == .B && !measured.untested)
    let untested = SetupGrader.grade(preset: preset("unverified", nil), catalog: cat)
    #expect(untested.grade == .C && untested.untested)
}

@Test func readinessCheckLiftsUntestedToBAtMostAndCannotHideFailures() {
    let cat = testCatalog()
    let good = { (p: CatalogPreset) in
        ReadinessCheckResult(setup: p.setup, actorFirstTokenP50Ms: 500, frameToFirstCommandP50Ms: 900, groundingHits: 20, groundingTargets: 20)
    }
    let none = preset("unverified", nil)
    #expect(SetupGrader.grade(preset: none, catalog: cat, measured: good(none)).grade == .B)
    let failing = preset("fast-a", tasks(0, 10))
    let r = SetupGrader.grade(preset: failing, catalog: cat, measured: good(failing))
    #expect(r.grade == .C && r.basis == .measured)
    let passing = preset("fast-a", tasks(10, 10))
    #expect(SetupGrader.grade(preset: passing, catalog: cat, measured: good(passing)).grade == .A)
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

@Test func bundledPresetGrades() throws {
    let cat = try ModelCatalog.bundled()
    func g(_ id: String) throws -> SetupReadiness { SetupGrader.grade(preset: try #require(cat.preset(id: id)), catalog: cat) }
    #expect(try g("anthropic-fast").grade == .A)
    // Local: fast and accurate on the synthetic set, but only 5 of 20 real tasks passed.
    let local = try g("local")
    #expect(local.grade == .C)
    #expect(local.warnings.contains { $0.message == "Passed 5 of 20 test tasks" })
    #expect(try #require(cat.preset(id: "local")).warning?.contains("Experimental") == true)
    // No task evidence yet: measured numbers cap at B, unmeasured cloud presets are C and untested.
    #expect(try g("local-budget").grade == .C)
    for id in ["openai", "gemini-live", "budget", "anthropic-instant"] {
        let r = try g(id)
        #expect(r.grade >= .C && r.untested, "\(id)")
    }
    // Nothing claims A without real-task evidence of at least 90%.
    for p in cat.presets {
        let rate = p.taskResults.map { Double($0.passed) / Double(max($0.total, 1)) }
        if (rate ?? 0) < 0.9 { #expect(SetupGrader.grade(preset: p, catalog: cat).grade >= .B, "\(p.id) shows A without task evidence") }
    }
}

/// A fast preset with no planner. Not tried on whole tasks yet, so it is graded like any
/// other preset without task results.
@Test func anthropicInstantIsHaikuWithoutAPlannerAndUntested() throws {
    let cat = try ModelCatalog.bundled()
    let p = try #require(cat.preset(id: "anthropic-instant"))
    #expect(p.name == "Anthropic Instant")
    let haiku = ModelChoice(provider: .anthropic, modelID: "claude-haiku-5-5")
    #expect(p.setup.actor == haiku && p.setup.watcher == haiku && p.setup.safety == haiku)
    #expect(p.setup.planner == nil)
    #expect(p.taskResults == nil, "no invented test results")
    let r = SetupGrader.grade(preset: p, catalog: cat)
    #expect(r.grade == .C && r.untested)
}

@Test func localSyntheticBenchmarkBacksTheLocalNumbers() throws {
    let cat = try ModelCatalog.bundled()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "docs/benchmarks/local-models-2026-12-14.json"))
    let bench = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    for id in ["local", "local-budget"] {
        let actor = try #require(cat.preset(id: id)).setup.actor
        let entry = try #require(bench[actor.modelID] as? [String: Any], "\(actor.modelID) missing from the benchmark")
        let run = try #require(entry["actor_1280"] as? [String: Any])
        let latency = try #require((run["latency"] as? [String: Any])?["first_line_p50"] as? Double)
        let acc = try #require((run["acc_by_convention"] as? [String: Double])?.values.max())
        let t = ReadinessThresholds.standard
        // The catalog numbers are real (speed and synthetic grounding)...
        #expect(t.grade(frameToFirstCommandMs: latency * 1000 + SetupGrader.catalogOverheadMs, grounding: acc) == .A, "\(id)")
        #expect(cat.model(actor)?.verified == true)
        // ...but the synthetic set alone never earns the preset an A.
        #expect(SetupGrader.grade(preset: try #require(cat.preset(id: id)), catalog: cat).grade >= .B, "\(id)")
    }
}
