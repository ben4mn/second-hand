import CoreGraphics
import Foundation
import SecondHandAgent
import SecondHandCore
import SecondHandInput
import SecondHandProtocol
import SecondHandTesting
import Testing
@testable import SecondHandRuntime

// "Skip the OK when I asked for it": the app setting, the CLI's `--ask-always`, the words of
// the toggle, the actor's prompt, and the focus subrole the send rule reads.

@Test func theSettingIsOnByDefaultAndReachesTheLoopAndTheActorsPrompt() throws {
    let d = AppSettings()
    #expect(d.requestCanApprove)
    #expect(d.agentSettings(for: TestCatalog.fastSetup).requestCanApprove)
    #expect(d.liveConfiguration(catalog: TestCatalog.catalog).requestCanApprove)
    // Settings an earlier version saved, without the key, load with it on.
    let earlier = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
    #expect(earlier.requestCanApprove)
    var off = AppSettings()
    off.requestCanApprove = false
    let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(off))
    #expect(!back.requestCanApprove)
    #expect(!off.agentSettings(for: TestCatalog.fastSetup).requestCanApprove)
    #expect(!off.liveConfiguration(catalog: TestCatalog.catalog).requestCanApprove)
    #expect(AgentSettings().requestCanApprove, "the loop's own default is on")
}

@Test func theToggleSaysWhatItDoes() {
    #expect(RequestApprovalCopy.title == "Skip the OK when I asked for it")
    #expect(RequestApprovalCopy.caption
        == "If your request says to send, post or delete something, Second Hand does it without asking. It still asks before a payment, and before anything you did not ask for.")
}

@Test func askAlwaysTurnsItOffForARun() throws {
    guard case .run(let plain) = try CLIParser.parse(["run", "send it", "--setup", "fast"]) else { Issue.record("expected run"); return }
    #expect(plain.requestCanApprove)
    #expect(CLIRunner.agentSettings(plain).requestCanApprove)
    guard case .run(let always) = try CLIParser.parse(["run", "send it", "--setup", "fast", "--ask-always"]) else { Issue.record("expected run"); return }
    #expect(!always.requestCanApprove)
    #expect(!CLIRunner.agentSettings(always).requestCanApprove)
    #expect(CLIParser.usage.contains("[--ask-always]"))
    #expect(CLIParser.usage.contains("--ask-always asks"))
    let r = CLIRunner(catalog: TestCatalog.catalog, environment: [:], store: MemorySecretStore(), log: { _ in }, print: { _ in })
    #expect(r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false).requestCanApprove)
    #expect(!r.liveConfiguration(baseURL: nil, audit: nil, showOverlay: false, requestCanApprove: false).requestCanApprove)
}

/// The CLI's trace has a `confirm:` line where a prompt would have been, with fixed words: no
/// screen text and no request text.
@Test func theTraceSaysWhenTheRequestApprovedACommand() {
    #expect(CLIRunner.line(for: .approvedByRequest(seq: 2)) == "confirm: not asked, the request asked for this")
    #expect(SessionEvent.approvedByRequest(seq: 2).tag == "approvedByRequest")
    let usage = CLIParser.usage.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(usage.contains("the trace says \"confirm: not asked, the request asked for this\""))
}

@Test func theActorsPromptSaysSoOnlyWithTheOption() throws {
    let sentence = "Do not write `confirm` for a step the user's request asked for in plain words"
    let flat = { (s: String) in s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    let on = flat(try AgentPrompts.system(for: .actor, coordinateSpace: .pixels))
    let off = flat(try AgentPrompts.system(for: .actor, coordinateSpace: .pixels, requestCanApprove: false))
    #expect(on.contains(sentence))
    #expect(!off.contains(sentence))
    #expect(!off.contains("{{") && !on.contains("{{"))
    #expect(try AgentPrompts.system(for: .watcher, coordinateSpace: .pixels, requestCanApprove: false) == AgentPrompts.watcher)
}

/// One element with keyboard focus, as the Accessibility backend reads it.
private struct OneTarget: AXBackend {
    let target: AXTarget
    func frontmostBundleID() -> String? { target.bundleID }
    func element(at point: CGPoint) -> AXElementInfo? { nil }
    func target(at point: CGPoint?) -> AXTarget? { target }
}

@Test func theFocusCarriesItsSubroleToTheLoop() async {
    let field = AXTarget(pid: 48, frontmostPID: 48, isOwnProcess: false, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
                         role: "AXTextField", subrole: "AXSearchField")
    let backend = OneTarget(target: field)
    let live = LiveContext(context: AXContextProvider(backend: backend), targets: AXTargetLookup(backend: backend))
    let identity = await live.identity(at: nil)
    #expect(identity?.role == "AXTextField")
    #expect(identity?.subrole == "AXSearchField")
}
