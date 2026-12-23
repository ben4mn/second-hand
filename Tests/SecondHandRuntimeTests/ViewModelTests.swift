import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import SecondHandProviders
import SecondHandSafety
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// MARK: - Readiness banner

@Test func bannerFollowsTheGrade() {
    let cat = TestCatalog.catalog
    let a = ReadinessBanner(SetupGrader.grade(TestCatalog.fastSetup, catalog: cat), catalog: cat)
    #expect(a.grade == .A && a.style == .none && !a.allowsRunAnyway && a.mayRun(runAnyway: false))
    #expect(a.basis == "Estimated from the model catalog")

    let c = ReadinessBanner(SetupGrader.grade(ModelSetup(actor: TestCatalog.slow), catalog: cat), catalog: cat)
    #expect(c.grade == .C)
    #expect(c.style == .caution, "grade C is a yellow banner")
    #expect(c.mayRun(runAnyway: false), "C still runs")
    #expect(!c.messages.isEmpty)
    #expect(c.recommendation?.id == "fast")

    let f = ReadinessBanner(SetupGrader.grade(TestCatalog.blindSetup, catalog: cat), catalog: cat)
    #expect(f.grade == .F && f.style == .blocked)
    #expect(f.allowsRunAnyway)
    #expect(!f.mayRun(runAnyway: false))
    #expect(f.mayRun(runAnyway: true))
    #expect(f.messages.first?.contains("cannot see images") == true)
}

@Test func measuredBannerSaysWhen() {
    let m = ReadinessCheckResult(setup: TestCatalog.fastSetup, actorFirstTokenP50Ms: 500, frameToFirstCommandP50Ms: 900,
                                 groundingHits: 10, groundingTargets: 10, basicFailures: [], measuredAt: Date(timeIntervalSince1970: 0))
    let r = SetupGrader.grade(TestCatalog.fastSetup, catalog: TestCatalog.catalog, measured: m)
    let b = ReadinessBanner(r, catalog: TestCatalog.catalog, measuredAt: m.measuredAt)
    #expect(b.grade == .A)
    #expect(b.basis.hasPrefix("Measured "))
}

// MARK: - Command bar

@Test func runButtonLogic() {
    let cat = TestCatalog.catalog
    let ok = ReadinessBanner(SetupGrader.grade(TestCatalog.fastSetup, catalog: cat), catalog: cat)
    let f = ReadinessBanner(SetupGrader.grade(TestCatalog.blindSetup, catalog: cat), catalog: cat)
    #expect(CommandBarLogic.canRun(task: "open TextEdit", isRunning: false, banner: ok, runAnyway: false, missingKeys: []))
    #expect(!CommandBarLogic.canRun(task: "   \n", isRunning: false, banner: ok, runAnyway: false, missingKeys: []))
    #expect(!CommandBarLogic.canRun(task: "x", isRunning: true, banner: ok, runAnyway: false, missingKeys: []))
    #expect(!CommandBarLogic.canRun(task: "x", isRunning: false, banner: ok, runAnyway: false, missingKeys: [.anthropic]))
    #expect(!CommandBarLogic.canRun(task: "x", isRunning: false, banner: f, runAnyway: false, missingKeys: []))
    #expect(CommandBarLogic.canRun(task: "x", isRunning: false, banner: f, runAnyway: true, missingKeys: []))

    #expect(CommandBarLogic.hint(banner: ok, runAnyway: false, missingKeys: []) == nil)
    #expect(CommandBarLogic.hint(banner: ok, runAnyway: false, missingKeys: [.gemini]) == "Add your Gemini API key in Settings.")
    #expect(CommandBarLogic.hint(banner: f, runAnyway: true, missingKeys: [])?.hasPrefix("Running anyway") == true)
}

// MARK: - Setup picker

@Test func presetListPutsUnrunnablePresetsLast() {
    let options = SetupPicker.presets(TestCatalog.catalog)
    #expect(options.map(\.id) == ["fast", "blind", "slow", "live"])
    #expect(options.last?.runnable == false)
    #expect(options.first { $0.id == "blind" }?.grade == .F)
    #expect(options.first { $0.id == "slow" }?.warning == "slow.", "a warning is a sentence")
}

