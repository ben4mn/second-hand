import CoreGraphics
import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandAgent

// The quick-request grammar, version 2 (docs/agent-loop.md, "Quick requests"): clicks by label,
// typing, named shortcuts, and chains that mix them with the version 1 kinds. Only the grammar
// here: what runs is in QuickClickTypeLoopTests.

private func chord(_ text: String) -> KeyChord { KeyNames.chord(text)! }

private func parse(_ text: String) -> [QuickStep]? { QuickRequests.parse(text) }

@Suite
struct QuickClickGrammarTests {
    @Test func aLabelAfterAClickVerbIsAClick() {
        let table: [(String, QuickStep)] = [
            ("click send", .click(QuickLabel("send"))),
            ("Click Send.", .click(QuickLabel("send"))),
            ("tap on save", .click(QuickLabel("save"))),
            ("select inbox", .click(QuickLabel("inbox"))),
            ("choose General", .click(QuickLabel("general"))),
            ("please click on the Save As... button", .click(QuickLabel("save as...", roles: [.button]))),
            ("click the send button", .click(QuickLabel("send", roles: [.button]))),
            ("click the general tab", .click(QuickLabel("general", roles: [.tab]))),
            ("click the help link", .click(QuickLabel("help", roles: [.link]))),
            ("click the file menu", .click(QuickLabel("file", roles: [.menu, .popup]))),
            ("click the bold checkbox", .click(QuickLabel("bold", roles: [.checkbox]))),
            ("click the settings icon", .click(QuickLabel("settings", roles: [.button]))),
            ("click the inbox item", .click(QuickLabel("inbox", roles: [.item, .row]))),
            ("click the name field", .click(QuickLabel("name", roles: [.field, .search]))),
            ("click the copy menu item", .click(QuickLabel("copy", roles: [.item]))),
            ("click the search field", .click(QuickLabel("search", roles: [.field, .search]))),
            ("click seven", .click(QuickLabel("seven"))),
            // A role word alone is the label.
            ("click the menu", .click(QuickLabel("menu"))),
            ("click button", .click(QuickLabel("button"))),
            // press, hit and tap: a chord stays a chord; anything else is a label.
            ("press send", .click(QuickLabel("send"))),
            ("hit the blue button", .click(QuickLabel("blue", roles: [.button]))),
            ("press enter twice", .click(QuickLabel("enter twice"))),
        ]
        for (text, expected) in table {
            #expect(parse(text) == [expected], "\(text)")
        }
    }

    @Test func aChordAfterPressHitOrTapStaysAChord() {
        let table: [(String, KeyChord)] = [
            ("press return", chord("return")),
            ("press 7", chord("7")),
            ("tap seven", chord("7")),
            ("hit enter", chord("return")),
            ("press command k", chord("cmd+k")),
            ("press the escape key", chord("escape")),
        ]
        for (text, expected) in table {
            #expect(parse(text) == [.key(expected)], "\(text)")
        }
    }

