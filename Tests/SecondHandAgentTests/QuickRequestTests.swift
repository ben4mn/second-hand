import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandAgent

// The quick-request grammar (docs/agent-loop.md, "Quick requests"): which whole requests the
// loop runs itself, with no model call, and which go to the model as before.

/// Installed apps, found as the live lookup finds them: by display name or bundle id, ignoring case.
private struct Shelf: AppLauncher {
    var installed: [LaunchableApp]

    func apps(named name: String) async -> [LaunchableApp] {
        installed.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.bundleID?.caseInsensitiveCompare(name) == .orderedSame }
    }
    func open(_ app: LaunchableApp) async -> Bool { true }
    func isInFront(_ app: LaunchableApp) async -> Bool { true }
}

private let shelf = Shelf(installed: [
    LaunchableApp(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", path: "/Applications/Slack.app", isRunning: true),
    LaunchableApp(name: "Safari", bundleID: "com.apple.Safari", path: "/Applications/Safari.app"),
    LaunchableApp(name: "Notes", bundleID: "com.apple.Notes", path: "/System/Applications/Notes.app"),
    LaunchableApp(name: "Messages", bundleID: "com.apple.MobileSMS", path: "/System/Applications/Messages.app"),
    LaunchableApp(name: "Calendar", bundleID: "com.apple.iCal", path: "/System/Applications/Calendar.app"),
    LaunchableApp(name: "App Store", bundleID: "com.apple.AppStore", path: "/System/Applications/App Store.app"),
    LaunchableApp(name: "The Unarchiver", bundleID: "com.macpaw.site.theunarchiver", path: "/Applications/The Unarchiver.app"),
    LaunchableApp(name: "System Settings", bundleID: "com.apple.systempreferences", path: "/System/Applications/System Settings.app"),
    // Two different apps with one name.
    LaunchableApp(name: "Code", bundleID: "com.example.code", path: "/Applications/Code.app"),
    LaunchableApp(name: "Code", bundleID: "com.example.other-code", path: "/Applications/Tools/Code.app"),
    // One app installed twice is one app.
    LaunchableApp(name: "Xcode", bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", isRunning: true),
    LaunchableApp(name: "Xcode", bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode-beta.app"),
])

private func chord(_ text: String) -> KeyChord { KeyNames.chord(text)! }

private func plan(_ text: String) async -> [QuickCommand]? { await QuickRequests.plan(text, launcher: shelf) }

@Suite
struct QuickRequestGrammarTests {
    /// Whole requests the loop runs itself, and what it runs.
    @Test func phrasingsThatAreQuickRequests() async {
        let table: [(String, [QuickCommand])] = [
            ("open Slack", [.openApp("Slack")]),
            ("Open Slack.", [.openApp("Slack")]),
            ("please open slack", [.openApp("Slack")]),
            ("Can you open Slack for me?", [.openApp("Slack")]),
            ("could you please launch Slack", [.openApp("Slack")]),
            ("Hey, open slack", [.openApp("Slack")]),
            ("OK open the Slack app", [.openApp("Slack")]),
            ("okay, now open slack real quick", [.openApp("Slack")]),
            ("switch to Safari", [.openApp("Safari")]),
            ("go to notes", [.openApp("Notes")]),
            ("bring up the calendar", [.openApp("Calendar")]),
            ("pull up Messages", [.openApp("Messages")]),
            ("show me Safari", [.openApp("Safari")]),
            ("show notes", [.openApp("Notes")]),
            ("focus Xcode", [.openApp("Xcode")]),
            ("start Slack application", [.openApp("Slack")]),
            ("run Safari", [.openApp("Safari")]),
            ("launch the App Store", [.openApp("App Store")]),
            ("open the unarchiver", [.openApp("The Unarchiver")]),
            ("press command k", [.key(chord("cmd+k"))]),
            ("Press Command K.", [.key(chord("cmd+k"))]),
            ("hit enter", [.key(chord("return"))]),
            ("tap escape", [.key(chord("escape"))]),
            ("press the escape key", [.key(chord("escape"))]),
            ("press cmd+shift+t", [.key(chord("cmd+shift+t"))]),
            ("press command-l", [.key(chord("cmd+l"))]),
            ("press control option delete", [.key(chord("ctrl+opt+delete"))]),
            ("press up arrow", [.key(chord("up"))]),
            ("press arrow down", [.key(chord("down"))]),
            ("press shift tab", [.key(chord("shift+tab"))]),
            ("press space", [.key(chord("space"))]),
            ("press F5", [.key(chord("f5"))]),
            ("press command one", [.key(chord("cmd+1"))]),
            ("press command plus", [.key(chord("cmd++"))]),
            ("press page down", [.key(chord("pagedown"))]),
            ("press forward delete", [.key(chord("forwarddelete"))]),
            ("scroll down", [.scroll(QuickScroll(.down))]),
            ("scroll up a bit", [.scroll(QuickScroll(.up, .little))]),
            ("scroll down a lot", [.scroll(QuickScroll(.down, .lot))]),
            ("scroll left", [.scroll(QuickScroll(.left))]),
            ("scroll right a little", [.scroll(QuickScroll(.right, .little))]),
            ("scroll down one page", [.scroll(QuickScroll(.down, .page))]),
            ("scroll down more", [.scroll(QuickScroll(.down))]),
            ("page down", [.scroll(QuickScroll(.down, .page))]),
            ("Page up, please.", [.scroll(QuickScroll(.up, .page))]),
            ("open Slack and press command k", [.openApp("Slack"), .key(chord("cmd+k"))]),
            ("open slack then press command k", [.openApp("Slack"), .key(chord("cmd+k"))]),
            ("open Safari and then press command l", [.openApp("Safari"), .key(chord("cmd+l"))]),
            ("open slack, then scroll down", [.openApp("Slack"), .scroll(QuickScroll(.down))]),
            ("press command k and press return", [.key(chord("cmd+k")), .key(chord("return"))]),
            ("open notes and then scroll down and then press return", [.openApp("Notes"), .scroll(QuickScroll(.down)), .key(chord("return"))]),
            ("and then press return", [.key(chord("return"))]),
        ]
        for (text, expected) in table {
            let got = await plan(text)
            #expect(got == expected, "\(text)")
        }
    }

    /// Requests the model takes, as before.
    @Test func phrasingsThatGoToTheModel() async {
        let table = [
            "",
            "   ",
            "please",
            "open",
            "press",
            "scroll",
            "open the message from Clay",
            "open Slack and message Clay",
            "go to example.com",
            "scroll to the bottom of the page and click Save",
            "open Code", // two apps have that name
            "open settings", // the app is called System Settings
            "open slack and press command k and press return and scroll down and press tab", // five parts
            "search for Clay",
            "open a new tab",
            "scroll down to the comments",
            "show me the money",
            "go to the next page",
            "type the date",
            "type hello in the box",
            "launch Slack, Safari",
            "press command k then",
            "open slack and",
            "open Slackk",
        ]
        for text in table {
            let got = await plan(text)
            #expect(got == nil, "\(text)")
        }
    }

    /// Requests that went to the model before clicks by label and typing were quick requests: a
    /// click's label is looked up only when it runs (with no one element by that label, the
    /// model takes the request then).
    @Test func clicksAndTypingAreQuickRequestsNow() async {
        let table: [(String, [QuickCommand])] = [
            ("click Save", [.click(QuickLabel("save"))]),
            ("tap on save", [.click(QuickLabel("save"))]),
            ("press the blue button", [.click(QuickLabel("blue", roles: [.button]))]),
            ("press enter twice", [.click(QuickLabel("enter twice"))]),
            ("press 4 =", [.click(QuickLabel("4 ="))]),
            ("hit the road", [.click(QuickLabel("road"))]),
            ("type hello", [.type("hello")]),
            ("open slack and type hello", [.openApp("Slack"), .type("hello")]),
        ]
        for (text, expected) in table {
            let got = await plan(text)
            #expect(got == expected, "\(text)")
        }
    }

    /// The new kinds need no app lookup.
    @Test func clicksTypingAndShortcutsNeedNoLauncher() async {
        // A bare shortcut after a typed text is part of the text: the chord here has a verb.
        let got = await QuickRequests.plan("click send and type hi and press command c", launcher: nil)
        #expect(got == [.click(QuickLabel("send")), .type("hi"), .key(chord("cmd+c"))])
    }

    /// Without a way to look apps up, no app is opened by name; keys and scrolls still are.
    @Test func withoutALauncherNoAppIsOpened() async {
        let none = await QuickRequests.plan("open Slack", launcher: nil)
        let key = await QuickRequests.plan("press return", launcher: nil)
        #expect(none == nil)
        #expect(key == [.key(chord("return"))])
    }

    /// One app installed twice (the same bundle id) is still one app: the first copy, as
    /// `open-app` picks it.
    @Test func oneAppInstalledTwiceIsOneApp() async {
        let got = await plan("open xcode")
        #expect(got == [.openApp("Xcode")])
    }

    @Test func normalizingDropsCaseEndPunctuationAndPoliteWords() {
        #expect(QuickRequests.normalize("  Could you please OPEN Slack for me, please?! ") == "open slack")
        #expect(QuickRequests.normalize("Hey, okay, now scroll down now.") == "scroll down")
        #expect(QuickRequests.normalize("also, then, and open notes") == "open notes")
        #expect(QuickRequests.normalize("please") == "")
    }

    @Test func theSummaryNamesWhatRan() {
        #expect(QuickRequests.summary(.key(chord("cmd+k"))) == "Pressed Command-K.")
        #expect(QuickRequests.summary(.key(chord("cmd+shift+t"))) == "Pressed Command-Shift-T.")
        #expect(QuickRequests.summary(.key(chord("return"))) == "Pressed Return.")
        #expect(QuickRequests.summary(.key(chord("up"))) == "Pressed Up Arrow.")
        #expect(QuickRequests.summary(.key(chord("cmd++"))) == "Pressed Command-Plus.")
        #expect(QuickRequests.summary(.scroll(QuickScroll(.down))) == "Scrolled down.")
        #expect(QuickRequests.summary(.scroll(QuickScroll(.up, .page))) == "Scrolled up a page.")
        #expect(QuickRequests.summary(.openApp("Slack")) == "Opened Slack.")
    }

    /// A quick scroll is the action language's own `scroll`: its default of 3 notches when no
    /// amount is said.
    @Test func aPlainScrollUsesTheCommandsOwnDefault() throws {
        var parser = ActionStreamParser()
        let parsed = parser.feed("scroll down\n").map(\.command)
        let plain = QuickScroll(.down)
        let up = QuickScroll(.up, .little)
        let right = QuickScroll(.right, .lot)
        #expect(parsed == [.scroll(dy: plain.dy, dx: plain.dx, at: nil)])
        #expect(up.dy < 0)
        #expect(up.dx == 0)
        #expect(right.dx > 0)
        #expect(right.dy == 0)
    }
}

/// The actor's prompt says `done` may follow `open-app` in the same reply when opening the app
/// is the whole request, with either `done` rule.
@Test func thePromptSaysDoneMayFollowOpenAppInTheSameReply() throws {
    for doneUnseen in [false, true] {
        let prompt = try AgentPrompts.system(for: .actor, coordinateSpace: .pixels, doneUnseen: doneUnseen)
        let flat = prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(flat.contains("When opening the app is the whole request, write `done` right after `open-app`, in the same reply: Second Hand checks that the app came to the front."))
    }
}
