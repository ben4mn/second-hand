import Foundation
import SecondHandCore
import Testing
@testable import SecondHandSafety

// Protected apps (password managers, Keychain Access, terminals, the person's blocked list)
// by the owner of what the input reaches, not only the app in front. Stacking order
// matters: what is under the point first, never a window further down.

private func cmd(_ c: Command) -> ParsedCommand { ParsedCommand(seq: 1, frame: FrameID(3), sourceLine: "", command: c) }
private let policy = DefaultSafetyPolicy()
private let click = Command.click(at: ActionPoint(5, 5), button: .left, count: 1)
private let terminal = "com.apple.Terminal"
private func protected(_ bundle: String) -> SafetyVerdict { .block(reason: "\(bundle) is protected; Second Hand does not operate it") }

@Test func aClickOnAProtectedAppsVisibleWindowBehindTheFrontAppIsRefused() {
    // Finder is in front; the point is on a terminal window beside it (topmost there).
    let onTerminal = ActionContext(frontmostBundleID: "com.apple.finder", pointerOwnerBundleIDs: [terminal, "com.apple.finder"],
                                   pointerTargetBundleIDs: [terminal])
    for c: Command in [click, .click(at: nil, button: .left, count: 2), .drag(from: ActionPoint(1, 1), to: ActionPoint(9, 9)),
                       .scroll(dy: 2, dx: 0, at: ActionPoint(5, 5)), .hold(.mouse(.left))] {
        #expect(policy.review(cmd(c), context: onTerminal) == protected(terminal), "\(c)")
    }
    #expect(policy.review(cmd(.move(to: ActionPoint(5, 5), speed: nil)), context: onTerminal) == .allow, "moving over it acts on nothing")
}

@Test func aProtectedWindowUnderOtherWindowsDoesNotStopAClick() {
    // A terminal window lies under the editor at the point: the click reaches the editor.
    let overEditor = ActionContext(frontmostBundleID: "com.apple.TextEdit", pointerOwnerBundleIDs: ["com.apple.TextEdit", terminal],
                                   pointerTargetBundleIDs: ["com.apple.TextEdit"])
    #expect(policy.review(cmd(click), context: overEditor) == .allow)
}

@Test func theElementsOwnerCountsToo() {
    // The topmost window holding the point is not protected, but the element there is a
    // password manager's (a panel whose window the list names otherwise).
    let ctx = ActionContext(frontmostBundleID: "com.apple.finder", pointerTargetBundleIDs: ["com.1password.1password", "com.apple.finder"])
    #expect(policy.review(cmd(click), context: ctx) == protected("com.1password.1password"))
}

@Test func keysAndTypingAreRefusedWhereAProtectedAppHasTheFocus() {
    let focusInKeychain = ActionContext(frontmostBundleID: "com.apple.finder", keyboardOwnerBundleIDs: ["com.apple.keychainaccess"],
                                        keyboardTargetBundleID: "com.apple.keychainaccess")
    for c: Command in [.type("hello"), .typeDelta("he"), .key([KeyChord([], .character("a"))])] {
        #expect(policy.review(cmd(c), context: focusInKeychain) == protected("com.apple.keychainaccess"), "\(c)")
    }
    // The focus unknown: the apps with a window on screen are not the focus; the app in front decides.
    let unknown = ActionContext(frontmostBundleID: "com.apple.TextEdit", keyboardOwnerBundleIDs: ["com.apple.TextEdit", terminal])
    #expect(policy.review(cmd(.type("hello")), context: unknown) == .allow)
}

@Test func thePersonsBlockedListCountsByOwnerToo() {
    let own = DefaultSafetyPolicy(blockedBundleIDs: DefaultSafetyPolicy.defaultBlockedBundleIDs.union(["com.example.bank"]))
    let ctx = ActionContext(frontmostBundleID: "com.apple.finder", pointerTargetBundleIDs: ["com.example.bank"])
    #expect(own.review(cmd(click), context: ctx) == protected("com.example.bank"))
    #expect(policy.review(cmd(click), context: ctx) == .allow, "not on the built-in list")
    // Families and case, as for the app in front.
    let helper = ActionContext(frontmostBundleID: "com.apple.finder", pointerTargetBundleIDs: ["COM.APPLE.TERMINAL.helper"])
    #expect(policy.review(cmd(click), context: helper) == protected("COM.APPLE.TERMINAL.helper"))
}

@Test func theAuditNamesWhoOwnsWhatTheInputReached() {
    let click = ParsedCommand(seq: 2, frame: FrameID(411), sourceLine: "", command: .click(at: ActionPoint(287, 110), button: .left, count: 1))
    let behind = ActionContext(frontmostBundleID: "com.apple.calculator", pointerTargetBundleIDs: ["com.apple.TextEdit"])
    #expect(AuditRecord(session: "s", command: click, verdict: .allow, context: behind, receipt: nil).bundleID == "com.apple.TextEdit")
    let typed = ParsedCommand(seq: 3, frame: FrameID(411), sourceLine: "", command: .type("hi"))
    let focus = ActionContext(frontmostBundleID: "com.apple.calculator", keyboardTargetBundleID: "com.apple.TextEdit")
    #expect(AuditRecord(session: "s", command: typed, verdict: .allow, context: focus, receipt: nil).bundleID == "com.apple.TextEdit")
    #expect(AuditRecord(session: "s", command: click, verdict: .allow, context: ActionContext(frontmostBundleID: "com.apple.calculator"), receipt: nil).bundleID
        == "com.apple.calculator", "owner not known: the app in front, as before")
}

/// T2: the audit says a held-back command was not run, as the model's receipt does, not "failed".
@Test func theAuditRecordsAHeldBackCommandAsNotRun() {
    let t = MonotonicInstant(nanoseconds: 1)
    let typed = ParsedCommand(seq: 3, frame: FrameID(681), sourceLine: "", command: .type("46*19="))
    let held = Receipt(seq: 3, outcome: .failed(reason: "not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies."),
                       startedAt: t, finishedAt: t)
    #expect(AuditRecord(session: "s", command: typed, verdict: .allow, context: nil, receipt: held).outcome
        == "not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies.")
    let failed = Receipt(seq: 3, outcome: .failed(reason: "no change within 3000 ms"), startedAt: t, finishedAt: t)
    #expect(AuditRecord(session: "s", command: typed, verdict: nil, context: nil, receipt: failed).outcome == "failed: no change within 3000 ms")
}
