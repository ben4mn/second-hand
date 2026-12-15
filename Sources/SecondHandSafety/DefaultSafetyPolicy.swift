import Foundation
import SecondHandCore

/// The rule-based policy the agent uses by default. Pure and fast: it only looks at
/// the command and the `ActionContext` the loop already looked up.
///
/// - Blocks all input into protected apps (password managers, Keychain Access,
///   terminals) and into System Settings privacy panes.
/// - Blocks typing into secure (password) text fields.
/// - Asks for confirmation before clicking or pressing Return on a control whose
///   title says send, delete, pay, buy, post, transfer and similar (a checkbox or
///   radio button with a payment word, such as "Subscribe", is not held), and before
///   typing text that looks like a credential.
/// - Everything else is allowed. `release` is always allowed (letting go is safe).
public struct DefaultSafetyPolicy: SafetyPolicy {
    /// Apps the agent never operates.
    public var blockedBundleIDs: Set<String>
    /// System Settings bundle ids.
    public var settingsBundleIDs: Set<String>
    /// Words that mark a System Settings privacy pane in the target or window title.
    public var protectedSettingsWords: [String]
    public var riskyWords: RiskyWordMatcher

    public init(blockedBundleIDs: Set<String> = DefaultSafetyPolicy.defaultBlockedBundleIDs,
                settingsBundleIDs: Set<String> = ["com.apple.systempreferences", "com.apple.Settings", "com.apple.settings.PrivacySecurity.extension"],
                protectedSettingsWords: [String] = DefaultSafetyPolicy.defaultProtectedSettingsWords,
                riskyWords: RiskyWordMatcher = RiskyWordMatcher()) {
        self.blockedBundleIDs = blockedBundleIDs
        self.settingsBundleIDs = settingsBundleIDs
        self.protectedSettingsWords = protectedSettingsWords
        self.riskyWords = riskyWords
    }

    public static let defaultBlockedBundleIDs: Set<String> = [
        "com.apple.keychainaccess", "com.apple.Passwords",
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx", "com.agilebits.onepassword4",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.dashlane.Dashlane", "com.lastpass.LastPass",
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "com.github.wez.wezterm",
    ]

    public static let defaultProtectedSettingsWords = [
        "Privacy", "Security", "Accessibility", "Screen Recording", "Screen & System Audio Recording", "Input Monitoring",
        "Full Disk Access", "Automation", "Developer Tools", "Passwords", "Login Items", "FileVault", "Lockdown",
    ]

    public func review(_ command: ParsedCommand, context: ActionContext) -> SafetyVerdict {
        let cmd = command.command
        guard cmd.isInput else { return .allow }
        if case .release = cmd { return .allow }

        if let bundle = context.frontmostBundleID {
            if blockedBundleIDs.contains(bundle) {
                return .block(reason: "\(bundle) is protected; Second Hand does not operate it")
            }
            if settingsBundleIDs.contains(bundle), let title = context.targetAXTitle,
               protectedSettingsWords.contains(where: { title.localizedCaseInsensitiveContains($0) }) {
                return .block(reason: "System Settings privacy and security panes are protected")
            }
        }

        switch cmd {
        case .type(let text), .typeDelta(let text):
            if isSecureField(context) { return .block(reason: "Second Hand never types into password fields") }
            if CredentialDetector.looksLikeCredential(text) { return .confirm(reason: "The text looks like a password or key") }
            return .allow
        case .key(let chords):
            if isSecureField(context), chords.contains(where: { $0.modifiers.subtracting(.shift).isEmpty && !Self.isActivation($0.key) }) {
                return .block(reason: "Second Hand never types into password fields")
            }
            if chords.contains(where: { Self.isActivation($0.key) }), let risk = risky(context) { return risk }
            return .allow
        case .click(_, _, _):
            return risky(context) ?? .allow
        case .hold(.key(let k)):
            if isSecureField(context), !(Self.isModifier(k)) { return .block(reason: "Second Hand never types into password fields") }
            return .allow
        default:
            return .allow
        }
    }

    /// `.confirm` if the target's title names a risky action. Payment words on checkboxes
    /// and radio buttons are exempt: the form's button does the paying, so "Subscribe to
    /// the newsletter" is not a payment. Other risky words still need a confirmation
    /// there, because some toggles act at once ("Delete messages automatically").
    func risky(_ context: ActionContext) -> SafetyVerdict? {
        guard let title = context.targetAXTitle, let m = riskyWords.match(title) else { return nil }
        if m.category == .payment, let role = context.targetAXRole, Self.toggleRoles.contains(role) { return nil }
        return .confirm(reason: "\"\(title)\" looks like it will \(Self.verb(m.category))")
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
