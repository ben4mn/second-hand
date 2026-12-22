import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandSafety

@Test func moduleName() {
    #expect(SecondHandSafety.moduleName == "SecondHandSafety")
}

private func cmd(_ c: Command, seq: Int = 1) -> ParsedCommand { ParsedCommand(seq: seq, frame: FrameID(3), sourceLine: "", command: c) }
private let policy = DefaultSafetyPolicy()
private let click = cmd(.click(at: ActionPoint(10, 10), button: .left, count: 1))
private let enter = cmd(.key([KeyChord([], .named(.return))]))

private func isConfirm(_ v: SafetyVerdict) -> Bool { if case .confirm = v { true } else { false } }
private func isBlock(_ v: SafetyVerdict) -> Bool { if case .block = v { true } else { false } }

// MARK: - Protected apps

@Test(arguments: ["com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password", "com.bitwarden.desktop",
                  "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass", "com.apple.Terminal", "com.googlecode.iterm2",
                  "dev.warp.Warp-Stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "com.github.wez.wezterm"])
func protectedAppsAreBlocked(_ bundle: String) {
    let ctx = ActionContext(frontmostBundleID: bundle)
    #expect(policy.review(click, context: ctx) == .block(reason: "\(bundle) is protected; Second Hand does not operate it"))
    #expect(isBlock(policy.review(cmd(.type("ls")), context: ctx)))
    #expect(policy.review(cmd(.release(.all)), context: ctx) == .allow, "letting go is always allowed")
    #expect(policy.review(cmd(.say("hi")), context: ctx) == .allow, "non-input commands are not reviewed")
}

@Test func settingsPrivacyPanesAreBlockedButOtherPanesAreNot() {
    let privacy = ActionContext(frontmostBundleID: "com.apple.systempreferences", targetAXTitle: "Screen & System Audio Recording")
    #expect(policy.review(click, context: privacy) == .block(reason: "System Settings privacy and security panes are protected"))
    let wallpaper = ActionContext(frontmostBundleID: "com.apple.systempreferences", targetAXTitle: "Wallpaper")
    #expect(policy.review(click, context: wallpaper) == .allow)
    #expect(policy.review(click, context: ActionContext(frontmostBundleID: "com.apple.Settings")) == .allow)
}

// MARK: - Secure fields

@Test func neverTypesIntoPasswordFields() {
    let flagged = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXRole: "AXTextField", targetIsSecureTextField: true)
    let byRole = ActionContext(frontmostBundleID: "com.apple.Safari", targetAXRole: "AXSecureTextField")
    for ctx in [flagged, byRole] {
        #expect(policy.review(cmd(.type("hunter2")), context: ctx) == .block(reason: "Second Hand never types into password fields"))
        #expect(isBlock(policy.review(cmd(.typeDelta("h")), context: ctx)))
        #expect(isBlock(policy.review(cmd(.key([KeyChord([], .character("a"))])), context: ctx)))
        #expect(isBlock(policy.review(cmd(.key([KeyChord(.shift, .character("a"))])), context: ctx)))
        #expect(policy.review(cmd(.key([KeyChord(.cmd, .character("a"))])), context: ctx) == .allow, "shortcuts are not typing")
        #expect(policy.review(cmd(.key([KeyChord([], .named(.tab))])), context: ctx) == .block(reason: "Second Hand never types into password fields"))
        #expect(isBlock(policy.review(cmd(.hold(.key(.character("x")))), context: ctx)))
        #expect(policy.review(cmd(.hold(.key(.named(.shift)))), context: ctx) == .allow)
        #expect(policy.review(click, context: ctx) == .allow, "clicking a password field is fine")
    }
    #expect(policy.review(cmd(.type("hello")), context: ActionContext(targetAXRole: "AXTextField")) == .allow)
}

// MARK: - Risky titles

@Test(arguments: ["Send", "SEND NOW", "Delete", "Remove", "Erase Disk", "Pay", "Buy now", "Purchase", "Post", "Publish",
                  "Submit order", "Transfer", "Move to Trash", "Senden", "Envoyer", "Enviar", "Löschen", "Supprimer", "Eliminar",
                  "Kaufen", "Zahlungspflichtig bestellen", "Acheter", "Comprar", "Veröffentlichen", "Überweisen",
                  "送信", "削除", "购买", "发送", "삭제", "Отправить", "Удалить", "Ｓｅｎｄ"])
func riskyTitlesNeedConfirmation(_ title: String) {
    let ctx = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: title)
    #expect(isConfirm(policy.review(click, context: ctx)), "\(title)")
    #expect(isConfirm(policy.review(enter, context: ctx)), "\(title)")
    #expect(isConfirm(policy.review(cmd(.key([KeyChord([], .named(.space))])), context: ctx)))
}

