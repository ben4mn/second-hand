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
    let fake = FakeElementSource(snapshot: snap)
    let log = Lines(), out = Lines()
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { out.add($0) })
    #expect(await r.elements(ElementsArguments(budgetMs: 200, maxElements: 40), source: fake) == 0)
    #expect(out.all == ["app: Calculator", "elements: 2", "time: 12.3 ms", "truncated: yes"])
    #expect(fake.snapshotCalls.map(\.budgetMs) == [200] && fake.snapshotCalls.map(\.maxElements) == [40])
    let listed = Lines()
    let r2 = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { log.add($0) }, print: { listed.add($0) })
    #expect(await r2.elements(ElementsArguments(list: true), source: fake) == 0)
    #expect(listed.all.dropFirst(4) == ["", "Elements in Calculator (click by id, e.g. click e1):\ne1 button \"All Clear\" 30,25\ne2 button \"4\" 30,65\n"
                                        + ElementListText.moreLine])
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
