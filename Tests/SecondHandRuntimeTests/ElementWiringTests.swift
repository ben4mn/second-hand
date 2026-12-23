import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandAgent
@testable import SecondHandRuntime

// The element list and the near-miss guard wired in the runtime: the live context's app facts,
// the element source a session hands the loop, and the settings.

private let calculatorPID: Int32 = 30
private let finderPID: Int32 = 77
/// Calculator's window, in screen points (the fake frames map one to one).
private let calculatorWindow = CGRect(x: 100, y: 100, width: 300, height: 400)

/// Calculator in front, a Finder window to its right, as the system backend reports them: the
/// element under a point (no element handles, windows by number), and each app's facts.
private struct DesktopBackend: AXBackend {
    var finderIsRegular = true

    func frontmostBundleID() -> String? { "com.apple.calculator" }
    func element(at point: CGPoint) -> AXElementInfo? { AXElementInfo(role: "AXButton", ownerBundleID: owner(point).bundleID) }
    func focusedElement() -> AXElementInfo? { AXElementInfo(role: "AXGroup", ownerBundleID: "com.apple.calculator") }

    func target(at point: CGPoint?) -> AXTarget? {
        let (pid, bundleID, name, window) = point.map(owner) ?? (calculatorPID, "com.apple.calculator", "Calculator", 1)
        return AXTarget(pid: pid, frontmostPID: calculatorPID, isOwnProcess: false, appName: name, windowNumber: window, bundleID: bundleID,
                        role: point == nil ? "AXGroup" : "AXButton", takesText: false)
    }

    func app(pid: Int32) -> AXAppFacts? {
        switch pid {
        case calculatorPID: AXAppFacts(name: "Calculator", isRegular: true, focusedWindowFrame: calculatorWindow)
        case finderPID: AXAppFacts(name: "Finder", isRegular: finderIsRegular, focusedWindowFrame: CGRect(x: 500, y: 0, width: 900, height: 900))
        default: nil
        }
    }

    private func owner(_ p: CGPoint) -> (pid: Int32, bundleID: String, name: String, window: Int) {
        calculatorWindow.contains(p) ? (calculatorPID, "com.apple.calculator", "Calculator", 1) : (finderPID, "com.apple.finder", "Finder", 2)
    }
}

private func liveContext(_ backend: DesktopBackend = DesktopBackend()) -> LiveContext {
    LiveContext(context: AXContextProvider(backend: backend), targets: AXTargetLookup(backend: backend))
}

/// The test environment with the live context on a fake backend, and an element source.
private struct WiredEnvironment: SessionEnvironment {
    let inner: FakeEnvironment
    var context: LiveContext?
    var elements: (any ElementSource)?

    func makeComponents(for setup: ModelSetup) async throws -> SessionComponents {
        var c = try await inner.makeComponents(for: setup)
        if let context { c.context = context }
        c.elements = elements
        return c
    }
}

private let keys = FakeElementSource.makeSnapshot([
    (.button, "All Clear", CGRect(x: 10, y: 10, width: 40, height: 30)),
    (.button, "4", CGRect(x: 10, y: 50, width: 40, height: 30)),
])

// MARK: - Change 3: live facts for the near-miss guard

@Test func theLiveContextReadsAppFactsFromTheBackend() async {
    let context = liveContext()
    #expect(await context.appFacts(pid: calculatorPID) == AppFacts(name: "Calculator", isRegular: true, focusedWindowFrame: calculatorWindow))
    #expect(await context.appFacts(pid: finderPID)?.isRegular == true)
    #expect(await context.appFacts(pid: 5) == nil, "no app runs with that pid")
    #expect(SystemAXBackend().app(pid: -1) == nil && SystemAXBackend().app(pid: 0) == nil, "no process")
}

