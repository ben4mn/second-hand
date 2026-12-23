import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandSafety

// Asking less (phase 10): a Return in a field that picks or searches is not a send, and the
// user's own words for the request that runs can approve what the policy would ask about.

private func cmd(_ c: Command) -> ParsedCommand { ParsedCommand(seq: 1, frame: FrameID(3), sourceLine: "", command: c) }
private let enter = cmd(.key([KeyChord([], .named(.return))]))
private let cmdEnter = cmd(.key([KeyChord(.cmd, .named(.return))]))
private let click = cmd(.click(at: ActionPoint(10, 10), button: .left, count: 1))
private let slack = "com.tinyspeck.slackmacgap"
private let sendInSlack = SafetyVerdict.confirm(reason: "This would send what is typed in Slack.")

// MARK: - Change 1: Return where the focus picks or searches

@Test func returnInAChatAppsRecipientPickerIsNotASend() {
    let policy = DefaultSafetyPolicy()
    // The owner's test: a chat app's "New message" view, keyboard focus in the "To:" combo box,
    // and `key return` to pick the recipient.
    let to = FocusFacts(bundleID: slack, role: "AXComboBox", title: "To:")
    let context = ActionContext(frontmostBundleID: slack, targetAXTitle: "To:", targetAXRole: "AXComboBox")
    #expect(policy.review(enter, context: context, focus: to) == .allow)
    #expect(policy.review(cmd(.type("Clay\n")), context: context, focus: to) == .allow, "a line break in typed text is the same")
    #expect(policy.review(enter, context: context) == .allow, "without focus facts the context's role decides")
    #expect(policy.review(cmdEnter, context: context, focus: to) == .allow, "with a modifier too")
}

@Test func returnInASearchFieldIsNotASend() {
    let policy = DefaultSafetyPolicy()
    let context = ActionContext(frontmostBundleID: slack)
    let bySubrole = FocusFacts(bundleID: slack, role: "AXTextField", subrole: "AXSearchField", placeholder: "Search")
    #expect(policy.review(enter, context: context, focus: bySubrole) == .allow)
    let byRole = FocusFacts(bundleID: slack, role: "AXSearchField")
    #expect(policy.review(enter, context: context, focus: byRole) == .allow)
    let chrome = ActionContext(frontmostBundleID: "com.google.Chrome")
    let webSearch = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextField", subrole: "AXSearchField", placeholder: "Search messages")
    #expect(policy.review(cmdEnter, context: chrome, focus: webSearch) == .allow, "Command+Return in a browser's search box")
    let webPicker = FocusFacts(bundleID: "com.google.Chrome", role: "AXComboBox", placeholder: "Send to")
    #expect(policy.review(cmdEnter, context: chrome, focus: webPicker) == .allow, "a web chat's recipient picker")
}

@Test func theComposerStillAsks() {
    let policy = DefaultSafetyPolicy()
    let context = ActionContext(frontmostBundleID: slack)
    #expect(policy.review(enter, context: context, focus: FocusFacts(bundleID: slack, role: "AXTextArea")) == sendInSlack)
    #expect(policy.review(cmd(.type("see you at 5\n")), context: context, focus: FocusFacts(bundleID: slack, role: "AXTextArea")) == sendInSlack)
    // A plain text field, a group and an unknown role of a chat app still count (the safe side).
    #expect(policy.review(enter, context: context, focus: FocusFacts(bundleID: slack, role: "AXTextField")) == sendInSlack)
    #expect(policy.review(enter, context: context, focus: FocusFacts(bundleID: slack, role: "AXGroup")) == sendInSlack)
    #expect(policy.review(enter, context: context, focus: FocusFacts(bundleID: slack)) == sendInSlack)
    // A subrole that is not a search field changes nothing.
    #expect(policy.review(enter, context: context, focus: FocusFacts(bundleID: slack, role: "AXTextField", subrole: "AXUnknown")) == sendInSlack)
    // The multi-line box of a web chat.
    let web = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", placeholder: "Write a message")
    #expect(policy.review(enter, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: web)
            == .confirm(reason: "This would send what is typed in Chrome."))
    #expect(policy.review(enter, context: ActionContext(frontmostBundleID: "com.apple.mail", targetAXRole: "AXTextArea"))
            == .confirm(reason: "This would send what is typed in Mail."))
}

