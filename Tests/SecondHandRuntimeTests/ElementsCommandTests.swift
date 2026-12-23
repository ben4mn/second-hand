import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandAgent
@testable import SecondHandRuntime

// The CLI's element switches: `--no-elements` on `run`, and `secondhand elements`, which reads
// one snapshot of the front window and sends nothing.

private let keys = FakeElementSource.makeSnapshot([
    (.button, "All Clear", CGRect(x: 10, y: 10, width: 40, height: 30)),
    (.button, "4", CGRect(x: 10, y: 50, width: 40, height: 30)),
])

@Test func noElementsTurnsTheListOff() throws {
    guard case .run(let on) = try CLIParser.parse(["run", "x", "--setup", "fast"]),
          case .run(let off) = try CLIParser.parse(["run", "x", "--setup", "fast", "--no-elements"]) else {
        Issue.record("not a run")
        return
    }
    #expect(on.elementList && !off.elementList)
    #expect(CLIRunner.agentSettings(on).elementList && !CLIRunner.agentSettings(off).elementList)
    #expect(CLIParser.usage.contains("[--no-elements]") && CLIParser.usage.contains("secondhand elements [--budget-ms N] [--max N] [--list]"))
}

@Test func theElementsCommandParses() throws {
    #expect(try CLIParser.parse(["elements"]) == .elements(ElementsArguments()))
    #expect(try CLIParser.parse(["elements", "--budget-ms", "200", "--max", "40", "--list"])
        == .elements(ElementsArguments(budgetMs: 200, maxElements: 40, list: true)))
    #expect(ElementsArguments() == ElementsArguments(budgetMs: 80, maxElements: 150, list: false))
    for bad in [["elements", "--budget-ms", "0"], ["elements", "--max", "x"], ["elements", "--max"], ["elements", "Safari"], ["elements", "--all"]] {
        #expect(throws: CLIUsageError.self, "\(bad)") { try CLIParser.parse(bad) }
    }
}

@Test(.timeLimit(.minutes(1)))
func theElementsCommandPrintsOneSnapshot() async {
    var snap = keys
    snap.elapsedMs = 12.34
    snap.truncated = true
    snap.dropped = 3
    let fake = FakeElementSource(snapshot: snap)
    let log = Lines(), out = Lines()
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { out.add($0) })
    #expect(await r.elements(ElementsArguments(budgetMs: 200, maxElements: 40), source: fake) == 0)
    #expect(out.all == ["app: Calculator", "elements: 2", "seen: 5", "dropped: 3", "truncated: yes", "time: 12.3 ms"])
    #expect(fake.snapshotCalls.map(\.budgetMs) == [200] && fake.snapshotCalls.map(\.maxElements) == [40])
    let listed = Lines()
    let r2 = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { listed.add($0) })
    #expect(await r2.elements(ElementsArguments(list: true), source: fake) == 0)
    #expect(listed.all.dropFirst(6) == ["", "Elements in Calculator (click by label, e.g. click \"All Clear\"):\nbutton \"All Clear\" 30,25\nbutton \"4\" 30,65\n"
                                        + ElementListText.moreLine], "the text the model gets")
    #expect(fake.locateCalls.isEmpty, "it only reads")
    #expect(log.all.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func theElementsCommandSaysWhenThereIsNoList() async {
    let log = Lines(), out = Lines()
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { out.add($0) })
    #expect(await r.elements(ElementsArguments(), source: FakeElementSource(snapshot: nil)) == 1)
    #expect(out.all.isEmpty)
    #expect(log.all == ["secondhand: no element list: no usable front window, or Accessibility is not allowed (see secondhand permissions)"])
}

@Test func theCommandsLiveSourceOnlyReads() throws {
    let source = try #require(CLIRunner.readOnlyElementSource() as? AXElementSource)
    #expect(!source.webTree.enabled, "it never asks an app to build its web tree")
}

// MARK: - `--done-unseen` and the parse-issue line