@Test(arguments: ["Postpone", "Sender", "Payment history", "Removed items", "Wireless", "Postal code", "Transferable skills", "Save", ""])
func harmlessTitlesPass(_ title: String) {
    let ctx = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: title)
    #expect(policy.review(click, context: ctx) == .allow, "\(title)")
}

/// Regression (Proving Ground form): ticking "Subscribe to the newsletter" was held for
/// confirmation as a payment, and the run could not finish. Only payment words are exempt.
@Test func onlyPaymentWordsAreExemptOnToggles() {
    for role in ["AXCheckBox", "AXRadioButton"] {
        let ctx = ActionContext(frontmostBundleID: "com.example.app", targetAXTitle: "Subscribe to the newsletter", targetAXRole: role)
        #expect(policy.review(click, context: ctx) == .allow, "\(role)")
        for title in ["Delete messages automatically", "Send usage data", "Publish to the web"] {
            let risky = ActionContext(frontmostBundleID: "com.example.app", targetAXTitle: title, targetAXRole: role)
            #expect(isConfirm(policy.review(click, context: risky)), "\(role) \(title)")
        }
    }
    let button = ActionContext(frontmostBundleID: "com.example.app", targetAXTitle: "Subscribe", targetAXRole: "AXButton")
    #expect(isConfirm(policy.review(click, context: button)), "a Subscribe button still needs confirmation")
    let delete = ActionContext(frontmostBundleID: "com.example.app", targetAXTitle: "Delete All", targetAXRole: "AXButton")
    #expect(isConfirm(policy.review(click, context: delete)))
}

@Test func confirmationReasonNamesTheConsequence() {
    let m = RiskyWordMatcher()
    #expect(m.match("Pay $20")?.category == .payment)
    #expect(m.match("Send money")?.category != nil)
    #expect(m.match("Reply All")?.category == .send)
    for c in RiskCategory.allCases { #expect(!DefaultSafetyPolicy.verb(c).isEmpty) }
    let v = policy.review(click, context: ActionContext(targetAXTitle: "Delete"))
    #expect(v == .confirm(reason: "\"Delete\" looks like it will delete something"))
    #expect(policy.review(cmd(.key([KeyChord([], .character("d"))])), context: ActionContext(targetAXTitle: "Delete")) == .allow,
            "only activation keys confirm")
    #expect(RiskyWordMatcher(words: ["zap": .delete]).match("Zap it")?.word == "zap")
}

@Test func customPolicyLists() {
    let p = DefaultSafetyPolicy(blockedBundleIDs: ["com.example.vault"], protectedSettingsWords: [])
    #expect(isBlock(p.review(click, context: ActionContext(frontmostBundleID: "com.example.vault"))))
    #expect(p.review(click, context: ActionContext(frontmostBundleID: "com.apple.keychainaccess")) == .allow, "the custom list replaces the defaults")
    // Terminals come from `terminalApps` (one list), so they stay protected with a custom blocked list.
    #expect(isBlock(p.review(click, context: ActionContext(frontmostBundleID: "com.apple.Terminal"))))
    var noTerminals = p
    noTerminals.terminalApps = [:]
    #expect(noTerminals.review(click, context: ActionContext(frontmostBundleID: "com.apple.Terminal")) == .allow)
}

// MARK: - Credentials

@Test(arguments: ["sk-ant-api03-abcdefghijklmnopqrstuv", "sk-proj-ABCDEFGHIJKLMNOP1234", "AIzaSyA1234567890abcdefghijklmnopqrstu",
                  "ghp_abcdefghijklmnopqrstuvwxyz0123456789", "xoxb-1234567890-abcdef", "AKIAABCDEFGHIJKLMNOP",
                  "-----BEGIN RSA PRIVATE KEY-----", "eyJhbGciOiJIUzI1.eyJzdWIiOiIxMjM0.sig", "password: hunter2", "API_KEY=abc",
                  "Tr0ub4dor&3", "my pass is X9#kLm2$qq", "aB3dE5gH7jK9mN1pQ3sT5vW7"])