/// The guard with the live context's facts: every form of a click by coordinates just outside
/// the working window, on another regular app, is held back.
@Test(.timeLimit(.minutes(1)), arguments: ["click 403,300", "click 403,300 x2", "double-click 403,300", "click 403,300 right",
                                          "right-click 403,300"])
func theNearMissGuardHoldsBackEveryClickFormWithLiveFacts(line: String) async {
    let env = FakeEnvironment(turns: [[.action(line + "\n")], [.action("done \"ok\"\n")]])
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: WiredEnvironment(inner: env, context: liveContext()),
                          options: SessionOptions(agent: testAgentSettings()))
    #expect(await session.run(task: "x", runAnyway: true) == .done(summary: "ok", verified: nil))
    #expect(await env.recording?.commands.isEmpty == true, "nothing was posted")
    let sent = await env.actor.sentInputs
    #expect(sent.count == 2)
    #expect(sent.last?.receipts.map(\.modelText)
        == ["#1 not run: that point is just outside Calculator's window, on Finder; aim inside the window, or use open-app to switch apps."])
}

@Test(.timeLimit(.minutes(1)))
func withLiveFactsAClickOnAnAppWithoutADockIconRuns() async {
    let env = FakeEnvironment(turns: [[.action("click 403,300\n")], [.action("done \"ok\"\n")]])
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog,
                          environment: WiredEnvironment(inner: env, context: liveContext(DesktopBackend(finderIsRegular: false))),
                          options: SessionOptions(agent: testAgentSettings()))
    #expect(await session.run(task: "x", runAnyway: true) == .done(summary: "ok", verified: nil))
    #expect(await env.recording?.commands.map(\.command) == [.click(at: ActionPoint(403, 300), button: .left, count: 1)])
}

// MARK: - The element source reaches the loop

@Test(.timeLimit(.minutes(1)))
func aSessionHandsItsElementSourceToTheLoop() async throws {
    let env = FakeEnvironment(turns: [[.action("click \"4\"\n"), .action("done \"4\"\n")], [.action("done \"4\"\n")]])
    let fake = FakeElementSource(snapshot: keys)
    let session = Session(setup: TestCatalog.fastSetup, catalog: TestCatalog.catalog, environment: WiredEnvironment(inner: env, elements: fake),
                          options: SessionOptions(agent: testAgentSettings()))
    #expect(await session.run(task: "press 4", runAnyway: true) == .done(summary: "4", verified: nil), "done after the picture that follows the click")
    let sent = await env.actor.sentInputs
    try #require(sent.count == 2)
    #expect(sent[0].elements == "Elements in Calculator (click by label, e.g. click \"All Clear\"):\nbutton \"All Clear\" 30,25\nbutton \"4\" 30,65")
    #expect(await env.recording?.commands.map(\.command) == [.click(at: ActionPoint(30, 65), button: .left, count: 1)])
}

@Test func theLiveConfigurationAsksAppsByDefault() {
    #expect(LiveConfiguration(catalog: TestCatalog.catalog).askAppsForAccessibility)
}

// MARK: - Settings

@Test func theHiddenAppSettingsAreOnByDefaultAndFlowIntoTheRun() throws {
    let d = AppSettings()
    #expect(d.elementList && d.askAppsForAccessibility)
    // Settings saved before they existed load with both on.
    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"presetID":"anthropic-fast","settingsVersion":2}"#.utf8))
    #expect(old.elementList && old.askAppsForAccessibility)
    var off = AppSettings()
    off.elementList = false
    off.askAppsForAccessibility = false
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(off))
    #expect(!back.elementList && !back.askAppsForAccessibility, "kept across a save")
    #expect(!off.agentSettings(for: TestCatalog.fastSetup).elementList)
    #expect(d.agentSettings(for: TestCatalog.fastSetup).elementList)
    #expect(!off.liveConfiguration(catalog: TestCatalog.catalog).askAppsForAccessibility)
    #expect(d.liveConfiguration(catalog: TestCatalog.catalog).askAppsForAccessibility)
}