// MARK: - Change 2: the words of the request

private let matcher = RequestApprovalMatcher()

private func kinds(_ text: String) -> Set<RiskCategory> { matcher.kinds(in: RequestWords(text)) }

@Test func requestPhrasingsApproveTheKindsTheyAskFor() {
    let table: [(String, Set<RiskCategory>)] = [
        // Approvals.
        ("send Clay a message saying hi", [.send]),
        ("message Clay that I'm late", [.send]),
        ("reply to Rebecca saying thanks", [.send]),
        ("write a note and post it", [.send, .publish]),
        ("delete the three screenshots on the desktop", [.delete]),
        ("tell Sam I'm on my way", [.send]),
        ("Text Sam I'm running late", [.send]),
        ("email Pat the agenda", [.send]),
        ("open Slack and message Clay hi", [.send]),
        ("open Slack, then DM Clay", [.send]),
        ("Open the doc. Ping the team about it", [.send]),
        ("let Sam know I'm late", [.send]),
        ("let the whole team know we shipped", [.send]),
        ("forward the invoice email to Pat", [.send]),
        ("forward this to Sam", [.send]),
        ("open Mail and forward this to Sam", [.send]),
        ("please notify the team that the build is green", [.send]),
        ("ask Clay if he is free at 3", [.send]),
        ("publish the draft", [.publish]),
        ("submit the comment", [.send, .publish]),
        ("resend the invite", [.send]),
        ("respond to the thread with a thumbs up", [.send]),
        ("remove the old backups from the folder", [.delete]),
        ("trash the screenshots", [.delete]),
        ("erase the whiteboard", [.delete]),
        ("discard my changes", [.delete]),
        ("send it without asking", [.send]),
        ("SEND CLAY THE FILE", [.send]),
        ("Can you reply to Sam", [.send]),
        // Not approvals.
        ("open the message from Clay", []),
        ("draft a reply to Clay", []),
        ("type a reply but don't send it", []),
        ("type a reply but do not send it", []),
        ("type it but don\u{2019}t send it", []),
        ("show me before you send it", []),
        ("search for Clay", []),
        ("pay the invoice", []),
        ("open Slack", []),
        ("read my email", []),
        ("never delete anything", []),
        ("make the text bigger", []),
        ("open mail", []),
        ("Message from Clay: read it to me", []),
        ("find Clay's reply", []),
        ("check if Clay sent the file", []),
        ("ask me before you send it", []),
        ("let me know when it is done", []),
        ("no need to send anything yet", []),
        ("wait, dont post it", []),
        ("empty the trash", []),
        ("open the sender's profile", []),
        // "forward" counts only at the start of the request or of a clause.
        ("move forward one slide", []),
        ("go forward a page", []),
        ("fast forward the video", []),
    ]
    for (text, expected) in table {
        #expect(kinds(text) == expected, "\(text)")
    }
    #expect(table.count >= 25)
}

@Test func clauseVerbsCountOnlyAtTheStartOfTheRequestOrOfAClause() {
    #expect(kinds("message Clay") == [.send])
    #expect(kinds("open Slack and message Clay") == [.send])
    #expect(kinds("open Slack then message Clay") == [.send])
    #expect(kinds("open Slack, message Clay") == [.send])
    #expect(kinds("open Slack. message Clay") == [.send])
    #expect(kinds("open the message Clay sent").isEmpty, "a noun after a verb")
    #expect(kinds("read the text").isEmpty)
    #expect(kinds("copy text from the page").isEmpty, "not at the start of a clause")
    #expect(kinds("let Sam and Clay know") == [.send], "let, up to three words, know")
    #expect(kinds("let Sam Clay and Pat know").isEmpty, "four words is not the phrase")
}