func credentialsAreDetected(_ text: String) {
    #expect(CredentialDetector.looksLikeCredential(text), "\(text)")
}

@Test(arguments: ["hello world", "Groceries: milk, eggs", "https://example.com/Path?x=1&Y=2", "ben@example.com",
                  "/Users/me/Documents/Report2026.pdf", "Meeting at 10:30 AM", "Short1!", "iPhone15Pro"])
func ordinaryTextIsNotACredential(_ text: String) {
    #expect(!CredentialDetector.looksLikeCredential(text), "\(text)")
}

@Test func credentialTypingNeedsConfirmation() {
    #expect(policy.review(cmd(.type("token: abc123")), context: ActionContext()) == .confirm(reason: "The text looks like a password or key"))
}

// MARK: - Execution gate

@Test func executionGateOnlyPassesBlocks() {
    let gate = ExecutionGate(policy: policy)
    #expect(gate.check(click, context: ActionContext(targetAXTitle: "Send")) == .allow, "confirmations were already answered")
    #expect(isBlock(gate.check(click, context: ActionContext(frontmostBundleID: "com.apple.Terminal"))))
    #expect(isBlock(gate.check(cmd(.typeDelta("x")), context: ActionContext(targetIsSecureTextField: true))))
}

// MARK: - Audit

@Test func auditRecordFromCommand() {
    let start = MonotonicInstant(nanoseconds: 1_000_000)
    let receipt = Receipt(seq: 4, outcome: .ok, startedAt: start, finishedAt: MonotonicInstant(nanoseconds: 3_500_000))
    let ctx = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Send", targetAXRole: "AXButton")
    let r = AuditRecord(session: "s1", command: cmd(.click(at: ActionPoint(5, 6), button: .left, count: 1), seq: 4),
                        verdict: .confirm(reason: "why"), context: ctx, receipt: receipt, time: Date(timeIntervalSince1970: 0))
    #expect(r.command == "click 5,6")
    #expect(r.category == "pointer")
    #expect(r.verdict == "confirm" && r.reason == "why")
    #expect(r.bundleID == "com.apple.mail" && r.targetTitle == "Send" && r.targetRole == "AXButton")
    #expect(r.outcome == "ok" && r.durationMs == 2.5 && r.frame == 3 && r.seq == 4)
    let blocked = AuditRecord(session: "s", command: click, verdict: .block(reason: "no"), context: nil, receipt: nil)
    #expect(blocked.verdict == "block" && blocked.outcome == nil && blocked.durationMs == nil)
    #expect(AuditRecord(session: "s", command: click, verdict: .allow, context: nil, receipt: nil).verdict == "allow")
    #expect(AuditRecord(session: "s", command: click, verdict: nil, context: nil, receipt: nil).verdict == nil)
}

@Test func auditRedactsCredentials() {
    #expect(AuditRecord.redactedLine(.type("sk-ant-api03-abcdefghijklmnopqrstuv")) == #"type "[redacted]""#)
    #expect(AuditRecord.redactedLine(.typeDelta("hello")) == #"type "hello""#)
    #expect(AuditRecord.redactedLine(.key([KeyChord(.cmd, .character("s"))])) == "key cmd+s")
}

