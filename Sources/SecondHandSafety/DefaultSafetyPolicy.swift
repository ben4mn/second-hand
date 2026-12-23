import Foundation
import SecondHandCore

/// The rule-based policy the agent uses by default. Pure and fast: it only looks at
/// the command and the `ActionContext` the loop already looked up.
///
/// - Blocks all input that would reach a macOS consent or authentication prompt
///   (`systemPromptBundleIDs`), by the owner of what is under the point or has keyboard
///   focus, not by the app in front: the person answers those prompts
///   (`systemPromptReason`; the loop pauses for them).
/// - Blocks all input into protected apps (password managers, Keychain Access,
///   terminals) and into System Settings privacy panes.
/// - Blocks typing into secure (password) text fields.
/// - Asks for confirmation before clicking or pressing Return on a control whose
///   title says send, delete, pay, buy, post, transfer and similar (a checkbox or
///   radio button with a payment word, such as "Subscribe", is not held), and before
///   typing text that looks like a credential.
/// - Asks for confirmation before a send: Return (alone or with Command, Control or
///   Option, not Shift alone), or typed text with a line break, while keyboard focus is
///   on an element that takes text in a messaging or mail app (`messagingApps`, matched as
///   app families: `AppFamily`), whatever its role. In a browser (`webMessagingApps`):
///   Command+Return (and Control or Option) in any element that takes text; plain Return
///   in a multi-line one whose title, description, placeholder or window title has a word
///   of `webMessagingWords` or the name of a listed messaging app. A field that picks or
///   searches is never a message box (`picksOrSearches`: a combo box such as a chat app's
///   "To:" picker, a search field by role or subrole): Return there picks or searches.
/// - With the user's own words for the request that runs (`review(_:context:focus:request:)`),
///   a confirmation of a send, a delete or a publish becomes `allowedByRequest` when the words
///   ask for that kind in plain terms (`requestApproval`). Never a payment, a transfer, text
///   that looks like a credential, or a block.
/// - `open-app` is refused for protected apps (the context names the app to open); it is
///   never a send and never needs a confirmation.
/// - Everything else is allowed. `release` is always allowed (letting go is safe).
public struct DefaultSafetyPolicy: SafetyPolicy {
    /// Apps the agent never operates.
    public var blockedBundleIDs: Set<String>
    /// System Settings bundle ids.
    public var settingsBundleIDs: Set<String>
    /// Words that mark a System Settings privacy pane in the target or window title.
    public var protectedSettingsWords: [String]
    public var riskyWords: RiskyWordMatcher
    /// Apps where Return in a text field sends a message, by bundle id, with the name shown
    /// in the confirmation. Data: the user's own additions can join it.
    public var messagingApps: [String: String]
    /// Apps (browsers) where it does only when the focused field's title or description
    /// says so (`webMessagingWords`).
    public var webMessagingApps: [String: String]
    public var webMessagingWords: [String]
    /// Terminal apps (bundle id: name). Return there runs a command.
    public var terminalApps: [String: String]
    /// Document editors (bundle id: name): the only apps where typing may go on after Return
    /// in a multi-line text area. Deliberately short; no apps with a built-in terminal or
    /// console (no code editors that run things).
    public var documentEditors: [String: String]
    /// The system processes that draw macOS consent and authentication prompts. Data.
    public var systemPromptBundleIDs: Set<String>
    /// Reads the user's own words for the request that runs (`RequestWords`).
    public var requestApproval: RequestApprovalMatcher