@Test func aRequestApprovesOnlyTheKindItAsksFor() {
    let send = RequestWords("send Clay a message saying hi")
    #expect(matcher.approves(.send, in: send))
    #expect(!matcher.approves(.delete, in: send), "a send request does not approve a delete")
    #expect(!matcher.approves(.publish, in: send))
    let delete = RequestWords("delete the three screenshots on the desktop")
    #expect(matcher.approves(.delete, in: delete) && !matcher.approves(.send, in: delete))
    #expect(!matcher.approves(.payment, in: RequestWords("pay the invoice")))
    #expect(!matcher.approves(.transfer, in: RequestWords("send the money to Sam")))
    // A list that names such a verb still cannot approve a payment or a transfer.
    var lang = RequestApprovalLanguage.english
    lang.verbs["pay"] = [.payment]
    lang.verbs["wire"] = [.transfer]
    let custom = RequestApprovalMatcher(languages: [lang])
    #expect(!custom.approves(.payment, in: RequestWords("pay the invoice")))
    #expect(!custom.approves(.transfer, in: RequestWords("wire Sam the money")))
    #expect(RequestApprovalMatcher.approvableKinds == [.send, .delete, .publish])
}

@Test func eachPartOfTheRequestIsReadOnItsOwn() {
    // The request, then what the user added by voice: each part starts a clause.
    #expect(matcher.kinds(in: RequestWords(["open Slack", "message Clay that I'm late"])) == [.send])
    #expect(matcher.kinds(in: RequestWords(["open Slack and don't", "send it"])) == [.send], "a negation does not reach into the next part")
    #expect(matcher.kinds(in: RequestWords(["open Slack", "but don't send it"])).isEmpty)
    #expect(matcher.kinds(in: RequestWords([])).isEmpty)
}

// MARK: - The policy with the request

@Test func theRequestApprovesASendInAChatComposer() {
    let policy = DefaultSafetyPolicy()
    let composer = FocusFacts(bundleID: slack, role: "AXTextArea")
    let ctx = ActionContext(frontmostBundleID: slack, targetAXRole: "AXTextArea")
    #expect(policy.review(enter, context: ctx, focus: composer, request: RequestWords("send Clay a message saying hi")) == .allowedByRequest)
    #expect(policy.review(cmd(.type("hi\n")), context: ctx, focus: composer, request: RequestWords("message Clay that I'm late")) == .allowedByRequest)
    #expect(policy.review(enter, context: ctx, focus: composer, request: nil) == sendInSlack, "no words: it asks")
    #expect(policy.review(enter, context: ctx, focus: composer, request: RequestWords("open Slack")) == sendInSlack)
    #expect(policy.review(enter, context: ctx, focus: composer, request: RequestWords("delete the screenshots")) == sendInSlack,
            "a delete request does not approve a send")
    #expect(policy.review(enter, context: ctx, focus: composer, request: RequestWords(["open Slack", "and send it to Clay"])) == .allowedByRequest,
            "words the user added while it ran")
    // The review without the request is the one it always was.
    #expect(policy.review(enter, context: ctx, focus: composer) == sendInSlack)
    let web = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", placeholder: "Write a message")
    #expect(policy.review(enter, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: web,
                          request: RequestWords("reply to Rebecca saying thanks")) == .allowedByRequest)
}