    @Test func aClickWithNoLabelIsNotQuick() {
        for text in ["click", "click on", "click the", "click on the", "press the", "tap on the", "click send and", "click the send and",
                     "select", "click a"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func aLabelLongerThanAnyListedLabelIsNotQuick() {
        let limit: Int = ScreenElement.maxLabelLength
        let long = String(repeating: "a", count: limit + 1)
        let longest = String(repeating: "a", count: limit)
        let tooLong = parse("click \(long)")
        let fits = parse("click \(longest)")
        #expect(tooLong == nil)
        #expect(fits != nil)
    }
}

@Suite
struct QuickLabelMatchTests {
    private static let frame = CGRect(x: 10, y: 10, width: 40, height: 30)
    private static let elements: [ScreenElement] = [
        (ElementRole.button, "Send"), (.link, "Send"), (.button, "Save…"), (.button, "Open..."), (.button, "Bold (⌘B)"),
        (.button, "Undo [Ctrl+Z]"), (.button, "7"), (.button, "Inbox (3)"), (.row, "Inbox"), (.tab, "General"),
        (.button, "Cancel"), (.button, " cancel "), (.button, "Seven Seas"), (.field, "To"),
    ].enumerated().map { ScreenElement(id: ElementID($0.offset + 1), role: $0.element.0, label: $0.element.1, frame: frame) }

    private func ids(_ label: QuickLabel) -> [Int] { QuickRequests.matches(label, in: Self.elements).map(\.id.rawValue) }

    @Test func caseSpacesAnEllipsisAndAShortcutHintDoNotCount() {
        #expect(ids(QuickLabel("save")) == [3], "a trailing ellipsis")
        #expect(ids(QuickLabel("open")) == [4], "three full stops are an ellipsis too")
        #expect(ids(QuickLabel("bold")) == [5], "a shortcut hint in brackets")
        #expect(ids(QuickLabel("undo")) == [6])
        #expect(ids(QuickLabel("general")) == [10])
        #expect(ids(QuickLabel("to")) == [14])
    }

    @Test func aCountInBracketsIsPartOfTheLabel() {
        #expect(ids(QuickLabel("inbox")) == [9], "\"Inbox (3)\" is not \"Inbox\"")
        #expect(ids(QuickLabel("inbox (3)")) == [8])
    }

    @Test func aNumberWordAndItsDigitMatchForOneWordLabels() {
        #expect(ids(QuickLabel("seven")) == [7])
        #expect(ids(QuickLabel("7")) == [7])
        #expect(ids(QuickLabel("seven seas")) == [13], "only a one-word label")
        #expect(ids(QuickLabel("7 seas")).isEmpty)
    }

    @Test func severalMatchesAreAllFoundAndARoleWordNarrows() {
        #expect(ids(QuickLabel("send")) == [1, 2])
        #expect(ids(QuickLabel("send", roles: [.button])) == [1])
        #expect(ids(QuickLabel("send", roles: [.link])) == [2])
        #expect(ids(QuickLabel("send", roles: [.tab])).isEmpty)
        #expect(ids(QuickLabel("cancel")) == [11, 12], "case and surrounding spaces do not tell them apart")
    }

    @Test func nothingLooserMatches() {
        #expect(ids(QuickLabel("sen")).isEmpty, "no partial match")
        #expect(ids(QuickLabel("sends")).isEmpty)
        #expect(ids(QuickLabel("save as")).isEmpty)
        #expect(ids(QuickLabel("seas")).isEmpty)
    }
}

@Suite
struct QuickTypeGrammarTests {
    @Test func theTextKeepsTheUsersOwnCapitalsAndPunctuation() {
        let table: [(String, String)] = [
            ("type hello", "hello"),
            ("Type Hello, World.", "Hello, World"),
            ("type are you free at 5?", "are you free at 5?"),
            ("Please type I'll be there in 10 minutes.", "I'll be there in 10 minutes"),
            ("type 3.5", "3.5"),
            ("type example.com.", "example.com"),
            ("type wait...", "wait..."),
            ("type Hi there. How are you.", "Hi there. How are you."),
            ("type \"Hello there\"", "Hello there"),
            ("type \"Hello there\".", "Hello there"),
            ("type 'hi'", "hi"),
            ("type \u{201C}Hi\u{201D}", "Hi"),
            ("type \"meet me in the lobby\"", "meet me in the lobby"),
            ("Can you type hello?", "hello"),
            ("type hello for me", "hello for me"),
            ("type see you now", "see you now"),
        ]
        for (text, typed) in table {
            #expect(parse(text) == [.type(typed)], "\(text)")
        }
    }

    @Test func onlyTypeTypes() {
        for text in ["write Clay a message", "write Thanks!", "write hello", "Write hello world."] {
            #expect(parse(text) == nil, "\(text): the model takes it")
        }
        #expect(parse("type Thanks!") == [.type("Thanks!")])
    }

    @Test func aTrailingPlaceSendsTheRequestToTheModel() {
        for text in ["type hello in the message box", "type hello into the search field", "type Hi to the subject line",
                     "type hello on the first line", "write hello at the top", "type hello in my notes", "type hi in this field",
                     "type hello in the box and press return"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func textThatEndsInAJoinerOrAPrepositionIsNotQuick() {
        for text in ["type", "write", "type hello and", "type hello then", "type hello to", "type hello in", "type meet me at"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func textThatReadsAsAnInstructionGoesToTheModel() {
        for text in ["type the date", "type my email address", "write a reply", "write an email to Clay", "type it again", "type this",
                     "type something nice", "write back to him"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func aTrailingClauseSplitsOffOnlyWhenItIsAWholeQuickClause() {
        #expect(parse("type salt and pepper") == [.type("salt and pepper")])
        #expect(parse("type salt and pepper and then press return") == [.type("salt and pepper"), .key(chord("return"))])
        #expect(parse("type hello and press return") == [.type("hello"), .key(chord("return"))])
        #expect(parse("type hello, then press return") == [.type("hello"), .key(chord("return"))])
        #expect(parse("Type hello and then click send.") == [.type("hello"), .click(QuickLabel("send"))])
        #expect(parse("type cats and dogs and select all") == [.type("cats and dogs"), .key(chord("cmd+a"))])
        #expect(parse("type a and type b") == nil, "\"a\" reads as an instruction")
        #expect(parse("type yes and type no") == [.type("yes"), .type("no")])
        #expect(parse("type \"salt and press return\"") == [.type("salt and press return")], "a joiner inside quotes")
        #expect(parse("open Notes and type salt and pepper") == [.openApp(names: ["notes"]), .type("salt and pepper")])
    }
}

@Suite
struct QuickShortcutGrammarTests {
    @Test func everyNamedShortcut() {
        let table: [(String, String)] = [
            ("copy", "cmd+c"), ("paste", "cmd+v"), ("cut", "cmd+x"), ("undo", "cmd+z"), ("redo", "cmd+shift+z"),
            ("select all", "cmd+a"), ("save", "cmd+s"), ("new tab", "cmd+t"), ("close tab", "cmd+w"), ("close window", "cmd+w"),
            ("close this window", "cmd+w"), ("close the window", "cmd+w"), ("new window", "cmd+n"), ("zoom in", "cmd+plus"),
            ("zoom out", "cmd+minus"), ("minimize", "cmd+m"), ("minimise", "cmd+m"), ("full screen", "ctrl+cmd+f"),
            ("enter", "return"), ("return", "return"), ("escape", "escape"), ("tab", "tab"), ("space", "space"),
            ("delete", "delete"), ("backspace", "delete"),
        ]
        for (text, expected) in table {
            #expect(parse(text) == [.key(chord(expected))], "\(text)")
        }
    }

    @Test func aShortcutMayEndInThatThisOrIt() {
        #expect(parse("copy that") == [.key(chord("cmd+c"))])
        #expect(parse("Paste it, please.") == [.key(chord("cmd+v"))])
        #expect(parse("undo this") == [.key(chord("cmd+z"))])
        #expect(parse("could you save that") == [.key(chord("cmd+s"))])
        #expect(parse("delete that") == nil, "not after a bare key name")
        #expect(parse("enter it") == nil)
    }

    @Test func onlyTheExactPhrases() {
        for text in ["quit", "reload", "refresh", "find", "go back", "cancel", "stop", "close", "save as", "copy the link", "undo twice",
                     "zoom", "new"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func chainsMixTheKinds() {
        #expect(parse("select all and copy") == [.key(chord("cmd+a")), .key(chord("cmd+c"))])
        #expect(parse("open Slack and click send") == [.openApp(names: ["slack"]), .click(QuickLabel("send"))])
        #expect(parse("click the search field and type hello and press return")
            == [.click(QuickLabel("search", roles: [.field, .search])), .type("hello"), .key(chord("return"))])
        #expect(parse("new tab then type example.com and press enter") == [.key(chord("cmd+t")), .type("example.com"), .key(chord("return"))])
        #expect(parse("copy and open notes and paste and press return") != nil, "four parts")
        #expect(parse("copy and open notes and paste and press return and save") == nil, "five parts")
    }

    @Test func theSummaries() {
        #expect(QuickRequests.summary(.type("hello")) == "Typed 5 characters.")
        #expect(QuickRequests.summary(.type("a")) == "Typed 1 character.")
        #expect(QuickRequests.clicked("Send") == "Clicked Send.")
        #expect(QuickRequests.clicked("Save As…") == "Clicked Save As.")
        #expect(QuickRequests.clicked("Bold (⌘B)") == "Clicked Bold.")
        #expect(QuickRequests.summary(.key(chord("cmd+c"))) == "Pressed Command-C.")
    }
}

@Suite
struct QuickLooksCompleteTests {
    @Test func wholeQuickRequestsOfEveryKind() {
        for text in ["open slack", "Open Slack.", "switch to Visual Studio Code", "click send", "click the send button", "press return",
                     "press command k", "scroll down", "page up", "type hello", "copy", "select all", "open slack and press command k",
                     "type hello and press return", "zoom in"] {
            #expect(QuickRequests.looksComplete(text), "\(text)")
        }
    }

    @Test func partsOfRequestsAndOtherRequests() {
        for text in ["", "open", "open slack and", "open the", "click", "click on the", "click send and", "type", "type hello and",
                     "type hello in the", "press command", "press command shift", "scroll", "scroll down a", "work out 58 times 37",
                     "search for Clay", "open slack and message Clay", "type the date", "copy the"] {
            #expect(!QuickRequests.looksComplete(text), "\(text)")
        }
    }

    @Test func itLooksAtNothingButTheWords() async {
        // No app list and no screen: a name no app has still looks complete.
        #expect(QuickRequests.looksComplete("open Slackk"))
        let fromAnotherThread = await Task.detached { QuickRequests.looksComplete("click send") }.value
        #expect(fromAnotherThread)
    }
}

// MARK: - Second review

@Suite
struct QuickDictationTests {
    private func parse(_ text: String) -> [QuickStep]? { QuickRequests.parse(text) }

    @Test func anInstructionWordAfterAJoinerSendsTheRequestToTheModel() {
        // When in doubt the model decides: never a shortcut, and never typing an instruction.
        for text in ["type cut and paste", "type search and save", "type hello then delete", "type ready and enter",
                     "type cut, copy and paste", "type the report and then send it", "type hello and send it", "type yes and post it"] {
            #expect(parse(text) == nil, "\(text)")
            #expect(!QuickRequests.looksComplete(text), "\(text)")
        }
        #expect(parse("type salt and pepper") == [.type("salt and pepper")], "pepper is no instruction")
        #expect(parse("type \"cut and paste\"") == [.type("cut and paste")], "quoted text is dictation")
    }

    @Test func aPlaceAnywhereInTheTextSendsTheRequestToTheModel() {
        for text in ["Type hello in the message box and send it.", "type hello in the message box", "type my address into the form and submit",
                     "type hi inside the box please", "type hello to the team and wave", "type see you at a cafe soon"] {
            #expect(parse(text) == nil, "\(text)")
            #expect(!QuickRequests.looksComplete(text), "\(text)")
        }
        #expect(parse("type meet me at 5") == [.type("meet me at 5")], "a time, not a place")
        #expect(parse("type \"meet me in the lobby\"") == [.type("meet me in the lobby")])
    }

    @Test func aTailThatStartsWithAVerbStillSplitsOff() {
        let ret = KeyNames.chord("return")!
        #expect(parse("type hello and press return") == [.type("hello"), .key(ret)])
        #expect(parse("type hello then hit return") == [.type("hello"), .key(ret)])
        #expect(parse("type hi and scroll down") == [.type("hi"), .scroll(QuickScroll(.down))])
        #expect(parse("type hi and click send")?.count == 2)
    }

    @Test func anAbbreviationKeepsItsFullStop() {
        for (text, typed) in [("type e.g.", "e.g."), ("type 5 p.m.", "5 p.m."), ("type see you at 5 p.m.", "see you at 5 p.m."), ("type i.e.", "i.e."),
                              ("type hello.", "hello"), ("type example.com.", "example.com"), ("type 3.5.", "3.5")] {
            #expect(parse(text) == [.type(typed)], "\(text)")
        }
    }

    @Test func aLabelKeepsTheWordsThatLookPoliteForItsFirstLookup() {
        #expect(parse("click buy now") == [.click(QuickLabel("buy", spoken: "buy now"))])
        #expect(parse("click send please") == [.click(QuickLabel("send", spoken: "send please"))])
        #expect(parse("click send") == [.click(QuickLabel("send"))])
        #expect(parse("please click send") == [.click(QuickLabel("send"))], "leading words never belong to the label")
    }

    @Test func eachPartSaysWhetherItStartsWithAVerb() {
        let parts = QuickRequests.parts("open Slack and press command k and scroll down")?.map(\.verb)
        #expect(parts == ["open", "press", "scroll"])
        #expect(QuickRequests.parts("delete")?.map(\.verb) == [nil])
        #expect(QuickRequests.parts("copy that")?.map(\.verb) == [nil])
        #expect(QuickRequests.parts("page down")?.map(\.verb) == [nil])
        #expect(QuickRequests.parts("switch to Safari")?.map(\.verb) == ["switch to"])
    }
}
