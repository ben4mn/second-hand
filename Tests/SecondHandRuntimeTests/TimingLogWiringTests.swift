import Foundation
import SecondHandAgent
import Testing
@testable import SecondHandRuntime

// The app writes a timing line per turn beside its audit log; the CLI keeps `--latency-json`.

@Test func theAppsRunsWriteATimingLogBesideTheAuditLog() {
    let a = AppSettings().agentSettings(for: TestCatalog.fastSetup)
    let support = AppIdentity.supportFolder(bundleID: Bundle.main.bundleIdentifier)
    #expect(a.timingLogDirectory == support.appending(path: "Latency"))
    #expect(TimingLogLocation.defaultDirectory.deletingLastPathComponent() == AuditLogLocation.defaultDirectory.deletingLastPathComponent(),
            "the same folder rules as the audit log")
    #expect(!a.planFirst, "Plan before acting stays off")
}

@Test func theCLIWritesNoTimingLog() {
    #expect(CLIRunner.agentSettings(RunArguments(task: "x", setup: "s")).timingLogDirectory == nil)
}