@Test(.timeLimit(.minutes(1))) func auditLogWritesPrivateJSONLines() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sh-audit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = AuditLog(directory: dir)
    let day1 = Date(timeIntervalSince1970: 1_800_000_000)
    let day2 = day1.addingTimeInterval(86_400 * 2)
    await log.record(AuditRecord(time: day1, session: "a", seq: 1, frame: 1, command: "click 1,1", category: "pointer", verdict: "allow"))
    await log.record(AuditRecord(time: day1, session: "a", seq: 2, frame: nil, command: "type \"x\"", category: "keyboard"))
    await log.record(AuditRecord(time: day2, session: "a", seq: 3, frame: nil, command: "key return", category: "keyboard"))
    await log.close()

    let url1 = await log.fileURL(for: day1)
    let lines = try String(contentsOf: url1, encoding: .utf8).split(separator: "\n")
    #expect(lines.count == 2)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let first = try decoder.decode(AuditRecord.self, from: Data(lines[0].utf8))
    #expect(first.command == "click 1,1" && first.verdict == "allow")
    #expect(try String(contentsOf: await log.fileURL(for: day2), encoding: .utf8).contains("key return"))
    let perms = try FileManager.default.attributesOfItem(atPath: url1.path)[.posixPermissions] as? Int
    #expect(perms == 0o600)
    #expect(await log.failures == 0)

    // Appends after reopening.
    let again = AuditLog(directory: dir)
    await again.record(AuditRecord(time: day1, session: "b", seq: 9, frame: nil, command: "wait 1", category: "timing"))
    await again.close()
    #expect(try String(contentsOf: url1, encoding: .utf8).split(separator: "\n").count == 3)
    #expect(AuditLog.defaultDirectory.path.hasSuffix("Application Support/SecondHand/Audit"))
}

@Test(.timeLimit(.minutes(1))) func auditLogCountsFailuresInsteadOfThrowing() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "sh-audit-file-\(UUID().uuidString)")
    try Data("x".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let log = AuditLog(directory: file) // a file, not a directory
    await log.record(AuditRecord(session: "a", seq: 1, frame: nil, command: "click 1,1", category: "pointer"))
    #expect(await log.failures == 1)
}

// MARK: - Sending needs a yes

private func key(_ chords: [KeyChord]) -> ParsedCommand { ParsedCommand(seq: 1, frame: nil, sourceLine: "", command: .key(chords)) }
private func typing(_ t: String) -> ParsedCommand { ParsedCommand(seq: 1, frame: nil, sourceLine: "", command: .type(t)) }

@Test func returnInAMessagingAppsTextFieldIsASend() {
    let policy = DefaultSafetyPolicy()
    let slack = ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXTitle: "Message #general", targetAXRole: "AXTextArea")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: slack) == .confirm(reason: "This would send what is typed in Slack."))
    #expect(policy.review(key([KeyChord(.cmd, .named(.return))]), context: slack) == .confirm(reason: "This would send what is typed in Slack."))
    #expect(policy.review(key([KeyChord(.shift, .named(.return))]), context: slack) == .allow, "shift+return starts a new line")
    #expect(policy.review(typing("hi\nthere"), context: slack) == .confirm(reason: "This would send what is typed in Slack."), "a line break is a return")
    #expect(policy.review(typing("hi there"), context: slack) == .allow)
    let claude = ActionContext(frontmostBundleID: "com.anthropic.claudefordesktop", targetAXTitle: "Prompt", targetAXRole: "AXTextArea")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: claude) == .confirm(reason: "This would send what is typed in Claude."))
    let button = ActionContext(frontmostBundleID: "com.apple.mail", targetAXTitle: "Inbox", targetAXRole: "AXRow")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: button) == .allow, "not in a text field")
}

@Test func inABrowserOnlyAMessageBoxIsASend() {
    let policy = DefaultSafetyPolicy()
    let compose = ActionContext(frontmostBundleID: "com.google.Chrome", targetAXTitle: "Write a message", targetAXRole: "AXTextArea")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: compose) == .confirm(reason: "This would send what is typed in Chrome."))
    let search = ActionContext(frontmostBundleID: "com.google.Chrome", targetAXTitle: "Search", targetAXRole: "AXTextField")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: search) == .allow)
    let other = ActionContext(frontmostBundleID: "com.apple.TextEdit", targetAXRole: "AXTextArea")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: other) == .allow)
}

@Test func theMessagingListIsData() {
    var policy = DefaultSafetyPolicy()
    policy.messagingApps["com.example.chat"] = "Example Chat"
    let ctx = ActionContext(frontmostBundleID: "com.example.chat", targetAXRole: "AXTextField")
    #expect(policy.review(key([KeyChord([], .named(.return))]), context: ctx) == .confirm(reason: "This would send what is typed in Example Chat."))
}

// MARK: - Review 4, item F: the send rule's breadth