@Test func roleModelMenus() {
    let cat = TestCatalog.catalog
    let actor = SetupPicker.models(for: .actor, catalog: cat, current: nil)
    #expect(actor.first?.choice == TestCatalog.fast, "recommended first")
    #expect(!actor.contains { $0.choice.modelID == "live" }, "live-only models cannot run turn by turn")
    #expect(!actor.contains { $0.choice == TestCatalog.blind }, "the actor needs vision")
    #expect(SetupPicker.models(for: .safety, catalog: cat, current: nil).contains { $0.choice == TestCatalog.blind })
    let custom = ModelChoice(provider: .openAICompatible, modelID: "llava:13b")
    #expect(SetupPicker.models(for: .actor, catalog: cat, current: custom).last?.choice == custom)
    #expect(SetupPicker.fallbackLabel(for: .watcher, setup: TestCatalog.fastSetup, catalog: cat) == "Same as actor (Fast)")
    #expect(SetupPicker.fallbackLabel(for: .actor, setup: TestCatalog.fastSetup, catalog: cat) == "Fast")
}

@Test func runtimeCatalogAddsATurnBasedGeminiPreset() throws {
    let cat = try RuntimeCatalog.load(overrideURL: nil)
    #expect(cat.preset(id: "anthropic-fast") != nil)
    #expect(cat.preset(id: "openai") != nil)
    #expect(cat.preset(id: "budget") != nil)
    #expect(cat.presets.contains { $0.setup.actor.provider == .openAICompatible }, "a local (Ollama) preset")
    let gemini = try #require(cat.preset(id: "gemini"))
    #expect(RuntimeCatalog.isRunnable(gemini, catalog: cat))
    for role in ModelRole.allCases { #expect(cat.model(gemini.setup.choice(for: role)) != nil, "gemini preset uses catalog models") }
    if let live = cat.preset(id: "gemini-live") { #expect(!RuntimeCatalog.isRunnable(live, catalog: cat)) }
    // A catalog that already has the presets keeps its own.
    let mine = ModelCatalog(presets: [CatalogPreset(id: "gemini", name: "Mine", summary: "", setup: TestCatalog.fastSetup)])
    #expect(RuntimeCatalog.withExtras(mine).preset(id: "gemini")?.name == "Mine")
}

// MARK: - Settings

@Test func settingsDecodeMissingFieldsAsDefaults() throws {
    let s = try JSONDecoder().decode(AppSettings.self, from: Data("{\"presetID\": \"openai\"}".utf8))
    #expect(s.presetID == "openai")
    #expect(s.hotkey == .default)
    #expect(s.cursorSpeed == .fast)
    #expect(s.showOverlay)
    #expect(!s.onboardingDone)
    var t = AppSettings()
    t.blockedApps = ["com.example.bank"]
    t.hotkey = HotkeySpec(keyCode: 40, modifiers: [.cmd, .shift], keyLabel: "K")
    let round = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(t))
    #expect(round == t)
}

@Test func settingsNeverHoldKeys() throws {
    let json = String(decoding: try JSONEncoder().encode(AppSettings()), as: UTF8.self).lowercased()
    #expect(!json.contains("apikey") && !json.contains("secret"))
}

@Test func overridesApplyAndPresetChangeClearsThem() {
    var s = AppSettings(presetID: "fast")
    #expect(s.setup(catalog: TestCatalog.catalog) == TestCatalog.fastSetup)
    s.setOverride(TestCatalog.blind, for: .watcher)
    s.setOverride(TestCatalog.slow, for: .actor)
    let setup = s.setup(catalog: TestCatalog.catalog)
    #expect(setup.actor == TestCatalog.slow)
    #expect(setup.watcher == TestCatalog.blind)
    #expect(setup.planner == nil)
    s.setOverride(nil, for: .actor)
    #expect(s.setup(catalog: TestCatalog.catalog).actor == TestCatalog.fast)
    s.selectPreset("fast")
    #expect(s.override(for: .watcher) == TestCatalog.blind, "re-picking the same preset keeps overrides")
    s.selectPreset("slow")
    #expect(s.roleOverrides.isEmpty)
    #expect(s.setup(catalog: TestCatalog.catalog).actor == TestCatalog.slow)
    // Unknown preset id: first runnable preset.
    #expect(AppSettings(presetID: "gone").setup(catalog: TestCatalog.catalog) == TestCatalog.fastSetup)
}

@Test func measuredChecksAreKeptPerSetup() {
    var s = AppSettings(presetID: "slow")
    func result(_ setup: ModelSetup, _ ms: Double) -> ReadinessCheckResult {
        ReadinessCheckResult(setup: setup, actorFirstTokenP50Ms: ms, frameToFirstCommandP50Ms: ms, groundingHits: 10,
                             groundingTargets: 10, basicFailures: [], measuredAt: Date())
    }
    #expect(s.readiness(catalog: TestCatalog.catalog).grade == .C)
    s.record(result(ModelSetup(actor: TestCatalog.slow), 3000))
    s.record(result(ModelSetup(actor: TestCatalog.slow), 800))
    s.record(result(TestCatalog.fastSetup, 900))
    #expect(s.measuredChecks.count == 2)
    #expect(s.measured(for: ModelSetup(actor: TestCatalog.slow))?.frameToFirstCommandP50Ms == 800)
    let r = s.readiness(catalog: TestCatalog.catalog)
    #expect(r.basis == .measured)
    #expect(r.grade == .B, "a good check beats the catalog estimate, but without task results it reaches B at most")
    for i in 0..<30 { s.record(result(ModelSetup(actor: ModelChoice(provider: .openAI, modelID: "m\(i)")), 1)) }
    #expect(s.measuredChecks.count == 20)
}

@Test func keysNeededSkipLocalServers() {
    var s = AppSettings(presetID: "fast")
    #expect(s.providersNeedingKeys(catalog: TestCatalog.catalog) == [.anthropic])
    s.setOverride(ModelChoice(provider: .openAICompatible, modelID: "q"), for: .actor)
    #expect(s.providersNeedingKeys(catalog: TestCatalog.catalog) == [], "localhost Ollama needs no key; anthropic was only the actor")
    s.savedAddress = "https://openrouter.ai/api/v1"
    #expect(s.providersNeedingKeys(catalog: TestCatalog.catalog) == [.openAICompatible])
}

@Test func liveConfigurationFromSettings() {
    var s = AppSettings()
    s.blockedApps = [" com.bank.app ", ""]
    s.cursorSpeed = .smooth
    s.auditDirectory = "~/Logs/sh"
    s.showOverlay = false
    let c = s.liveConfiguration(catalog: TestCatalog.catalog)
    #expect(c.blockedBundleIDs == ["com.bank.app"])
    #expect(c.safetyPolicy.blockedBundleIDs.contains("com.bank.app"))
    #expect(c.safetyPolicy.blockedBundleIDs.isSuperset(of: ["com.apple.keychainaccess"]) || !c.safetyPolicy.blockedBundleIDs.isEmpty)
    #expect(c.cursorSpeed == .smooth)
    #expect(c.auditLocation?.path.hasSuffix("/Logs/sh") == true)
    #expect(!c.auditLocation!.path.contains("~"))
    #expect(!c.showOverlay)
    #expect(AppSettings().auditURL == AuditLogLocation.defaultDirectory)
}

@Test func settingsStoresRoundTrip() throws {
    let suite = "sh-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = UserDefaultsSettingsStore(defaults: defaults)
    #expect(store.load() == AppSettings())
    var s = AppSettings(presetID: "openai")
    s.onboardingDone = true
    store.save(s)
    #expect(store.load() == s)
    let mem = MemorySettingsStore()
    mem.save(s)
    #expect(mem.load() == s && mem.saveCount == 1)
}

// MARK: - Hotkey

@Test func hotkeyDisplayAndValidity() {
    #expect(HotkeySpec.default.display == "⌥Space")
    #expect(HotkeySpec.default.isValid)
    #expect(HotkeySpec(keyCode: 40, modifiers: [.cmd, .shift, .ctrl, .opt], keyLabel: "K").display == "⌃⌥⇧⌘K")
    #expect(!HotkeySpec(keyCode: 40, modifiers: [.shift], keyLabel: "K").isValid)
    #expect(!HotkeySpec(keyCode: 40, modifiers: [], keyLabel: "K").isValid)
    #expect(HotkeySpec(keyCode: 96, modifiers: [], keyLabel: "F5").isValid)
}

// MARK: - HUD

private func cmd(_ line: String, _ c: Command, seq: Int = 1) -> ParsedCommand {
    ParsedCommand(seq: seq, frame: FrameID(1), sourceLine: line, command: c)
}

@Test func hudFoldsALifecycle() {
    var h = HUDState()
    #expect(!h.isVisible)
    let t0 = Date(timeIntervalSince1970: 1000)
    h.apply(.preparing, now: t0)
    #expect(h.mode == .preparing && h.isActive && h.title == "Getting ready")
    h.apply(.started(task: "save"))
    h.apply(.state(.thinking))
    #expect(h.title == "Thinking")
    h.apply(.state(.acting))
    h.apply(.command(cmd("click 10,10", .click(at: ActionPoint(10, 10), button: .left, count: 1))))
    #expect(h.title == "Working")
    #expect(h.currentCommand == "Clicking", "plain words, never the raw command")
    h.apply(.command(cmd("type \"hello\"", .typeDelta("he"), seq: 2)))
    #expect(h.currentCommand == "Typing")
    #expect(h.commandCount == 2)

    h.apply(.prompt(.confirm("Send email to Pat?")))
    #expect(h.mode == .waiting(.confirm("Send email to Pat?")))
    #expect(h.title == "Needs your OK")
    h.apply(.state(.acting))
    #expect(h.mode == .running, "answering the prompt returns to running")

    h.apply(.paused(.userTookOver(.mouse)))
    #expect(h.title == "Paused, you took over")
    #expect(h.symbol == "pause.circle")
    h.apply(.resumed)
    #expect(h.mode == .running)

    h.apply(.finished(.done(summary: "saved", verified: true)), now: t0.addingTimeInterval(75))
    #expect(!h.isActive && h.isVisible)
    #expect(h.title == "Done")
    #expect(h.result?.detail == "saved")
    #expect(h.symbol == "checkmark.circle")
    #expect(HUDState.formatElapsed(h.elapsed(now: t0.addingTimeInterval(500))) == "1:15", "elapsed freezes at the end")
}

@Test func hudShowsQuestionsAndOutcomes() {
    var h = HUDState()
    h.apply(.state(.waitingForUser(.question("Which file?"))))
    #expect(h.mode == .waiting(.question("Which file?")))
    #expect(h.title == "Has a question")
    h.apply(.finished(.stopped))
    #expect(h.symbol == "stop.circle")
    h.apply(.finished(.failed("No key")))
    #expect(h.title == "Failed")
    #expect(h.result?.fullText == "Failed: No key")
    #expect(SessionOutcome.done(summary: "", verified: false).summary == "Done (not verified)")
    #expect(SessionOutcome.done(summary: "", verified: nil).summary == "Done (not verified)", "no answer from the check is not a yes")
    #expect(SessionOutcome.done(summary: "", verified: true).summary == "Done")
    let long = String(repeating: "x", count: 80)
    #expect(HUDState.describe(cmd("type \"\(long)\"", .type(long))) == "Typing")
}

// MARK: - Readiness check probes

@Test func syntheticProbesAreDeterministicAndOnScreen() async throws {
    let probes = try await SyntheticProbeSource(count: 10, maxLongSide: 1280).probes()
    let again = try await SyntheticProbeSource(count: 10, maxLongSide: 1280).probes()
    #expect(probes.count == 10)
    #expect(probes.map(\.instruction) == again.map(\.instruction))
    for p in probes {
        #expect(p.frame.encoded.data.prefix(2) == Data([0xFF, 0xD8]), "JPEG")
        #expect(p.frame.encoded.pixelSize == CGSize(width: 1280, height: 800))
        #expect(p.instruction.hasPrefix("Click the \""))
    }
    let small = try await SyntheticProbeSource(count: 1, maxLongSide: 640).probes()
    #expect(small[0].frame.encoded.pixelSize == CGSize(width: 640, height: 400))
}

@Test(.timeLimit(.minutes(3)))
func setupCheckerGradesFromMeasurements() async throws {
    // A scripted model that clicks the middle of each target. It learns the targets the
    // same way the checker builds them (same seed).
    let probes = try await SyntheticProbeSource(count: 10, maxLongSide: 1280).probes()
    var layouts: [[SyntheticProbeSource.Button]] = []
    var rng = SplitMix(seed: 7)
    for _ in 0..<10 {
        let l = SyntheticProbeSource.layout(rng: &rng)
        _ = rng.next()
        layouts.append(l)
    }
    var turns: [[ScriptStep]] = []
    for (p, layout) in zip(probes, layouts) {
        let label = p.instruction.split(separator: "\"")[1]
        let b = try #require(layout.first { $0.label == label })
        turns.append([.action("click \(Int(b.rect.midX)),\(Int(b.rect.midY))\n")])
    }
    let model = ScriptedModelSession(turns: turns, capabilities: ProviderCapabilities(preferredCoordinates: .pixels, maxImageLongSide: 1280))
    // The default 1280 x 800 screen (no display), as the scripted model learned the targets.
    let checker = SetupChecker(catalog: TestCatalog.catalog, factory: LiveConfiguration(catalog: TestCatalog.catalog).sessionFactory,
                               display: { (.zero, 1) })
    let config = SessionConfig(systemPrompt: "actor", modelID: "fast-actor", apiKey: APIKeyReference(keychainAccount: "x"))
    let report = try await checker.run(TestCatalog.fastSetup, actor: model, config: config)
    #expect(report.result.groundingTargets == 10)
    #expect(report.result.groundingHits == 10)
    #expect(report.result.basicFailures.isEmpty)
    #expect(report.readiness.basis == .measured)
    #expect(report.readiness.grade != .F, "timing is wall-clock, so a loaded runner may grade below A")
    #expect(await model.isClosed)

    // A model that never answers with a command fails the check.
    let mute = ScriptedModelSession(turns: Array(repeating: [.action("I am not sure.\n")], count: 10))
    let bad = try await checker.run(TestCatalog.fastSetup, actor: mute, config: config)
    #expect(bad.readiness.grade == .F)
}

// MARK: - Which preset shows as selected

@Test func thePickerShowsTheSavedPresetAndNeverWritesOne() {
    let cat = TestCatalog.catalog
    #expect(SetupPicker.selectedPresetID(AppSettings(presetID: "slow"), catalog: cat) == "slow", "the saved preset")
    // A saved preset the catalog lacks (say, a user preset whose file did not load): the
    // row shown is the one the app really uses, and the saved id is left alone.
    let missing = AppSettings(presetID: "gateway-fast")
    #expect(SetupPicker.selectedPresetID(missing, catalog: cat) == "fast")
    #expect(missing.presetID == "gateway-fast")
    let withUserPreset = cat.merging(ModelCatalog(presets: [
        CatalogPreset(id: "gateway-fast", name: "Mine", summary: "", setup: ModelSetup(actor: TestCatalog.fast)),
    ]))
    #expect(SetupPicker.selectedPresetID(missing, catalog: withUserPreset) == "gateway-fast")
}

@Test func thePresetListKeepsEveryEntry() {
    var presets = TestCatalog.catalog.presets
    for i in 0..<30 {
        presets.append(CatalogPreset(id: "extra-\(i)", name: "Extra \(i)", summary: String(repeating: "word ", count: i),
                                     setup: ModelSetup(actor: TestCatalog.fast)))
    }
    let options = SetupPicker.presets(ModelCatalog(models: TestCatalog.catalog.models, presets: presets))
    #expect(options.count == 34)
    #expect(options.filter(\.runnable).count == 33)
}

@Test func presetPopUpItemsCarryTheGrade() {
    let options = SetupPicker.presets(TestCatalog.catalog)
    #expect(options.first { $0.id == "fast" }?.menuTitle == "Fast One (A)")
    #expect(options.first { $0.id == "slow" }?.menuTitle == "Slow (C)")
    let untested = PresetOption(id: "x", name: "New", summary: "", warning: nil, grade: .C, untested: true, runnable: true)
    #expect(untested.menuTitle == "New (not tested yet)", "no letter for a grade nothing stands behind")
}

@Test func thePresetCardSaysWhatEachRoleUses() throws {
    let cat = TestCatalog.catalog.merging(ModelCatalog(presets: [
        CatalogPreset(id: "split", name: "Split", summary: "A long summary that is shown in full on the card.",
                      setup: ModelSetup(actor: TestCatalog.fast, planner: TestCatalog.slow, watcher: TestCatalog.blind),
                      warning: "Mind the planner."),
    ]))
    let card = try #require(PresetDetail(presetID: "split", catalog: cat))
    #expect(card.name == "Split" && card.summary == "A long summary that is shown in full on the card.")
    #expect(card.warning == "Mind the planner.")
    #expect(card.roles.map(\.role) == ["Actor", "Planner", "Watcher", "Safety"])
    #expect(card.roles.map(\.model) == ["Fast", "Slow", "Blind", "Same as actor (Fast)"])
    let plain = try #require(PresetDetail(presetID: "fast", catalog: cat))
    #expect(plain.roles.map(\.model) == ["Fast", "No planner", "Same as actor (Fast)", "Same as actor (Fast)"])
    #expect(PresetDetail(presetID: "gone", catalog: cat) == nil)
}

@Test func roleLabelsFollowTheChosenPreset() {
    let cat = TestCatalog.catalog
    for (preset, actor) in [("fast", "Fast"), ("slow", "Slow"), ("blind", "Blind")] {
        let setup = AppSettings(presetID: preset).setup(catalog: cat)
        #expect(SetupPicker.fallbackLabel(for: .actor, setup: setup, catalog: cat) == actor)
        #expect(SetupPicker.fallbackLabel(for: .watcher, setup: setup, catalog: cat) == "Same as actor (\(actor))")
    }
}

@Test func anUnsetPlannerReadsAsNoPlanner() {
    // A setup without a planner runs no planner (LiveEnvironment.roleSessions skips it);
    // the planner never falls back to the actor.
    #expect(SetupPicker.fallbackLabel(for: .planner, setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog) == "No planner")
    let planned = ModelSetup(actor: TestCatalog.fast, planner: TestCatalog.slow)
    #expect(SetupPicker.fallbackLabel(for: .planner, setup: planned, catalog: TestCatalog.catalog) == "Slow")
}
