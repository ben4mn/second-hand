import Foundation
import SecondHandCore
import Testing
@testable import SecondHandSafety

// macOS consent and authentication prompts: the person answers them, never the agent.

private func cmd(_ c: Command) -> ParsedCommand { ParsedCommand(seq: 1, frame: FrameID(3), sourceLine: "", command: c) }
private let policy = DefaultSafetyPolicy()
private let reason = DefaultSafetyPolicy.systemPromptReason
private let consent = "com.apple.UserNotificationCenter"

@Test(arguments: DefaultSafetyPolicy.defaultSystemPromptBundleIDs.sorted())
func everyPromptProcessIsKnown(_ bundle: String) {
    #expect(policy.isSystemPrompt(bundle))
    #expect(policy.isSystemPrompt(bundle.uppercased()), "ignoring case")
    #expect(policy.isSystemPrompt(bundle.lowercased() + ".helper"), "as a family")
}

@Test func theListHoldsTheConsentAndPasswordPrompts() {
    for bundle in ["com.apple.UserNotificationCenter", "com.apple.SecurityAgent", "com.apple.coreservices.uiagent",
                   "com.apple.LocalAuthentication.UIAgent", "com.apple.accessibility.universalAccessAuthWarn"] {
        #expect(DefaultSafetyPolicy.defaultSystemPromptBundleIDs.contains(bundle), "\(bundle)")
    }
    for bundle in ["com.apple.TextEdit", "com.apple.finder", "com.apple.notificationcenterui", "com.apple.UserNotificationCenterX"] {
        #expect(!policy.isSystemPrompt(bundle), "\(bundle)")
    }
}

@Test func pointerInputIsRefusedWhereAPromptOwnsThePoint() {
    // The prompt is almost never the frontmost app: what is under the point decides.
    let overPrompt = ActionContext(frontmostBundleID: "com.apple.TextEdit", pointerOwnerBundleIDs: [consent])
    for c: Command in [.click(at: ActionPoint(5, 5), button: .left, count: 1), .click(at: nil, button: .left, count: 2),
                       .drag(from: ActionPoint(1, 1), to: ActionPoint(9, 9)), .scroll(dy: 2, dx: 0, at: ActionPoint(5, 5)),
                       .hold(.mouse(.left))] {
        #expect(policy.review(cmd(c), context: overPrompt) == .block(reason: reason), "\(c)")
    }
    // The element there may name the prompt in another case.
    let shouting = ActionContext(frontmostBundleID: "com.apple.TextEdit", pointerOwnerBundleIDs: ["com.apple.TextEdit", "COM.APPLE.SECURITYAGENT"])
    #expect(policy.review(cmd(.click(at: ActionPoint(5, 5), button: .left, count: 1)), context: shouting) == .block(reason: reason))
    #expect(policy.review(cmd(.move(to: ActionPoint(5, 5), speed: nil)), context: overPrompt) == .allow, "moving the pointer acts on nothing")
    #expect(policy.review(cmd(.release(.all)), context: overPrompt) == .allow, "letting go is always allowed")
}

@Test func pointerInputElsewhereWhileAPromptIsUpStillRuns() {
    // A prompt in front, but the point is over another app's window.
    let elsewhere = ActionContext(frontmostBundleID: consent, pointerOwnerBundleIDs: ["com.apple.TextEdit"])
    #expect(policy.review(cmd(.click(at: ActionPoint(5, 5), button: .left, count: 1)), context: elsewhere) == .allow)
    // Nothing known under the point: the frontmost app stands in for it.
    #expect(policy.review(cmd(.click(at: ActionPoint(5, 5), button: .left, count: 1)), context: ActionContext(frontmostBundleID: consent))
            == .block(reason: reason))
}

@Test func keysAndTypingAreRefusedWhenThePromptHasTheFocus() {
    let focused = ActionContext(frontmostBundleID: "com.apple.TextEdit", keyboardOwnerBundleIDs: ["com.apple.SecurityAgent"])
    for c: Command in [.type("hunter2"), .typeDelta("h"), .key([KeyChord([], .named(.return))]), .key([KeyChord([], .named(.space))]),
                       .hold(.key(.named(.shift)))] {
        #expect(policy.review(cmd(c), context: focused) == .block(reason: reason), "\(c)")
    }
    // The prompt app in front gets the keys even if the focus cannot be read.
    #expect(policy.review(cmd(.type("x")), context: ActionContext(frontmostBundleID: "com.apple.coreservices.uiagent")) == .block(reason: reason))
    // A prompt's window under the pointer does not stop typing into the focused field elsewhere.
    let typingElsewhere = ActionContext(frontmostBundleID: "com.apple.TextEdit", pointerOwnerBundleIDs: [consent],
                                        keyboardOwnerBundleIDs: ["com.apple.TextEdit"])
    #expect(policy.review(cmd(.type("hello")), context: typingElsewhere) == .allow)
}

@Test func thePromptRuleComesBeforeTheOthers() {
    // Not "protected", not a confirmation: the run pauses for the person.
    let ctx = ActionContext(frontmostBundleID: "com.apple.Terminal", targetAXTitle: "Allow", pointerOwnerBundleIDs: [consent])
    #expect(policy.review(cmd(.click(at: ActionPoint(5, 5), button: .left, count: 1)), context: ctx) == .block(reason: reason))
    // open-app never starts or fronts a prompt process.
    #expect(policy.review(cmd(.openApp("UserNotificationCenter")), context: ActionContext(frontmostBundleID: consent))
            == .block(reason: "\(consent) is protected; Second Hand does not operate it"))
}

@Test func thePromptListIsData() {
    var custom = DefaultSafetyPolicy(systemPromptBundleIDs: ["com.example.prompt"])
    #expect(custom.isSystemPrompt("com.example.prompt") && !custom.isSystemPrompt(consent))
    custom.systemPromptBundleIDs = []
    #expect(custom.review(cmd(.click(at: ActionPoint(5, 5), button: .left, count: 1)),
                          context: ActionContext(pointerOwnerBundleIDs: ["com.example.prompt"])) == .allow)
}