    public init(blockedBundleIDs: Set<String> = DefaultSafetyPolicy.defaultBlockedBundleIDs,
                settingsBundleIDs: Set<String> = ["com.apple.systempreferences", "com.apple.Settings", "com.apple.settings.PrivacySecurity.extension"],
                protectedSettingsWords: [String] = DefaultSafetyPolicy.defaultProtectedSettingsWords,
                riskyWords: RiskyWordMatcher = RiskyWordMatcher(),
                messagingApps: [String: String] = DefaultSafetyPolicy.defaultMessagingApps,
                webMessagingApps: [String: String] = DefaultSafetyPolicy.defaultWebMessagingApps,
                webMessagingWords: [String] = DefaultSafetyPolicy.defaultWebMessagingWords,
                terminalApps: [String: String] = DefaultSafetyPolicy.defaultTerminalApps,
                documentEditors: [String: String] = DefaultSafetyPolicy.defaultDocumentEditors,
                systemPromptBundleIDs: Set<String> = DefaultSafetyPolicy.defaultSystemPromptBundleIDs,
                requestApproval: RequestApprovalMatcher = RequestApprovalMatcher()) {
        self.systemPromptBundleIDs = systemPromptBundleIDs
        self.requestApproval = requestApproval
        self.blockedBundleIDs = blockedBundleIDs
        self.settingsBundleIDs = settingsBundleIDs
        self.protectedSettingsWords = protectedSettingsWords
        self.riskyWords = riskyWords
        self.messagingApps = messagingApps
        self.webMessagingApps = webMessagingApps
        self.webMessagingWords = webMessagingWords
        self.terminalApps = terminalApps
        self.documentEditors = documentEditors
    }

    /// Document editors (bundle id: name).
    public static let defaultDocumentEditors: [String: String] = [
        "com.apple.TextEdit": "TextEdit", "com.apple.Notes": "Notes", "com.apple.Stickies": "Stickies",
        "com.apple.iWork.Pages": "Pages", "com.microsoft.Word": "Microsoft Word", "com.barebones.bbedit": "BBEdit",
        "com.sublimetext": "Sublime Text", "com.coteditor.CotEditor": "CotEditor", "md.obsidian": "Obsidian",
        "net.shinyfrog.bear": "Bear", "pro.writer.mac": "iA Writer", "com.ulyssesapp.mac": "Ulysses", "com.soulmen.ulysses3": "Ulysses",
    ]

    /// True if `bundleID` is a document editor (or of one's family): there Return in a
    /// multi-line text area is a line break, not a commit.
    public func isDocumentEditor(_ bundleID: String) -> Bool {
        AppFamily.lookup(bundleID, in: documentEditors) != nil && !isMessagingOrTerminal(bundleID)
    }

    /// Terminals (bundle id: name).
    public static let defaultTerminalApps: [String: String] = [
        "com.apple.Terminal": "Terminal", "com.googlecode.iterm2": "iTerm2", "dev.warp.Warp-Stable": "Warp", "dev.warp.Warp": "Warp",
        "com.mitchellh.ghostty": "Ghostty", "net.kovidgoyal.kitty": "kitty", "org.alacritty": "Alacritty", "io.alacritty": "Alacritty",
        "com.github.wez.wezterm": "WezTerm", "co.zeit.hyper": "Hyper", "org.tabby": "Tabby",
    ]

    /// True if `bundleID` is a messaging, mail or terminal app (or of one's family): there
    /// Return commits (sends, runs) even in a multi-line box.
    public func isMessagingOrTerminal(_ bundleID: String) -> Bool {
        AppFamily.lookup(bundleID, in: messagingApps) != nil || AppFamily.lookup(bundleID, in: terminalApps) != nil
    }

    /// Messaging and mail apps (bundle id: name).
    public static let defaultMessagingApps: [String: String] = [
        "com.tinyspeck.slackmacgap": "Slack",
        "com.apple.MobileSMS": "Messages", "com.apple.iChat": "Messages",
        "com.apple.mail": "Mail",
        "com.microsoft.Outlook": "Outlook",
        "com.microsoft.teams2": "Microsoft Teams", "com.microsoft.teams": "Microsoft Teams",
        "com.hnc.Discord": "Discord",
        "net.whatsapp.WhatsApp": "WhatsApp", "desktop.WhatsApp": "WhatsApp",
        "ru.keepcoder.Telegram": "Telegram", "org.telegram.desktop": "Telegram",
        "org.whispersystems.signal-desktop": "Signal",
        "us.zoom.xos": "Zoom",
        "com.anthropic.claudefordesktop": "Claude",
        "com.openai.chat": "ChatGPT",
        "com.facebook.archon": "Messenger",
        "com.readdle.smartemail-Mac": "Spark", "com.readdle.SparkDesktop": "Spark", "com.superhuman.electron": "Superhuman",
        "im.riot.app": "Element", "org.mozilla.thunderbird": "Thunderbird", "Mattermost.Desktop": "Mattermost",
        "com.tencent.xinWeChat": "WeChat", "Cisco-Systems.Spark": "Webex", "com.webex.meetingmanager": "Webex",
        "com.skype.skype": "Skype", "com.viber.osx": "Viber", "jp.naver.line.mac": "LINE", "it.bloop.airmail2": "Airmail",
        "io.canarymail.mac": "Canary Mail", "com.mimestream.Mimestream": "Mimestream", "ch.protonmail.desktop": "Proton Mail",
        "chat.rocket": "Rocket.Chat", "org.zulip.zulip-electron": "Zulip", "com.automattic.beeper.desktop": "Beeper",
        "com.microsoft.Outlook.Mac": "Outlook", "com.tdesktop.Telegram": "Telegram",
    ]