@Test func theRequestApprovesRiskyControlsOfItsKind() {
    let policy = DefaultSafetyPolicy()
    let trash = ActionContext(frontmostBundleID: "com.apple.finder", targetAXTitle: "Move to Trash", targetAXRole: "AXMenuItem")
    #expect(policy.review(click, context: trash, focus: nil, request: RequestWords("delete the three screenshots on the desktop")) == .allowedByRequest)
    #expect(policy.review(click, context: trash, focus: nil, request: RequestWords("send it")) == .confirm(reason: "\"Move to Trash\" looks like it will delete something"))
    let publish = ActionContext(frontmostBundleID: "com.google.Chrome", targetAXTitle: "Publish", targetAXRole: "AXButton")
    #expect(policy.review(click, context: publish, focus: nil, request: RequestWords("write a note and post it")) == .allowedByRequest)
    #expect(policy.review(enter, context: publish, focus: nil, request: RequestWords("publish the draft")) == .allowedByRequest, "Return on the button")
    let replyAll = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Reply All", targetAXRole: "AXButton")
    #expect(policy.review(click, context: replyAll, focus: nil, request: RequestWords("reply to Rebecca saying thanks")) == .allowedByRequest)
}

@Test func paymentsTransfersCredentialsAndBlocksAreNeverApproved() {
    let policy = DefaultSafetyPolicy()
    let pay = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXTitle: "Pay now", targetAXRole: "AXButton")
    #expect(policy.review(click, context: pay, focus: nil, request: RequestWords("pay the invoice")) == .confirm(reason: "\"Pay now\" looks like it will spend money"))
    #expect(policy.review(click, context: pay, focus: nil, request: RequestWords("send it, post it and delete the draft")) != .allowedByRequest)
    // "Send money" holds a send word and a transfer phrase: the transfer decides.
    let sendMoney = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXTitle: "Send money", targetAXRole: "AXButton")
    let money = policy.review(click, context: sendMoney, focus: nil, request: RequestWords("send Sam the money"))
    #expect(money != .allowedByRequest, "\(money)")
    #expect(money != .allow, "\(money)")
    // Text that looks like a credential, typed with a line break in a chat composer.
    let ctx = ActionContext(frontmostBundleID: slack, targetAXRole: "AXTextArea")
    let secret = cmd(.type("Xy7#kLm9q!\n"))
    #expect(policy.review(secret, context: ctx, focus: nil, request: RequestWords("send Clay the code")) == .confirm(reason: "The text looks like a password or key"))
    // Blocks stay blocks.
    let terminal = ActionContext(frontmostBundleID: "com.apple.Terminal")
    #expect(policy.review(cmd(.type("rm x\n")), context: terminal, focus: nil, request: RequestWords("delete the file"))
            == .block(reason: "com.apple.Terminal is protected; Second Hand does not operate it"))
    let password = ActionContext(frontmostBundleID: slack, targetAXRole: "AXSecureTextField", targetIsSecureTextField: true)
    #expect(policy.review(cmd(.type("hunter\n")), context: password, focus: nil, request: RequestWords("send it"))
            == .block(reason: "Second Hand never types into password fields"))
}

@Test func otherPoliciesIgnoreTheRequest() {
    struct AsksAlways: SafetyPolicy {
        func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict { .confirm(reason: "always") }
    }
    #expect(AsksAlways().review(enter, context: ActionContext(), focus: nil, request: RequestWords("send it")) == .confirm(reason: "always"))
}

@Test func theAuditLineCarriesTheFixedReasonNeverTheRequest() {
    #expect(SafetyVerdict.requestApprovedReason == "The request asked for this.")
    let record = AuditRecord(session: "s", command: enter, verdict: .allowedByRequest, context: nil, receipt: nil)
    #expect(record.verdict == "allow")
    #expect(record.reason == "The request asked for this.")
}

@Test func riskyTitlesReportEveryMatch() {
    let m = RiskyWordMatcher()
    let found = Set(m.matches("Send money").map { $0.category })
    #expect(found == [.send, .transfer])
    #expect(m.matches("Save").isEmpty)
}

// MARK: - A click that names the control