@Test func doneUnseenIsAMeasurementSwitchOffByDefault() throws {
    guard case .run(let off) = try CLIParser.parse(["run", "x", "--setup", "fast"]),
          case .run(let on) = try CLIParser.parse(["run", "x", "--setup", "fast", "--done-unseen"]) else {
        Issue.record("not a run")
        return
    }
    #expect(!off.doneUnseen && on.doneUnseen)
    #expect(!CLIRunner.agentSettings(off).doneUnseen && CLIRunner.agentSettings(on).doneUnseen)
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { _ in }, print: { _ in })
    #expect(!r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false).doneUnseen)
    #expect(r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, doneUnseen: true).doneUnseen, "the actor's prompt follows it")
    let flat = CLIParser.usage.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(flat.contains("[--done-unseen]"))
    #expect(flat.contains("--done-unseen takes it at once after keys and clicks on listed elements: faster by one model call, but a wrong result can be reported as done."))
}

/// The actor's prompt has the `done` rule the loop applies.
@Test func theActorsPromptFollowsDoneUnseen() throws {
    let looking = try AgentPrompts.system(for: .actor, coordinateSpace: .pixels).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let atOnce = try AgentPrompts.system(for: .actor, coordinateSpace: .pixels, doneUnseen: true).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(looking.contains("does not take a `done` in the same reply"))
    #expect(atOnce.contains("write `done` in the same reply when the last one"))
    #expect(try AgentPrompts.system(for: .watcher, coordinateSpace: .pixels, doneUnseen: true) == AgentPrompts.watcher)
}

/// A dropped line shows in the trace when it happens: its kind and message, never the line.
@Test func theTracePrintsADroppedLine() {
    let issue = ParseIssue(line: 2, text: "type my secret", kind: .invalidArguments, message: "type: expected quoted text")
    #expect(CLIRunner.line(for: .parseIssue(issue)) == "  < line 2 invalidArguments: type: expected quoted text")
    #expect(SessionEvent.parseIssue(issue).tag == "parseIssue")
}

@Test func doneUnseenIsAHiddenSettingOffByDefault() throws {
    #expect(!AppSettings().doneUnseen)
    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"presetID":"anthropic-fast","settingsVersion":2}"#.utf8))
    #expect(!old.doneUnseen, "settings saved before it existed load with it off")
    var on = AppSettings()
    on.doneUnseen = true
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(on))
    #expect(back.doneUnseen, "kept across a save")
    #expect(on.agentSettings(for: TestCatalog.fastSetup).doneUnseen && on.liveConfiguration(catalog: TestCatalog.catalog).doneUnseen)
    #expect(!AppSettings().agentSettings(for: TestCatalog.fastSetup).doneUnseen)
}

/// An unknown option prints the usage after its message (`main.swift`): it names every option
/// `run` takes, `--done-unseen` included.
@Test func theUsageAfterAnUnknownOptionListsEveryRunOption() throws {
    #expect(throws: CLIUsageError("Unknown option --done-unsen")) { try CLIParser.parse(["run", "x", "--setup", "fast", "--done-unsen"]) }
    let run = CLIParser.usage.components(separatedBy: "secondhand check-setup").first ?? ""
    for option in ["--setup", "--max-turns", "--timeout", "--classic", "--plan-first", "--verify-done", "--latency-json", "--audit", "--base-url",
                   "--run-anyway", "--no-overlay", "--on-confirm", "--auto-deny-confirms", "--no-elements", "--done-unseen", "--quiet"] {
        #expect(run.contains(option), "\(option)")
        if option != "--setup", option != "--verify-done", option != "--on-confirm", option != "--max-turns", option != "--timeout",
           option != "--latency-json", option != "--audit", option != "--base-url" {
            #expect(throws: Never.self, "\(option) parses") { _ = try CLIParser.parse(["run", "x", "--setup", "fast", option]) }
        }
    }
}