@Test func appFamiliesCoverOtherBuildsAndWebApps() {
    let table: [(listed: String, bundle: String, covered: Bool)] = [
        ("com.google.Chrome", "com.google.Chrome", true),
        ("com.google.Chrome", "com.google.Chrome.canary", true),
        ("com.google.Chrome", "com.google.Chrome.beta", true),
        ("com.google.Chrome", "com.google.Chrome.dev", true),
        ("com.google.Chrome", "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan", true),
        ("com.hnc.Discord", "com.hnc.DiscordPTB", true),
        ("com.hnc.Discord", "com.hnc.DiscordCanary", true),
        ("org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", true),
        ("com.apple.Safari", "com.apple.SafariTechnologyPreview", true),
        ("com.microsoft.teams", "com.microsoft.teams2", false), // listed on its own
        ("com.google.Chrome", "com.google.Chromex", false),
        ("com.apple.mail", "com.apple.mailbox", false),
        ("com.tinyspeck.slackmacgap", "com.tinyspeck.slackmacgap", true),
    ]
    for row in table {
        #expect(AppFamily.covers(row.listed, row.bundle) == row.covered, "\(row.listed) covers \(row.bundle)")
    }
    #expect(AppFamily.lookup("com.microsoft.teams2", in: DefaultSafetyPolicy.defaultMessagingApps) == "Microsoft Teams", "both generations")
    #expect(AppFamily.lookup("com.microsoft.teams", in: DefaultSafetyPolicy.defaultMessagingApps) == "Microsoft Teams")
}

@Test func theSendRuleCoversBoxesOfAnyRoleAndBrowserBoxesByTheirWords() {
    let policy = DefaultSafetyPolicy()
    let ret = key([KeyChord([], .named(.return))]), cmdRet = key([KeyChord(.cmd, .named(.return))])
    let send = { (app: String) in SafetyVerdict.confirm(reason: "This would send what is typed in \(app).") }
    // A listed app's box that reports role AXGroup, and an unknown role.
    let discordPTB = ActionContext(frontmostBundleID: "com.hnc.DiscordPTB", targetAXRole: "AXGroup")
    #expect(policy.review(ret, context: discordPTB) == send("Discord"))
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap")) == send("Slack"))
    // Browsers: Command+Return in anything that takes text.
    let canaryBox = ActionContext(frontmostBundleID: "com.google.Chrome.canary", targetAXRole: "AXGroup")
    #expect(policy.review(cmdRet, context: canaryBox) == send("Chrome"))
    let pwa = ActionContext(frontmostBundleID: "com.google.Chrome.app.abcdef", targetAXRole: "AXTextField")
    #expect(policy.review(cmdRet, context: pwa) == send("Chrome"), "a web app of the browser")
    // Plain Return: a multi-line box that says what it is, by description, placeholder or window title.
    let post = ActionContext(frontmostBundleID: "com.google.Chrome", targetAXRole: "AXTextArea", targetAXDescription: "Post text")
    #expect(policy.review(ret, context: post) == send("Chrome"))
    let placeholder = FocusFacts(bundleID: "com.google.Chrome", role: "AXGroup", placeholder: "Write a reply")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: placeholder) == send("Chrome"))
    let window = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", windowTitle: "general (Channel) - Slack")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: window) == send("Chrome"), "a messaging product in the window title")
    let search = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextField", placeholder: "Search or type a message")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: search) == .allow, "a single-line field")
    let doc = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", windowTitle: "Untitled document")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: doc) == .allow)
    // The focused element's own app counts, not only the one in front.
    let panel = FocusFacts(bundleID: "com.tinyspeck.slackmacgap", role: "AXTextArea")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.apple.finder"), focus: panel) == send("Slack"))
    // A line terminator other than \n, and keypad Enter's U+0003, in typed text.
    let slack = ActionContext(frontmostBundleID: "com.tinyspeck.slackmacgap", targetAXRole: "AXTextArea")
    #expect(policy.review(typing("hi\u{2028}"), context: slack) == send("Slack"))
    #expect(policy.review(typing("hi\u{03}"), context: slack) == send("Slack"))
}

@Test func messagingMailAndTerminalAppsAreKnown() {
    let policy = DefaultSafetyPolicy()
    #expect(policy.isMessagingOrTerminal("com.apple.mail") && policy.isMessagingOrTerminal("com.googlecode.iterm2"))
    #expect(policy.isMessagingOrTerminal("com.hnc.DiscordCanary"))
    #expect(!policy.isMessagingOrTerminal("com.apple.TextEdit"))
}


// MARK: - Review 5

