import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandProtocol
import Synchronization
import Testing
@testable import SecondHandRuntime

// MARK: - The setup, graded once per change

@Test func setupSnapshotMatchesGradingOnDemand() {
    let cat = TestCatalog.catalog
    var s = AppSettings(presetID: "slow")
    s.setOverride(TestCatalog.blind, for: .watcher)
    let snap = SetupSnapshot(settings: s, catalog: cat)
    #expect(snap.setup == s.setup(catalog: cat))
    #expect(snap.preset?.id == "slow")
    #expect(snap.readiness == s.readiness(catalog: cat))
    #expect(snap.banner == ReadinessBanner(s.readiness(catalog: cat), catalog: cat, measuredAt: s.measured(for: snap.setup)?.measuredAt))
    #expect(snap.providersNeedingKeys == s.providersNeedingKeys(catalog: cat))
    #expect(snap.name == "Slow (custom)")
    #expect(snap.screenLine == "Screen is sent to Anthropic while a task runs and while you talk", "Start while I'm still talking is on")
    #expect(!snap.usesCompatibleProvider)
    #expect(SetupSnapshot(settings: AppSettings(presetID: "fast"), catalog: cat).name == "Fast One")
}

@Test func onlySetupChangesRegradeTheSetup() {
    let base = AppSettings(presetID: "fast")
    var unrelated = base
    unrelated.cursorSpeed = .smooth
    unrelated.hotkey = HotkeySpec(keyCode: 40, modifiers: [.cmd], keyLabel: "K")
    unrelated.voice.listenOnOpen = true
    unrelated.blockedApps = ["com.example.bank"]
    unrelated.showOverlay = false
    unrelated.onboardingDone = true
    unrelated.auditDirectory = "/tmp/x"
    #expect(!SetupSnapshot.isAffected(from: base, to: unrelated))

    var preset = base
    preset.selectPreset("slow")
    #expect(SetupSnapshot.isAffected(from: base, to: preset))
    var role = base
    role.setOverride(TestCatalog.slow, for: .planner)
    #expect(SetupSnapshot.isAffected(from: base, to: role))
    var server = base
    server.savedAddress = "https://openrouter.ai/api/v1"
    #expect(SetupSnapshot.isAffected(from: base, to: server))
    var measured = base
    measured.record(ReadinessCheckResult(setup: TestCatalog.fastSetup, actorFirstTokenP50Ms: 1, frameToFirstCommandP50Ms: 1,
                                         groundingHits: 1, groundingTargets: 1, basicFailures: [], measuredAt: Date()))
    #expect(SetupSnapshot.isAffected(from: base, to: measured))
}

// MARK: - Session events to the main actor

@Test func eventBufferFlushesAtMostOncePerInterval() {
    let buffer = EventBuffer(interval: .milliseconds(33))
    let t0 = ContinuousClock.now
    #expect(buffer.add(.say("a"), now: t0) == .zero, "the first event goes at once")
    #expect(buffer.add(.say("b"), now: t0) == nil, "a flush is already on its way")
    #expect(buffer.take(now: t0) == [.say("a"), .say("b")])
    #expect(buffer.take(now: t0).isEmpty)
    #expect(buffer.add(.say("c"), now: t0 + .milliseconds(10)) == .milliseconds(23), "waits out the rest of the interval")
    #expect(buffer.add(.say("d"), now: t0 + .milliseconds(20)) == nil)
    #expect(buffer.take(now: t0 + .milliseconds(33)) == [.say("c"), .say("d")])
    #expect(buffer.add(.say("e"), now: t0 + .milliseconds(100)) == .zero, "after a quiet spell, at once again")
}

@MainActor
private final class Deliveries {
    var batches: [[SessionEvent]] = []
    var events: [SessionEvent] { batches.flatMap { $0 } }
}

@Test(.timeLimit(.minutes(1)))
func pumpDropsIgnoredEventsAndBatchesTheRestInOrder() async throws {
    let (stream, cont) = AsyncStream<SessionEvent>.makeStream()
    let got = Deliveries()
    SessionEventPump.start(stream) { batch in got.batches.append(batch) }

    var expected: [SessionEvent] = [.preparing, .started(task: "t")]
    cont.yield(.preparing)
    cont.yield(.thought("ignored"))
    cont.yield(.started(task: "t"))
    for i in 0..<400 {
        cont.yield(.thought("tok\(i)")) // per-token thoughts never leave the session's task
        let level = VoiceEvent.level(Double(i % 10) / 10)
        cont.yield(.voice(level))
        expected.append(.voice(level))
        if i % 50 == 0 {
            cont.yield(.say("step \(i)"))
            expected.append(.say("step \(i)"))
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    cont.yield(.latency([]))
    cont.yield(.finished(.done(summary: "ok", verified: true)))
    expected.append(.finished(.done(summary: "ok", verified: true)))
    cont.finish()

    while await got.events.last?.tag != "finished" { try await Task.sleep(for: .milliseconds(5)) }
    let events = await got.events
    #expect(events == expected, "every event the HUD uses arrives, in order, and nothing it ignores")
    let batches = await got.batches.count
    #expect(batches < expected.count / 10, "\(batches) main-actor updates for \(expected.count) events")
}

// MARK: - What the chosen setup needs

@Test func theChosenSetupSaysWhatItNeeds() {
    let gateway = ModelChoice(provider: .openAICompatible, modelID: "gw")
    let cat = TestCatalog.catalog.merging(ModelCatalog(
        models: [CatalogModel(provider: .openAICompatible, modelID: "gw", displayName: "Gateway", vision: true, firstTokenMs: 500, grounding: .B)],
        presets: [CatalogPreset(id: "gw", name: "Gateway", summary: "", setup: ModelSetup(actor: gateway))]))
    var remote = AppSettings(presetID: "gw")
    remote.savedAddress = "https://gateway.example.com/v1"
    let r = SetupSnapshot(settings: remote, catalog: cat)
    #expect(r.providersNeedingKeys == [.openAICompatible] && r.needsServerURL && r.actorName == "Gateway")
    let local = SetupSnapshot(settings: AppSettings(presetID: "gw"), catalog: cat)
    #expect(local.providersNeedingKeys.isEmpty && local.needsServerURL, "a loopback server: the URL, and no key")
    let cloud = SetupSnapshot(settings: AppSettings(presetID: "fast"), catalog: cat)
    #expect(cloud.providersNeedingKeys == [.anthropic] && !cloud.needsServerURL && cloud.actorName == "Fast")
}

@Test func readinessSaysPlainlyWhetherItWasTestedMeasuredOrEstimated() {
    let cat = TestCatalog.catalog
    let tested = SetupSnapshot(settings: AppSettings(presetID: "fast"), catalog: cat).banner
    #expect(tested.basis == "Tested: passed 10 of 10 real test tasks (14 Dec 2026)")
    let estimated = SetupSnapshot(settings: AppSettings(presetID: "slow"), catalog: cat).banner
    #expect(estimated.basis == "Estimated from the model catalog")
    var custom = AppSettings(presetID: "fast")
    custom.setOverride(TestCatalog.slow, for: .watcher)
    #expect(SetupSnapshot(settings: custom, catalog: cat).banner.basis.hasPrefix("Estimated"), "the preset's tests do not cover a changed setup")
}
