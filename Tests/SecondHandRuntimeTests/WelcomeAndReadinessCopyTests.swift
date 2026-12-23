import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// M3: two small screens. The guide's last step does not offer the short test while a
// permission it needs is off; the Readiness card does not say "Ready" before the saved
// keys are known.

@Test func theLastStepDoesNotOfferTheTestWhilePermissionsAreOff() {
    let off = OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false, permissionsOff: true)
    #expect(!off.contains("Run a short test"), "\(off)")
    #expect(off == "The short test opens TextEdit and types \u{201C}hello\u{201D}. It needs the permissions below first.")
    #expect(OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false).hasPrefix("Run a short test."), "unchanged otherwise")
    #expect(OnboardingCopy.testIntro(actorName: "x", cannotRun: true, permissionsOff: true).hasSuffix("It needs a setup that can run."), "the address first")
}

@Test func theReadinessCardSaysCheckingUntilTheKeysAreKnown() {
    let cat = TestCatalog.catalog
    var b = ReadinessBanner(SetupGrader.grade(TestCatalog.fastSetup, catalog: cat), catalog: cat)
    let ready = b
    b.markKeysUnknown()
    #expect(b.headline == MenuSetupState.checkingLine && b.headline != ready.headline, "the menu's word, not \(ready.headline)")
    #expect(b.subline == nil)
    #expect(b.lead(checking: false) == .checking)
    #expect(!b.allowsCheck, "the check waits for the keys")
    // A setup that cannot run says that, keys or not.
    var cannot = ready
    cannot.markCannotRun("bad address")
    cannot.markKeysUnknown()
    #expect(cannot.headline == "Cannot run")
}