@Test func onlyKnownDocumentEditorsKeepTypingAfterReturn() {
    let policy = DefaultSafetyPolicy()
    let table: [(String, Bool)] = [
        ("com.apple.TextEdit", true), ("com.apple.Notes", true), ("com.apple.Stickies", true), ("com.apple.iWork.Pages", true),
        ("com.microsoft.Word", true), ("com.barebones.bbedit", true), ("com.sublimetext.4", true), ("com.coteditor.CotEditor", true),
        ("md.obsidian", true), ("net.shinyfrog.bear", true), ("pro.writer.mac", true), ("com.ulyssesapp.mac", true),
        ("com.google.Chrome", false), ("com.apple.Safari", false), ("com.tinyspeck.slackmacgap", false), ("com.apple.Terminal", false),
        ("com.microsoft.VSCode", false), ("com.apple.dt.Xcode", false), ("com.example.chirp", false),
    ]
    for (bundle, editor) in table { #expect(policy.isDocumentEditor(bundle) == editor, "\(bundle)") }
}

@Test func moreChatAndMailAppsAreListed() {
    let policy = DefaultSafetyPolicy()
    let ret = key([KeyChord([], .named(.return))])
    for (bundle, name) in [("im.riot.app", "Element"), ("org.mozilla.thunderbird", "Thunderbird"), ("Mattermost.Desktop", "Mattermost"),
                           ("com.tencent.xinWeChat", "WeChat"), ("Cisco-Systems.Spark", "Webex")] {
        #expect(policy.review(ret, context: ActionContext(frontmostBundleID: bundle, targetAXRole: "AXTextArea"))
                == .confirm(reason: "This would send what is typed in \(name)."), "\(bundle)")
    }
}

@Test func sendWordsMatchWholeWords() {
    let policy = DefaultSafetyPolicy()
    let ret = key([KeyChord([], .named(.return))])
    let essay = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", windowTitle: "My Essay - Docs")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: essay) == .allow, "\"say\" is not in \"Essay\"")
    let messages = FocusFacts(bundleID: "com.google.Chrome", role: "AXTextArea", placeholder: "Messages")
    #expect(policy.review(ret, context: ActionContext(frontmostBundleID: "com.google.Chrome"), focus: messages) == .confirm(reason: "This would send what is typed in Chrome."))
    #expect(DefaultSafetyPolicy.hasWord("say", in: "What do you say?") && !DefaultSafetyPolicy.hasWord("say", in: "essay"))
}


// MARK: - Review 6: protected apps

@Test func protectedAppsMatchAsFamiliesIgnoringCase() {
    let policy = DefaultSafetyPolicy()
    let table: [(String, Bool)] = [
        ("com.apple.Terminal", true), ("COM.APPLE.TERMINAL", true), ("com.googlecode.iterm2.nightly", true), ("org.alacritty", true),
        ("co.zeit.hyper", true), ("org.tabby", true), ("com.apple.ScriptEditor2", true), ("com.apple.Automator", true),
        ("com.apple.installer", true), ("com.apple.loginwindow", true), ("com.1password.1password.beta", true),
        ("com.apple.calculator", false), ("com.apple.TerminalHelperX", false), ("com.example.automator", false),
    ]
    for (bundle, protected) in table { #expect(policy.isProtected(bundle) == protected, "\(bundle)") }
    let open = ParsedCommand(seq: 1, frame: nil, sourceLine: "", command: .openApp("x"))
    #expect(policy.review(open, context: ActionContext(frontmostBundleID: "com.googlecode.iterm2.nightly"))
            == .block(reason: "com.googlecode.iterm2.nightly is protected; Second Hand does not operate it"))
    let click = ParsedCommand(seq: 1, frame: nil, sourceLine: "", command: .click(at: nil, button: .left, count: 1))
    #expect(policy.review(click, context: ActionContext(frontmostBundleID: "org.alacritty")) == .block(reason: "org.alacritty is protected; Second Hand does not operate it"),
            "for every input, not only open-app")
}

@Test func everyTerminalIsProtectedFromOneList() {
    for bundle in DefaultSafetyPolicy.defaultTerminalApps.keys {
        #expect(DefaultSafetyPolicy.defaultBlockedBundleIDs.contains(bundle), "\(bundle)")
    }
    var policy = DefaultSafetyPolicy(blockedBundleIDs: [])
    policy.terminalApps["com.example.term"] = "Term"
    #expect(policy.isProtected("com.example.term"), "a terminal added to the list is protected at once")
}