    /// Browsers (bundle id: name).
    public static let defaultWebMessagingApps: [String: String] = [
        "com.apple.Safari": "Safari", "com.google.Chrome": "Chrome", "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Edge", "com.brave.Browser": "Brave", "company.thebrowser.Browser": "Arc",
        "com.operasoftware.Opera": "Opera", "com.vivaldi.Vivaldi": "Vivaldi",
    ]

    /// Words in a browser box's title, description, placeholder or window title that mark a
    /// message box.
    public static let defaultWebMessagingWords = ["message", "chat", "reply", "comment", "post", "tweet", "send", "compose", "write", "say"]

    /// AX roles of elements that never take typed text. Any other role, and an unknown one,
    /// counts as taking text (the safe side).
    static let nonTextRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton",
        "AXPopUpButton", "AXRow", "AXCell", "AXImage", "AXStaticText", "AXSlider", "AXTab", "AXTabGroup", "AXDisclosureTriangle",
        "AXList", "AXOutline", "AXTable", "AXScrollBar", "AXToolbar", "AXDockItem", "AXIncrementor", "AXColorWell",
    ]
    /// AX roles of single-line text fields.
    static let singleLineRoles: Set<String> = ["AXTextField", "AXSearchField", "AXComboBox", "AXSecureTextField"]
    /// AX roles and subroles of fields that pick or search: a combo box (a recipient picker,
    /// such as a chat app's "To:"), a search field (`NSSearchField` and web search boxes are
    /// `AXTextField` with the subrole `AXSearchField`). Return there picks or searches; it
    /// sends nothing.
    static let pickerRoles: Set<String> = ["AXComboBox", "AXSearchField"]
    static let pickerSubroles: Set<String> = ["AXSearchField"]

    /// True if the element with keyboard focus picks or searches (`pickerRoles`, `pickerSubroles`).
    static func picksOrSearches(role: String?, subrole: String?) -> Bool {
        role.map(pickerRoles.contains) == true || subrole.map(pickerSubroles.contains) == true
    }

    public func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        review(command, context: context, focus: nil)
    }

    /// Password managers, Keychain Access, script and automation tools, the installer, the
    /// login window, and every terminal (`defaultTerminalApps`: one list, so the two cannot
    /// drift). Matched as app families, ignoring case (`isProtected`).
    public static let defaultBlockedBundleIDs: Set<String> = Set([
        "com.apple.keychainaccess", "com.apple.Passwords",
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx", "com.agilebits.onepassword4",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.dashlane.Dashlane", "com.lastpass.LastPass",
        "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.installer", "com.apple.loginwindow",
    ]).union(defaultTerminalApps.keys)

    /// True if `bundleID` is a protected app or of one's family (ignoring case): one of
    /// `blockedBundleIDs`, or a terminal (`terminalApps`).
    public func isProtected(_ bundleID: String) -> Bool {
        blockedBundleIDs.contains { AppFamily.covers($0, bundleID) } || terminalApps.keys.contains { AppFamily.covers($0, bundleID) }
    }

    /// The system processes that draw macOS consent and authentication prompts. Each id was
    /// read from its bundle on macOS 26 (`defaults read <bundle>/Contents/Info
    /// CFBundleIdentifier`). Matched as app families, ignoring case (`isSystemPrompt`).
    public static let defaultSystemPromptBundleIDs: Set<String> = [
        "com.apple.UserNotificationCenter", // privacy and Automation consent ("... wants access to control ...")
        "com.apple.SecurityAgent", // password, administrator and keychain prompts
        "com.apple.authorizationhost", // runs the mechanisms of those prompts, beside SecurityAgent
        "com.apple.LocalAuthentication.UIAgent", // coreautha: Touch ID and password prompts
        "com.apple.LocalAuthenticationRemoteService", // Touch ID sheets shown for other apps
        "com.apple.coreservices.uiagent", // CoreServicesUIAgent: Gatekeeper ("downloaded from the Internet") and similar
        "com.apple.accessibility.universalAccessAuthWarn", // "would like to control this computer using accessibility features"
        "com.apple.CoreLocationAgent", // Location Services consent
        "com.apple.NetAuthAgent", // sign-in to a server (name and password)
        "com.apple.wifi.WiFiAgent", // a Wi-Fi network's password
        "com.apple.security.Keychain-Circle-Notification", // iCloud Keychain approval
    ]

    /// True if `bundleID` draws macOS consent or authentication prompts, or is of the family
    /// of one that does (ignoring case).
    public func isSystemPrompt(_ bundleID: String) -> Bool {
        systemPromptBundleIDs.contains { AppFamily.covers($0, bundleID) }
    }

    /// The protected app (`isProtected`) that owns what `command` reaches first, if any: for a
    /// click, drag, scroll or held button the app of the element at the point or of the
    /// topmost window holding it (`pointerTargetBundleIDs`; a protected window further down,
    /// under other windows, does not count, or nothing could be clicked while a terminal is
    /// open); for keys and typing the app of the focused element (`keyboardTargetBundleID`).
    /// Moving the pointer acts on nothing. Nil: none, or not known (the app in front decides).
    /// Who owns what `command` reaches: for a click, drag, scroll or held button the element at
    /// its point and the topmost window there; for keys and typing the element with keyboard
    /// focus. Empty when not known (and for moving the pointer, which acts on nothing).
    func targetOwners(_ command: Command, context: ActionContext) -> [String] {
        switch command.category {
        case .pointer:
            if case .move = command { return [] }
            return context.pointerTargetBundleIDs
        case .keyboard:
            return context.keyboardTargetBundleID.map { [$0] } ?? []
        default:
            return []
        }
    }

    func protectedTarget(_ command: Command, context: ActionContext) -> String? {
        switch command.category {
        case .pointer:
            if case .move = command { return nil }
            return context.pointerTargetBundleIDs.first(where: isProtected)
        case .keyboard:
            return context.keyboardTargetBundleID.flatMap { isProtected($0) ? $0 : nil }
        default:
            return nil
        }
    }

    /// The reason input that would reach such a prompt is blocked. The agent loop matches it
    /// to pause the run for the person (`AgentLoop.systemPromptMessage`).
    public static let systemPromptReason = "macOS is asking for a permission or a password here; only the user answers it"

    /// True if `command` would act on a consent or authentication prompt: a click, drag,
    /// scroll or held button where a prompt owns what is under its point (the app in front
    /// when that is not known); keys and typing where a prompt has keyboard focus or is the
    /// app in front. Moving the pointer acts on nothing.
    func reachesSystemPrompt(_ command: Command, context: ActionContext) -> Bool {
        let front = [context.frontmostBundleID].compactMap { $0 }
        let owners: [String]
        switch command.category {
        case .pointer:
            if case .move = command { return false }
            owners = context.pointerOwnerBundleIDs.isEmpty ? front : context.pointerOwnerBundleIDs
        case .keyboard:
            owners = context.keyboardOwnerBundleIDs + front
        default:
            return false
        }
        return owners.contains(where: isSystemPrompt)
    }

    public static let defaultProtectedSettingsWords = [
        "Privacy", "Security", "Accessibility", "Screen Recording", "Screen & System Audio Recording", "Input Monitoring",
        "Full Disk Access", "Automation", "Developer Tools", "Passwords", "Login Items", "FileVault", "Lockdown",
    ]

    public func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?) -> SafetyVerdict {
        review(command, context: context, focus: focus, request: nil)
    }

    /// The review with the user's own words for the request that runs: a confirmation whose
    /// kinds the words all ask for (`requestApproval`) is `allowedByRequest`. Without words,
    /// the verdict is the rules' own.
    public func review(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?, request: RequestWords?) -> SafetyVerdict {
        let found = judge(command, context: context, focus: focus)
        guard case .confirm = found.verdict, let request else { return found.verdict }
        if requestApproval.approves(found.kinds, in: request) { return .allowedByRequest }
        // "click the Send button": a click on the control the words name by its title.
        if case .click = command.command, let title = context.targetAXTitle,
           requestApproval.approvesClick(on: title, kinds: found.kinds, in: request) { return .allowedByRequest }
        return found.verdict
    }

    /// What the rules say, and for a confirmation the kinds of action it is about (empty: one
    /// no request can approve, such as text that looks like a credential).
    typealias Judged = (verdict: SafetyVerdict, kinds: Set<RiskCategory>)

    func judge(_ command: ParsedCommand, context: ActionContext, focus: FocusFacts?) -> Judged {
        let cmd = command.command
        if case .openApp = cmd {
            // The context names the app to open (the loop resolves the name first).
            if let bundle = context.frontmostBundleID, isProtected(bundle) || isSystemPrompt(bundle) {
                return (.block(reason: "\(bundle) is protected; Second Hand does not operate it"), [])
            }
            return (.allow, [])
        }
        guard cmd.isInput else { return (.allow, []) }
        if case .release = cmd { return (.allow, []) }
        // Before every other rule: such a prompt is answered by the person, never confirmed.
        if reachesSystemPrompt(cmd, context: context) { return (.block(reason: Self.systemPromptReason), []) }

        // The owner of what the input reaches, too: a protected app's window can be visible
        // beside or behind the app in front.
        if let owner = protectedTarget(cmd, context: context) {
            return (.block(reason: "\(owner) is protected; Second Hand does not operate it"), [])
        }
        if let bundle = context.frontmostBundleID, isProtected(bundle) {
            return (.block(reason: "\(bundle) is protected; Second Hand does not operate it"), [])
        }
        // System Settings' privacy and security panes: when Settings is the app in front, or owns
        // what the input reaches (the app in front can read as another app while a panel holds
        // key focus).
        let settingsOwned = ([context.frontmostBundleID] + targetOwners(cmd, context: context)).contains { $0.map(settingsBundleIDs.contains) == true }
        if settingsOwned, let title = context.targetAXTitle,
           protectedSettingsWords.contains(where: { title.localizedCaseInsensitiveContains($0) }) {
            return (.block(reason: "System Settings privacy and security panes are protected"), [])
        }

        switch cmd {
        case .type(let text), .typeDelta(let text):
            if isSecureField(context) { return (.block(reason: "Second Hand never types into password fields"), []) }
            if CredentialDetector.looksLikeCredential(text) { return (.confirm(reason: "The text looks like a password or key"), []) }
            if text.contains(where: TypedText.isReturn), let app = sendsIn(context, focus: focus, modified: false) {
                return (.confirm(reason: "This would send what is typed in \(app)."), [.send])
            }
            return (.allow, [])
        case .key(let chords):
            if isSecureField(context), chords.contains(where: { $0.modifiers.subtracting(.shift).isEmpty && !Self.isActivation($0.key) }) {
                return (.block(reason: "Second Hand never types into password fields"), [])
            }
            if let app = chords.lazy.compactMap({ c in Self.sendKind(c).flatMap { self.sendsIn(context, focus: focus, modified: $0) } }).first {
                return (.confirm(reason: "This would send what is typed in \(app)."), [.send])
            }
            if chords.contains(where: { Self.isActivation($0.key) }), let risk = risky(context) { return risk }
            return (.allow, [])
        case .click(_, _, _):
            return risky(context) ?? (.allow, [])
        case .hold(.key(let k)):
            if isSecureField(context), !(Self.isModifier(k)) { return (.block(reason: "Second Hand never types into password fields"), []) }
            return (.allow, [])
        default:
            return (.allow, [])
        }
    }

    /// `.confirm` if the target's title names a risky action, with the kinds of every risky
    /// word in it ("Send money" is a send and a transfer: no request approves it). Payment
    /// words on checkboxes and radio buttons are exempt: the form's button does the paying, so
    /// "Subscribe to the newsletter" is not a payment. Other risky words still need a
    /// confirmation there, because some toggles act at once ("Delete messages automatically").
    func risky(_ context: ActionContext) -> Judged? {
        guard let title = context.targetAXTitle, let m = riskyWords.match(title) else { return nil }
        if m.category == .payment, let role = context.targetAXRole, Self.toggleRoles.contains(role) { return nil }
        let kinds = Set(riskyWords.matches(title).map { $0.category })
        return (.confirm(reason: "\"\(title)\" looks like it will \(Self.verb(m.category))"), kinds)
    }

    /// AX roles of toggles.
    static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle"]

    static func verb(_ c: RiskCategory) -> String {
        switch c {
        case .send: "send something"
        case .delete: "delete something"
        case .payment: "spend money"
        case .publish: "publish something"
        case .transfer: "move money"
        }
    }

    /// A chord that sends in a message box: Return alone (false) or with Command, Control or
    /// Option (true). Nil for anything else, and for Shift+Return (a new line in most).
    static func sendKind(_ chord: KeyChord) -> Bool? {
        guard chord.key == .named(.return), chord.modifiers != .shift else { return nil }
        return !chord.modifiers.subtracting(.shift).isEmpty
    }

    /// The name of the app a Return would send in, if any (`modified`: with Command, Control
    /// or Option). The element with focus must take text and must not pick or search
    /// (`picksOrSearches`); in a listed messaging or mail app that is enough. In a browser a modified Return always counts; a plain one only in a
    /// multi-line box whose title, description, placeholder or window title says so.
    func sendsIn(_ context: ActionContext, focus: FocusFacts?, modified: Bool) -> String? {
        guard let bundle = focus?.bundleID ?? context.frontmostBundleID else { return nil }
        let role = focus?.role ?? context.targetAXRole
        guard role.map({ !Self.nonTextRoles.contains($0) }) ?? true else { return nil }
        // Return in a field that picks or searches picks a recipient or runs a search.
        if Self.picksOrSearches(role: role, subrole: focus?.subrole) { return nil }
        if let app = AppFamily.lookup(bundle, in: messagingApps) { return app }
        guard let browser = AppFamily.lookup(bundle, in: webMessagingApps) else { return nil }
        if modified { return browser }
        guard role.map({ !Self.singleLineRoles.contains($0) }) ?? true else { return nil }
        let texts = [focus?.title ?? context.targetAXTitle, focus?.description ?? context.targetAXDescription,
                     focus?.placeholder, focus?.windowTitle].compactMap { $0 }
        let words = webMessagingWords + Array(Set(messagingApps.values))
        return texts.contains { t in words.contains { Self.hasWord($0, in: t) } } ? browser : nil
    }

    /// True if `word` (or a phrase) is in `text` as whole words, ignoring case and a plural
    /// "s" or "es" ("say" is not in "Essay"; "message" is in "Messages").
    static func hasWord(_ word: String, in text: String) -> Bool {
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: word) + "(?:e?s)?(?![\\p{L}\\p{N}])"
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    func isSecureField(_ context: ActionContext) -> Bool {
        if context.targetIsSecureTextField { return true }
        guard let role = context.targetAXRole else { return false }
        return role.localizedCaseInsensitiveContains("SecureTextField") || role.localizedCaseInsensitiveContains("secure text")
    }

    static func isActivation(_ key: Key) -> Bool {
        if case .named(let n) = key { return n == .return || n == .space }
        return false
    }

    static func isModifier(_ key: Key) -> Bool {
        if case .named(let n) = key { return n.modifier != nil }
        return false
    }
}
