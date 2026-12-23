import Foundation
import SecondHandProtocol
import Testing
@testable import SecondHandRuntime

// Screen check 13: the welcome guide's last step says what the short test did, keeps the
// short test apart from the readiness check, and says each thing once. Step 3 on this
// Mac says once that no key is needed.

private let bundled = RuntimeCatalog.withExtras((try? ModelCatalog.bundled()) ?? ModelCatalog())

private func local(at address: String?) -> AppSettings {
    var s = AppSettings(presetID: "local")
    if let address { s.setSavedAddress(address, for: "local") }
    return s
}

/// A setup with nothing measured or tested behind its grade: a gateway model the catalog
/// has no verified numbers for, as in the renders.
private func untestedBanner() -> ReadinessBanner {
    let gateway = ModelChoice(provider: .openAICompatible, modelID: "gateway/fast-model")
    let cat = bundled.merging(ModelCatalog(models: [
        CatalogModel(provider: .openAICompatible, modelID: gateway.modelID, displayName: "Gateway Fast Model", vision: true,
                     firstTokenMs: 700, grounding: .B),
    ]))
    return ReadinessBanner(SetupGrader.grade(ModelSetup(actor: gateway), catalog: cat), catalog: cat)
}

private func recent(_ results: RunResult...) -> RecentRuns {
    var r = RecentRuns()
    for result in results { r.record(task: OnboardingCopy.testTask, result: result, duration: 6) }
    return r
}

/// Every line step 4 shows in its usual state (a setup that can run and has its key).
private func stepFourLines(_ runs: RecentRuns, banner: ReadinessBanner) -> [String] {
    let shown = OnboardingCopy.stepFourBanner(banner)
    let result = OnboardingCopy.testResult(runs)
    return [OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false),
            shown.title, OnboardingCopy.testCaption, OnboardingCopy.checkCaption,
            result?.title, result?.detail].compactMap { $0 } + shown.messages
}

// MARK: - 1. After the short test passed

@Test func stepFourSaysTheTestPassedAndNothingSaysNotTestedYet() throws {
    let banner = untestedBanner()
    #expect(banner.notTested, "precondition: the readiness check has not run")
    let passed = recent(RunResult(.done(summary: "Typed hello", verified: true)))
    let result = try #require(OnboardingCopy.testResult(passed))
    #expect(result.kind == .passed)
    #expect(result.title == "The test passed.")
    #expect(result.detail == nil)
    #expect(OnboardingCopy.testPassed(passed))
    let lines = stepFourLines(passed, banner: banner)
    #expect(!lines.contains { $0.contains("Not tested yet") }, "\(lines)")
    #expect(!lines.contains { $0.localizedCaseInsensitiveContains("not tested") }, "\(lines)")
    #expect(lines.filter { $0.contains("passed") }.count == 1, "said once: \(lines)")
}

@Test func theReadinessCheckLineCannotBeReadAsTheTestDidNotRun() {
    let banner = untestedBanner()
    let shown = OnboardingCopy.stepFourBanner(banner)
    #expect(shown.title == "Speed and accuracy are not measured yet. Check this setup to measure them.")
    #expect(shown.title == OnboardingCopy.notMeasuredLine)
    #expect(shown.notTested, "still a setup the check has not measured: the dash and the check stay")
    // Only step 4 words it so: the Readiness card, the setup lists and the menu keep theirs.
    #expect(banner.title == ReadinessBanner.notTestedTitle)
    #expect(ReadinessBanner.notTestedTitle == "Not tested yet. Check this setup to see its speed and accuracy.")
    #expect(ReadinessBanner.notTestedShort == "Not tested yet.")
    #expect(banner.headline == "Not tested yet.")
    // A setup with a grade behind it keeps its own title in step 4 too.
    let tested = SetupSnapshot(settings: AppSettings(presetID: "anthropic-fast"), catalog: bundled).banner
    #expect(!tested.notTested)
    #expect(OnboardingCopy.stepFourBanner(tested) == tested)
}

// MARK: - 2. After the short test failed

