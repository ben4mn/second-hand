import Foundation
import Testing
@testable import SecondHandProtocol

let sonnet = ModelChoice(provider: .anthropic, modelID: "claude-sonnet-5-5")
let haiku = ModelChoice(provider: .anthropic, modelID: "claude-haiku-5-5")

@Test func unsetRolesFallBackToActor() {
    let s = ModelSetup(actor: sonnet, watcher: haiku)
    #expect(s.choice(for: .actor) == sonnet)
    #expect(s.choice(for: .watcher) == haiku)
    #expect(s.choice(for: .planner) == sonnet)
    #expect(s.choice(for: .safety) == sonnet)
    #expect(s.explicitChoice(for: .planner) == nil)
    #expect(s.distinctChoices == [sonnet, haiku])
}

@Test func sessionConfigCarriesRole() {
    let c = SessionConfig(systemPrompt: "", modelID: haiku.modelID, apiKey: APIKeyReference(keychainAccount: "apikey.anthropic"), role: .watcher)
    #expect(c.role == .watcher)
    #expect(c.apiKey.description == "keychain:apikey.anthropic")
}

@Test func bundledCatalogDecodesWithPresets() throws {
    let cat = try ModelCatalog.bundled()
    #expect(cat.models.count >= 5)
    for id in ["anthropic-fast", "gemini-live", "openai", "budget"] {
        let preset = try #require(cat.preset(id: id))
        for choice in preset.setup.distinctChoices {
            #expect(cat.model(choice) != nil, "\(id) uses \(choice), which must be in the catalog")
        }
    }
    let fast = try #require(cat.preset(id: "anthropic-fast")).setup
    #expect(fast.actor == sonnet)
    #expect(fast.planner?.modelID == "claude-opus-5-5")
    #expect(fast.watcher == haiku && fast.safety == haiku)
    #expect(cat.preset(id: "budget")?.warning?.contains("slow or inaccurate") == true)
    #expect(cat.models.filter { $0.provider != .openAICompatible }.allSatisfy { !$0.verified }, "cloud numbers stay unverified until the bench measures them; local entries are measured")
}

@Test func overrideMergesByKey() throws {
    let base = try ModelCatalog.bundled()
    let json = """
    {"version": 2,
     "models": [
       {"provider": "anthropic", "modelID": "claude-sonnet-5-5", "displayName": "Sonnet (measured)",
        "vision": true, "liveVideo": false, "liveAudio": false, "streaming": true, "firstTokenMs": 650,
        "grounding": "A", "recommendedRoles": ["actor"], "cost": "medium", "notes": "measured", "verified": true},
       {"provider": "openAICompatible", "modelID": "local-vl", "displayName": "Local VL",
        "vision": true, "liveVideo": false, "liveAudio": false, "streaming": true,
        "recommendedRoles": ["watcher"], "cost": "low", "notes": "", "verified": false}
     ],
     "presets": [
       {"id": "budget", "name": "Budget", "summary": "local", "setup": {"actor": {"provider": "openAICompatible", "modelID": "local-vl"}}}
     ]}
    """
    let override = try ModelCatalog.decode(Data(json.utf8))
    let merged = base.merging(override)
    #expect(merged.version == 2)
    #expect(merged.models.count == base.models.count + 1)
    #expect(merged.model(sonnet)?.verified == true)
    #expect(merged.model(sonnet)?.firstTokenMs == 650)
    #expect(merged.models.firstIndex { $0.choice == sonnet } == base.models.firstIndex { $0.choice == sonnet })
    #expect(merged.presets.count == base.presets.count)
    #expect(merged.preset(id: "budget")?.setup.actor.modelID == "local-vl")
    #expect(merged.model(ModelChoice(provider: .openAICompatible, modelID: "local-vl"))?.firstTokenMs == nil)

    // load(overrideURL:) reads the file; a missing file means bundled only.
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "model-catalog.json")
    try Data(json.utf8).write(to: file)
    #expect(try ModelCatalog.load(overrideURL: file) == merged)
    #expect(try ModelCatalog.load(overrideURL: dir.appending(path: "missing.json")) == base)
    try Data("{nope".utf8).write(to: file)
    #expect(throws: (any Error).self) { try ModelCatalog.load(overrideURL: file) }
}

// MARK: - Readiness

func testCatalog() -> ModelCatalog {
    ModelCatalog(models: [
        CatalogModel(provider: .anthropic, modelID: "fast-a", displayName: "Fast A", vision: true, firstTokenMs: 800, grounding: .A, verified: true),
        CatalogModel(provider: .anthropic, modelID: "mid-b", displayName: "Mid B", vision: true, firstTokenMs: 2000, grounding: .A, verified: true),
        CatalogModel(provider: .anthropic, modelID: "slow-c", displayName: "Slow C", vision: true, firstTokenMs: 4000, grounding: .A, verified: true),
        CatalogModel(provider: .anthropic, modelID: "blind", displayName: "Blind", vision: false, firstTokenMs: 300, grounding: .A, verified: true),
        CatalogModel(provider: .anthropic, modelID: "batch", displayName: "Batch", vision: true, streaming: false, firstTokenMs: 500, grounding: .A, verified: true),
        CatalogModel(provider: .anthropic, modelID: "unverified", displayName: "Unverified", vision: true, firstTokenMs: 500, grounding: .A),
        CatalogModel(provider: .anthropic, modelID: "nodata", displayName: "No data", vision: true),
    ], presets: [
        CatalogPreset(id: "slow", name: "Slow", summary: "", setup: ModelSetup(actor: m("slow-c"))),
        CatalogPreset(id: "good", name: "Good", summary: "", setup: ModelSetup(actor: m("fast-a")), taskResults: TaskResults(suite: "t", passed: 10, total: 10, date: "2026-12-14", firstCommandP50Ms: 700)),
    ])
}