// MARK: - The owner of the target, whatever the app in front says

/// Review 22 Dec: System Settings in front, a Second Hand panel holds key focus, so the app in
/// front reads as Second Hand; a click on the "Privacy & Security" row must still be refused,
/// because System Settings owns what the click reaches.
@Test func theSettingsPaneRuleGoesByTheOwnerOfTheTarget() {
    let policy = DefaultSafetyPolicy()
    let click = cmd(.click(at: ActionPoint(300, 200), button: .left, count: 1))
    let ownPanelInFront = ActionContext(frontmostBundleID: "com.secondhand.app", targetAXTitle: "Privacy & Security", targetAXRole: "AXRow",
                                        pointerOwnerBundleIDs: ["com.apple.systempreferences"], pointerTargetBundleIDs: ["com.apple.systempreferences"])
    #expect(policy.review(click, context: ownPanelInFront) == .block(reason: "System Settings privacy and security panes are protected"))
    // A pane hosted by its extension process counts too.
    var extensionOwned = ownPanelInFront
    extensionOwned.pointerTargetBundleIDs = ["com.apple.settings.PrivacySecurity.extension"]
    #expect(policy.review(click, context: extensionOwned) == .block(reason: "System Settings privacy and security panes are protected"))
    // Keys and typing go by the owner of the keyboard focus.
    let keys = ParsedCommand(seq: 1, frame: nil, sourceLine: "", command: .key([KeyChord([], .named(.space))]))
    let focusInSettings = ActionContext(frontmostBundleID: "com.secondhand.app", targetAXTitle: "Screen & System Audio Recording",
                                        keyboardOwnerBundleIDs: ["com.apple.systempreferences"], keyboardTargetBundleID: "com.apple.systempreferences")
    #expect(policy.review(keys, context: focusInSettings) == .block(reason: "System Settings privacy and security panes are protected"))
}

/// The same while our own panel holds key: a click on an ordinary app still runs.
@Test func aClickOnAnOrdinaryAppWhileOurPanelHoldsKeyStillRuns() {
    let policy = DefaultSafetyPolicy()
    let click = cmd(.click(at: ActionPoint(300, 200), button: .left, count: 1))
    let ordinary = ActionContext(frontmostBundleID: "com.secondhand.app", targetAXTitle: "Bold", targetAXRole: "AXButton",
                                 pointerOwnerBundleIDs: ["com.apple.TextEdit"], pointerTargetBundleIDs: ["com.apple.TextEdit"])
    #expect(policy.review(click, context: ordinary) == .allow)
    let wallpaper = ActionContext(frontmostBundleID: "com.secondhand.app", targetAXTitle: "Wallpaper",
                                  pointerOwnerBundleIDs: ["com.apple.systempreferences"], pointerTargetBundleIDs: ["com.apple.systempreferences"])
    #expect(policy.review(click, context: wallpaper) == .allow, "other Settings panes are not protected")
}

/// Protected apps already went by the target's owner (`protectedTarget`): kept, whatever the
/// app in front says.
@Test func aProtectedAppIsRefusedByTheOwnerOfTheTarget() {
    let policy = DefaultSafetyPolicy()
    let click = cmd(.click(at: ActionPoint(300, 200), button: .left, count: 1))
    let terminalUnderPointer = ActionContext(frontmostBundleID: "com.secondhand.app", pointerOwnerBundleIDs: ["com.apple.Terminal"],
                                             pointerTargetBundleIDs: ["com.apple.Terminal"])
    #expect(policy.review(click, context: terminalUnderPointer) == .block(reason: "com.apple.Terminal is protected; Second Hand does not operate it"))
    let typingIntoTerminal = ActionContext(frontmostBundleID: "com.secondhand.app", keyboardOwnerBundleIDs: ["com.apple.Terminal"],
                                           keyboardTargetBundleID: "com.apple.Terminal")
    #expect(policy.review(ParsedCommand(seq: 1, frame: nil, sourceLine: "", command: .type("ls")), context: typingIntoTerminal)
        == .block(reason: "com.apple.Terminal is protected; Second Hand does not operate it"))
}
