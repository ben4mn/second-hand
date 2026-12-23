import Foundation
import Testing
@testable import SecondHandRuntime

// MARK: - B1. The running build's identity

@Test func theBuildIdentityFallsBackToVersionAndDate() {
    #expect(RunningBuildIdentity.fallback(version: "0.3.0", build: "7", modified: Date(timeIntervalSince1970: 1_700_000_000))
        == "0.3.0-7-1700000000")
    #expect(RunningBuildIdentity.fallback(version: nil, build: nil, modified: nil) == "unknown-unknown-0")
    #expect(RunningBuildIdentity.hex(Data([0x00, 0xab, 0x10])) == "00ab10")
    // The test process's own code directory hash (read only): stable within a process.
    let a = RunningBuildIdentity().current
    #expect(!a.isEmpty && a == RunningBuildIdentity().current)
    #expect(FixedBuildIdentity("x").current == "x")
}