func m(_ id: String) -> ModelChoice { ModelChoice(provider: .anthropic, modelID: id) }

func grade(_ setup: ModelSetup, measured: ReadinessCheckResult? = nil) -> SetupReadiness {
    SetupGrader.grade(setup, catalog: testCatalog(), measured: measured)
}

@Test func thresholdTable() {
    let t = ReadinessThresholds.standard
    #expect(t.grade(frameToFirstCommandMs: 1499, grounding: 0.90) == .A)
    #expect(t.grade(frameToFirstCommandMs: 1500, grounding: 0.95) == .B)
    #expect(t.grade(frameToFirstCommandMs: 1000, grounding: 0.89) == .B)
    #expect(t.grade(frameToFirstCommandMs: 2999, grounding: 0.75) == .B)
    #expect(t.grade(frameToFirstCommandMs: 3000, grounding: 0.99) == .C)
    #expect(t.grade(frameToFirstCommandMs: 500, grounding: 0.74) == .C)
}

@Test func catalogGrades() {
    let a = grade(ModelSetup(actor: m("fast-a")))
    #expect(a.grade == .A)
    #expect(a.warnings.isEmpty)
    #expect(a.basis == .catalog)
    #expect(a.recommendedPresetID == nil)

    #expect(grade(ModelSetup(actor: m("mid-b"))).grade == .B)

    let c = grade(ModelSetup(actor: m("slow-c")))
    #expect(c.grade == .C)
    #expect(c.recommendedPresetID == "good")

    let f = grade(ModelSetup(actor: m("blind")))
    #expect(f.grade == .F)
    #expect(f.warnings.first?.severity == .critical)
    #expect(f.warnings.first?.message.contains("cannot see") == true)
    #expect(f.recommendedPresetID == "good")

    let batch = grade(ModelSetup(actor: m("batch")))
    #expect(batch.grade == .B)
    #expect(batch.warnings.contains { $0.message.contains("does not stream") })

    let unknown = grade(ModelSetup(actor: m("mystery")))
    #expect(unknown.grade == .C)
    #expect(unknown.warnings.contains { $0.message.contains("untested") })

    let noData = grade(ModelSetup(actor: m("nodata")))
    #expect(noData.grade == .C)

    let unverified = grade(ModelSetup(actor: m("unverified")))
    #expect(unverified.grade == .C)
    #expect(unverified.untested)
    #expect(unverified.warnings.contains { $0.message.contains("untested") })
}

@Test func helperRolesAreChecked() {
    let blindWatcher = grade(ModelSetup(actor: m("fast-a"), watcher: m("blind")))
    #expect(blindWatcher.grade == .C)
    #expect(blindWatcher.warnings.first?.role == .watcher)
    // A blind safety classifier is fine: it reviews commands, not frames.
    #expect(grade(ModelSetup(actor: m("fast-a"), safety: m("blind"))).grade == .A)
    #expect(grade(ModelSetup(actor: m("fast-a"), safety: m("unknown-x"))).grade == .B)
}

@Test func measuredResultsOverrideEstimates() {
    let setup = ModelSetup(actor: m("slow-c"), watcher: m("fast-a")) // not a preset: no task results needed for A
    let fast = ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 700, frameToFirstCommandP50Ms: 1200, groundingHits: 19, groundingTargets: 20)
    let r = grade(setup, measured: fast)
    #expect(r.basis == .measured)
    #expect(r.grade == .A)

    let meh = ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 1500, frameToFirstCommandP50Ms: 2500, groundingHits: 16, groundingTargets: 20)
    #expect(grade(setup, measured: meh).grade == .B)

    let bad = ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 1500, frameToFirstCommandP50Ms: 2500, groundingHits: 10, groundingTargets: 20)
    let rb = grade(setup, measured: bad)
    #expect(rb.grade == .C)
    #expect(rb.warnings.first?.message.contains("50%") == true)
    #expect(rb.recommendedPresetID == "good")

    let failed = ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 0, frameToFirstCommandP50Ms: 0, groundingHits: 20, groundingTargets: 20, basicFailures: ["no parseable command"])
    #expect(grade(setup, measured: failed).grade == .F)

    let tooFew = ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: 100, frameToFirstCommandP50Ms: 100, groundingHits: 3, groundingTargets: 3)
    #expect(grade(setup, measured: tooFew).grade == .F)

    // Hard rules still apply to measured setups.
    let blind = ModelSetup(actor: m("blind"))
    let blindRun = ReadinessCheckResult(setup: blind, actorFirstTokenP50Ms: 100, frameToFirstCommandP50Ms: 100, groundingHits: 20, groundingTargets: 20)
    #expect(grade(blind, measured: blindRun).grade == .F)

    // A result for another setup is ignored.
    #expect(grade(ModelSetup(actor: m("fast-a")), measured: bad).basis == .catalog)
}

@Test func bannerRule() {
    #expect(!ReadinessGrade.A.needsBanner)
    #expect(!ReadinessGrade.B.needsBanner)
    #expect(ReadinessGrade.C.needsBanner)
    #expect(ReadinessGrade.F.needsBanner)
}

@Test func bundledPresetsGradeWell() throws {
    let cat = try ModelCatalog.bundled()
    // 20 of 20 real test tasks and measured first-command latency under 1.5 s: A.
    let fast = SetupGrader.grade(preset: try #require(cat.preset(id: "anthropic-fast")), catalog: cat)
    #expect(fast.grade == .A && !fast.untested)
    #expect(fast.recommendedPresetID == nil)
}