@Test func aClickThatNamesTheControlIsApprovedByTheRequest() {
    let policy = DefaultSafetyPolicy()
    let send = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")
    let delete = ActionContext(frontmostBundleID: "com.apple.finder", targetAXTitle: "Delete", targetAXRole: "AXButton")
    let asksSend = DefaultSafetyPolicy().review(click, context: send, focus: nil, request: nil)
    #expect(asksSend != .allowedByRequest, "without words it asks")
    for words in ["click the send button", "Click on the Send button.", "tap send", "select the send button now", "please choose Send",
                  "hit the send button and close the window"] {
        #expect(policy.review(click, context: send, focus: nil, request: RequestWords(words)) == .allowedByRequest, "\(words)")
    }
    #expect(policy.review(click, context: delete, focus: nil, request: RequestWords("press the Delete button")) == .allowedByRequest)
    for words in ["don't click the send button", "never press the send button", "click the blue button", "click the sender button",
                  "click the send money button", "look at the send button", "click the send"] {
        let verdict = policy.review(click, context: send, focus: nil, request: RequestWords(words))
        if words == "click the send" {
            #expect(verdict == .allowedByRequest, "\(words): the title, at the end")
        } else {
            #expect(verdict == asksSend, "\(words)")
        }
    }
    #expect(policy.review(click, context: send, focus: nil, request: RequestWords(["open Mail", "and click the send button"])) == .allowedByRequest,
            "words added while it ran")
}

@Test func namingAControlNeverApprovesAPaymentATransferOrANonClick() {
    let policy = DefaultSafetyPolicy()
    let sendMoney = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXTitle: "Send money", targetAXRole: "AXButton")
    #expect(policy.review(click, context: sendMoney, focus: nil, request: RequestWords("click the send money button")) != .allowedByRequest,
            "a transfer always asks")
    let pay = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXTitle: "Pay now", targetAXRole: "AXButton")
    #expect(policy.review(click, context: pay, focus: nil, request: RequestWords("click the pay now button")) != .allowedByRequest)
    let send = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")
    #expect(policy.review(enter, context: send, focus: nil, request: RequestWords("click the send button")) != .allowedByRequest,
            "only a click: Return on it is not named")
}

// MARK: - Negation anywhere before the verb, retraction anywhere after it

@Test func aNegationAnywhereBeforeTheVerbInItsClauseTakesItBack() {
    let m = RequestApprovalMatcher()
    for words in ["do not under any circumstances send it", "never ever in a million years send the report",
                  "no matter what happens send it", "you should not, in my view, ... no"] {
        #expect(m.kinds(in: RequestWords(words)).isEmpty, "\(words)")
    }
    #expect(m.kinds(in: RequestWords("don't open the old one, send the new one")) == [.send], "a comma ends the clause the negation is in")
    #expect(m.kinds(in: RequestWords("don't open the old one but send the new one")) == [.send], "and so does but")
}

@Test func aRetractionAnywhereAfterTheVerbTakesItBack() {
    let m = RequestApprovalMatcher()
    for words in ["send it, no wait, don't", "send it now, actually no", "send the report and then stop", "delete them, never mind",
                  "post it, not yet", "send it, cancel that", "send it, do not", "send it but never mind"] {
        #expect(m.kinds(in: RequestWords(words)).isEmpty, "\(words)")
    }
    #expect(m.kinds(in: RequestWords(["send it", "no wait"])).isEmpty, "words added while it ran retract it too")
    #expect(m.kinds(in: RequestWords("send it and close the window")) == [.send])
}

@Test func theNamedControlRuleReadsNegationTheSameWay() {
    let policy = DefaultSafetyPolicy()
    let send = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")
    let asks = policy.review(click, context: send, focus: nil, request: nil)
    for words in ["do not under any circumstances click the send button", "click the send button, no wait, don't",
                  "click the send button and then stop", "whatever happens never click the send button"] {
        #expect(policy.review(click, context: send, focus: nil, request: RequestWords(words)) == asks, "\(words)")
    }
    #expect(policy.review(click, context: send, focus: nil, request: RequestWords("click the send button")) == .allowedByRequest)
}