@Test func stepFourSaysPlainlyThatTheTestFailedAndWhatToDoNext() throws {
    // The model did not answer: the reason in plain words, then what to do.
    let slow = recent(RunResult(.failed("No reply from the model within 30 s")))
    let result = try #require(OnboardingCopy.testResult(slow))
    #expect(result.kind == .failed)
    #expect(result.title == "The test did not pass.")
    #expect(result.detail == "The model did not answer in time. Run the test again, or choose another setup in step 2.")
    #expect(!OnboardingCopy.testPassed(slow))
    let lines = stepFourLines(slow, banner: untestedBanner())
    #expect(!lines.contains { $0.contains("Not tested yet") }, "\(lines)")
    // A reason that says what to do already is not followed by a second "try again".
    let busy = try #require(OnboardingCopy.testResult(recent(RunResult(.failed("HTTP 529: overloaded_error: Overloaded")))))
    #expect(busy.detail == "The model provider is overloaded (HTTP 529). Wait a minute, then try again.")
    // A refused key is fixed in step 3, where the guide asks for it.
    let refused = try #require(OnboardingCopy.testResult(recent(RunResult(.failed("HTTP 401: invalid_api_key")))))
    #expect(refused.detail == "The server refused the key. Check the key in step 3, then run the test again.")
    // The key command's own words, then where to change it.
    let command = CommandKeyError.failed(status: 1, stderr: "error: not signed in")
    let failedCommand = try #require(OnboardingCopy.testResult(recent(RunResult(.failed(command.message), source: .keyCommand(command)))))
    #expect(failedCommand.detail == "\(command.message) Change the command in step 3, then run the test again.")
    // Out of time, with no message of its own.
    let timedOut = try #require(OnboardingCopy.testResult(recent(RunResult(.timedOut))))
    #expect(timedOut.kind == .failed)
    #expect(timedOut.detail == "Timed out. Run the test again, or choose another setup in step 2.")
    // A failure with no words at all still says what to do.
    let bare = try #require(OnboardingCopy.testResult(recent(RunResult(.failed("")))))
    #expect(bare.detail == "Run the test again, or choose another setup in step 2.")
}

@Test func stepFourSaysTheTestWasStoppedAndOnlyTheNewestRunCounts() throws {
    let stopped = try #require(OnboardingCopy.testResult(recent(RunResult(.stopped))))
    #expect(stopped.kind == .stopped)
    #expect(stopped.title == "The test was stopped.")
    #expect(stopped.detail == "Run the test again to finish it.")
    // The newest run of the test counts; other tasks do not.
    var runs = recent(RunResult(.failed("x")), RunResult(.done(summary: "typed", verified: true)))
    #expect(OnboardingCopy.testResult(runs)?.kind == .passed)
    runs.record(task: "something else", result: RunResult(.failed("y")), duration: 1)
    #expect(OnboardingCopy.testResult(runs)?.kind == .passed)
    #expect(OnboardingCopy.testResult(RecentRuns()) == nil, "before the test ran: no line")
}

// MARK: - 3. What the test does, said once

@Test func stepFourSaysWhatTheTestDoesOnce() {
    let lines = stepFourLines(RecentRuns(), banner: untestedBanner())
    #expect(lines.filter { $0.contains("TextEdit") }.count == 1, "\(lines)")
    #expect(OnboardingCopy.testCaption == "Opens TextEdit and types hello.", "the caption keeps it")
    let intro = OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false)
    #expect(intro == "Run a short test. It uses Gateway Fast Model. Move your mouse or press a key at any time to take over; press Esc twice to stop.")
    // Where "Run the test" is not shown, the first line still says what the test does.
    #expect(OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: true).contains("TextEdit"))
    #expect(OnboardingCopy.testIntro(actorName: "Gateway Fast Model", cannotRun: false, needsKey: true).contains("TextEdit"))
}

// MARK: - 4b. Step 3 on this Mac: no key needed, said once

@Test func stepThreeOnThisMacSaysNoKeyOnce() throws {
    let snap = SetupSnapshot(settings: local(at: nil), catalog: bundled)
    #expect(snap.providersNeedingKeys.isEmpty, "Continue stays on")
    #expect(OnboardingCopy.continueHold(serverProblem: nil, draft: .none) == nil)
    let caption = ServerKeyText.addressCaption(snap.keyServer)
    #expect(caption.contains(ServerKeyText.thisMacNoKey))
    // The step's own line is left out where the address caption says it.
    let line = OnboardingCopy.noKeyLine(asksForKey: false, serverProblem: nil, captionSaysNoKey: true)
    #expect(line == nil)
    let shown = [caption, line].compactMap { $0 }
    #expect(shown.filter { $0.localizedCaseInsensitiveContains("no key") || $0.localizedCaseInsensitiveContains("no API key") }.count == 1)
    // Elsewhere the step says it itself, and never where it asks for a key or cannot run.
    #expect(OnboardingCopy.noKeyLine(asksForKey: false, serverProblem: nil, captionSaysNoKey: false) == "This setup needs no API key.")
    #expect(OnboardingCopy.noKeyLine(asksForKey: true, serverProblem: nil, captionSaysNoKey: false) == nil)
    #expect(OnboardingCopy.noKeyLine(asksForKey: false, serverProblem: ServerKeyText.httpBlocked, captionSaysNoKey: false) == nil)
}
