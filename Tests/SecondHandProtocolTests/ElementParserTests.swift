import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// Clicking a listed element by id (`click e7`) or label (`click "Save"`), and the frame prefix on
// one line (`frame 1 click 5,5`).

private func e(_ n: Int) -> ElementID { ElementID(n) }

/// The commands of `text`, without line numbers: (seq, frame, source line, command).
private func commands(_ text: String, initialFrame: FrameID? = nil) -> [ParsedCommand] {
    ActionLanguage.parse(text, initialFrame: initialFrame).commands
}

// MARK: - Element ids

@Test(arguments: [
    ("click e7", Command.clickElement(.id(e(7)), button: .left, count: 1)),
    ("click E7", .clickElement(.id(e(7)), button: .left, count: 1)),
    ("Click e12", .clickElement(.id(e(12)), button: .left, count: 1)),
    ("double-click e3", .clickElement(.id(e(3)), button: .left, count: 2)),
    ("doubleclick e3", .clickElement(.id(e(3)), button: .left, count: 2)),
    ("right-click e4", .clickElement(.id(e(4)), button: .right, count: 1)),
    ("rclick e4", .clickElement(.id(e(4)), button: .right, count: 1)),
    ("triple-click e5", .clickElement(.id(e(5)), button: .left, count: 3)),
    ("click e7 right x2", .clickElement(.id(e(7)), button: .right, count: 2)),
    ("click e7 x3 middle", .clickElement(.id(e(7)), button: .middle, count: 3)),
    ("click e07", .clickElement(.id(e(7)), button: .left, count: 1)),
    ("- click e9", .clickElement(.id(e(9)), button: .left, count: 1)),
    ("  2. click e9  ", .clickElement(.id(e(9)), button: .left, count: 1)),
    ("click e9 # the OK button", .clickElement(.id(e(9)), button: .left, count: 1)),
    ("click e150", .clickElement(.id(e(150)), button: .left, count: 1)),
])
func elementClicks(_ line: String, _ expected: Command) {
    let r = ActionLanguage.parse(line)
    #expect(r.commands.map(\.command) == [expected], "\(line)")
    #expect(r.issues.isEmpty, "\(line)")
}

@Test(arguments: [
    "click e0", "click e-3", "click e", "click ex", "click e7x", "click e1.5", "click eabc", "click e99999999",
    "double-click e0", "right-click e-1", "click e7 at 5,5", "click e7 e8", "click 5,5 e7", "click e7 now", "click at e7",
])
func badElementClicksAreRejected(_ line: String) {
    let r = ActionLanguage.parse(line)
    #expect(r.commands.isEmpty, "\(line)")
    #expect(r.issues.map(\.kind) == [.invalidArguments], "\(line)")
}

@Test func elementClicksSerializeCanonically() {
    #expect(Command.clickElement(.id(e(7)), button: .left, count: 1).line == "click e7")
    #expect(Command.clickElement(.id(e(3)), button: .right, count: 2).line == "click e3 right x2")
    #expect(Command.clickElement(.label("All Clear"), button: .left, count: 1).line == "click \"All Clear\"")
    #expect(Command.clickElement(.label("Say \"Hi\""), button: .right, count: 2).line == "click \"Say \\\"Hi\\\"\" right x2")
    #expect(Command.clickElement(.idAndLabel(e(13), "6"), button: .left, count: 1).line == "click e13 \"6\"")
    var rng = SplitMix64(seed: 0xE1E)
    for _ in 0..<500 {
        let id = e(Int.random(in: 1...9999, using: &rng))
        let label = "L" + randomString(&rng)
        let target: ElementTarget = [.id(id), .label(label), .idAndLabel(id, label)].randomElement(using: &rng)!
        let c = Command.clickElement(target, button: MouseButton.allCases.randomElement(using: &rng)!, count: Int.random(in: 1...10, using: &rng))
        #expect(parseOne(c.line) == c, "\(c.line)")
    }
}

@Test func elementClicksAreClicks() {
    let c = Command.clickElement(.id(e(7)), button: .right, count: 1)
    #expect(c.keyword == "click" && c.category == .pointer && c.isInput)
    #expect(c.anchor == nil, "the point is known only once the element is found again")
    #expect(c.elementTarget == .id(e(7)))
    #expect(c.resolved(at: ActionPoint(412, 88)) == .click(at: ActionPoint(412, 88), button: .right, count: 1))
    let byLabel = Command.clickElement(.label("Save"), button: .left, count: 2)
    #expect(byLabel.keyword == "click" && byLabel.category == .pointer && byLabel.anchor == nil)
    #expect(byLabel.elementTarget == .label("Save") && byLabel.elementTarget?.id == nil && byLabel.elementTarget?.label == "Save")
    #expect(byLabel.resolved(at: ActionPoint(1, 2)) == .click(at: ActionPoint(1, 2), button: .left, count: 2))
    #expect(ElementTarget.idAndLabel(e(3), "OK").id == e(3) && ElementTarget.idAndLabel(e(3), "OK").label == "OK")
    #expect(Command.click(at: nil, button: .left, count: 1).elementTarget == nil)
    #expect(Command.key([KeyChord([], .named(.return))]).resolved(at: ActionPoint(1, 1)) == .key([KeyChord([], .named(.return))]))
}

// MARK: - Labels

@Test(arguments: [
    ("click \"6\"", Command.clickElement(.label("6"), button: .left, count: 1)),
    ("click \"All Clear\"", .clickElement(.label("All Clear"), button: .left, count: 1)),
    ("Click \"Save\" right", .clickElement(.label("Save"), button: .right, count: 1)),
    ("click \"Save\" x2", .clickElement(.label("Save"), button: .left, count: 2)),
    ("click \"Save\" right x2", .clickElement(.label("Save"), button: .right, count: 2)),
    ("double-click \"Report.pdf\"", .clickElement(.label("Report.pdf"), button: .left, count: 2)),
    ("right-click \"Report.pdf\"", .clickElement(.label("Report.pdf"), button: .right, count: 1)),
    ("triple-click \"Line\"", .clickElement(.label("Line"), button: .left, count: 3)),
    ("click   \"Save\"   # the button", .clickElement(.label("Save"), button: .left, count: 1)),
    ("- click \"Save\"", .clickElement(.label("Save"), button: .left, count: 1)),
    ("click \"Say \\\"Hi\\\"\"", .clickElement(.label("Say \"Hi\""), button: .left, count: 1)),
    ("click \"C#\"", .clickElement(.label("C#"), button: .left, count: 1)),
    ("click \"Caf\\u00e9\"", .clickElement(.label("Café"), button: .left, count: 1)),
    ("click \"C:\\Users\"", .clickElement(.label("C:\\Users"), button: .left, count: 1)),
    ("click \"More…\"", .clickElement(.label("More…"), button: .left, count: 1)),
    ("click e13 \"6\"", .clickElement(.idAndLabel(e(13), "6"), button: .left, count: 1)),
    ("click E13 \"6\" right x2", .clickElement(.idAndLabel(e(13), "6"), button: .right, count: 2)),
    ("double-click e4 \"Report.pdf\"", .clickElement(.idAndLabel(e(4), "Report.pdf"), button: .left, count: 2)),
])
func labelClicks(_ line: String, _ expected: Command) {
    let r = ActionLanguage.parse(line)
    #expect(r.commands.map(\.command) == [expected], "\(line)")
    #expect(r.issues.isEmpty, "\(line)")
}

@Test(arguments: [
    ("click \"6", "click: unterminated label"),
    ("click \"", "click: unterminated label"),
    ("click \"\"", "click: empty label"),
    ("click \"   \"", "click: empty label"),
    ("click e7 \"\"", "click: empty label"),
    ("click \"6\" \"7\"", "click: unexpected '\"7\"'"),
    ("click \"6\" e13", "click: unexpected 'e13'"),
    ("click \"6\" at 5,5", "click: unexpected 'at'"),
    ("click \"6\" 5,5", "click: unexpected '5,5'"),
    ("click 5,5 \"6\"", "click: unexpected '\"6\"'"),
    ("click e0 \"6\"", "click: element id out of range 'e0'"),
])
func badLabelClicksAreRejected(_ line: String, _ message: String) {
    let r = ActionLanguage.parse(line)
    #expect(r.commands.isEmpty, "\(line)")
    #expect(r.issues.map(\.kind) == [.invalidArguments], "\(line)")
    #expect(r.issues.first?.message == message, "\(line)")
}

/// After `frame N` on the same line, a click by label binds like any command.
@Test func aFramePrefixedLabelClickBinds() {
    let r = commands("frame 3 click \"6\"\nframe 4 click e2 \"=\" right\n", initialFrame: FrameID(1))
    #expect(r.map(\.command) == [.frame(FrameID(3)), .clickElement(.label("6"), button: .left, count: 1),
                                 .frame(FrameID(4)), .clickElement(.idAndLabel(e(2), "="), button: .right, count: 1)])
    #expect(r.map(\.frame) == [3, 3, 4, 4].map { FrameID($0) })
    #expect(r[1].sourceLine == "click \"6\"")
    #expect(ActionLanguage.parse("frame 3 click \"6\"").issues.isEmpty)
    let bad = ActionLanguage.parse("frame 3 click \"6\n", initialFrame: FrameID(1))
    #expect(bad.commands.map(\.command) == [.frame(FrameID(3))], "the binding stands, as for any bad command after it")
    #expect(bad.issues.map(\.message) == ["click: unterminated label"])
}

// MARK: - Frame prefix

@Test func aFramePrefixIsTheTwoLineForm() {
    let pairs = [
        ("frame 1 click 541,611", "frame 1\nclick 541,611"),
        ("frame 1 click e7", "frame 1\nclick e7"),
        ("frame f3 double-click 5,5 right", "frame f3\ndouble-click 5,5 right"),
        ("frame #9 key cmd+s", "frame #9\nkey cmd+s"),
        ("frame 2   type \"hi\"", "frame 2\ntype \"hi\""),
        ("frame 2 wait-change", "frame 2\nwait-change"),
        ("FRAME 4 done \"ok\"", "FRAME 4\ndone \"ok\""),
        ("frame 5 click 1,2 # the OK button", "frame 5\nclick 1,2 # the OK button"),
    ]
    for (one, two) in pairs {
        let a = commands(one + "\n", initialFrame: FrameID(1)), b = commands(two + "\n", initialFrame: FrameID(1))
        #expect(a.map(\.command) == b.map(\.command), "\(one)")
        #expect(a.map(\.seq) == b.map(\.seq), "\(one)")
        #expect(a.map(\.frame) == b.map(\.frame), "\(one)")
        #expect(a.map(\.sourceLine) == b.map(\.sourceLine), "\(one)")
        #expect(ActionLanguage.parse(one).issues.isEmpty, "\(one)")
    }
}

@Test func aFramePrefixBindsTheRestOfTheReply() {
    let r = commands("click 1,1\nframe 5 click 2,2\nclick 3,3\n- frame 6 click e2\ntype \"a\"\n", initialFrame: FrameID(4))
    #expect(r.map(\.command) == [.click(at: p(1, 1), button: .left, count: 1), .frame(FrameID(5)), .click(at: p(2, 2), button: .left, count: 1),
                                 .click(at: p(3, 3), button: .left, count: 1), .frame(FrameID(6)), .clickElement(.id(e(2)), button: .left, count: 1),
                                 .type("a")])
    #expect(r.map(\.frame) == [4, 5, 5, 5, 6, 6, 6].map { FrameID($0) })
    #expect(r.map(\.seq) == Array(1...7))
    #expect(r[4].sourceLine == "- frame 6" && r[5].sourceLine == "click e2", "a list marker stays with the frame part")
}

@Test func aFramePrefixWithABadCommandStillBinds() {
    let r = ActionLanguage.parse("frame 3 click the button\nclick 1,1\n", initialFrame: FrameID(1))
    #expect(r.commands.map(\.command) == [.frame(FrameID(3)), .click(at: p(1, 1), button: .left, count: 1)], "as the two lines would")
    #expect(r.commands.map(\.frame) == [FrameID(3), FrameID(3)])
    #expect(r.issues.map(\.kind) == [.invalidArguments])
    #expect(r.issues.first?.message == "click: unexpected 'the'")
}

/// Lines that were errors before stay errors, with the same message, and bind nothing.
@Test(arguments: [
    ("frame 1 garbage", "frame: unexpected text: garbage"),
    ("frame 1 frame 2", "frame: unexpected text: frame 2"),
    ("frame 1 - click 1,1", "frame: unexpected text: - click 1,1"),
    ("frame 1 I will click", "frame: unexpected text: I will click"),
    ("frame x click 1,1", "frame: bad frame id"),
    ("frame", "frame: expected frame id"),
])
func framePrefixErrors(_ line: String, _ message: String) {
    let r = ActionLanguage.parse(line, initialFrame: FrameID(1))
    #expect(r.commands.isEmpty, "\(line)")
    #expect(r.issues.map(\.kind) == [.invalidArguments], "\(line)")
    #expect(r.issues.first?.message == message, "\(line)")
}

@Test func aFrameLineAloneIsUnchanged() {
    for (line, id) in [("frame 12", 12), ("frame f7", 7), ("frame 12 # note", 12), ("  frame 12  ", 12), ("- frame 3", 3)] as [(String, UInt64)] {
        let r = ActionLanguage.parse(line)
        #expect(r.commands.map(\.command) == [.frame(FrameID(id))], "\(line)")
        #expect(r.commands.first?.sourceLine == line, "\(line)")
        #expect(r.issues.isEmpty, "\(line)")
    }
}

/// A `type` after a frame prefix streams like any `type` line: the binding goes out first.
@Test func aFramePrefixedTypeStreams() {
    var parser = ActionStreamParser(options: .init(initialFrame: FrameID(1)))
    #expect(parser.feed("frame 4 ty").isEmpty)
    let opened = parser.feed("pe \"he")
    #expect(opened.map(\.command) == [.frame(FrameID(4)), .typeDelta("he")])
    #expect(opened.map(\.seq) == [1, 2] && opened.map(\.frame) == [FrameID(4), FrameID(4)])
    #expect(opened[0].sourceLine == "frame 4")
    let end = parser.feed("llo\"\nclick 1,1\n")
    #expect(end.map(\.command) == [.typeDelta("llo"), .type("hello"), .click(at: p(1, 1), button: .left, count: 1)])
    #expect(end[1].textAlreadyStreamed && end[1].seq == 2 && end[1].sourceLine == "type \"hello\"")
    #expect(end.map(\.frame) == [FrameID(4), FrameID(4), FrameID(4)])
    #expect(parser.takeIssues().isEmpty)

    var unfinished = ActionStreamParser()
    #expect(unfinished.feed("frame 2 type \"ab").map(\.command) == [.frame(FrameID(2)), .typeDelta("ab")])
    #expect(unfinished.finish().map(\.command) == [.type("ab")])
}

/// Long `type` lines are never dropped, after a frame prefix too.
@Test func aLongFramePrefixedTypeIsKept() {
    let long = String(repeating: "y", count: 500)
    for instant in [false, true] {
        var parser = ActionStreamParser(options: .init(instantTyping: instant, maxLineBytes: 100))
        var out = parser.feed("frame 3 type \"\(long)\"\n")
        out += parser.finish()
        #expect(out.filter { if case .typeDelta = $0.command { false } else { true } }.map(\.command) == [.frame(FrameID(3)), .type(long)])
        #expect(parser.takeIssues().isEmpty)
    }
}

@Test func framePrefixChunkingNeverChangesOutput() {
    var rng = SplitMix64(seed: 0xF4A3E)
    for _ in 0..<300 {
        var lines: [String] = []
        for _ in 0..<Int.random(in: 1...12, using: &rng) {
            switch Int.random(in: 0..<5, using: &rng) {
            case 0: lines.append(randomNoiseLine(&rng))
            case 1: lines.append("frame \(Int.random(in: 0...99, using: &rng)) " + randomNoiseLine(&rng))
            default:
                var l = randomCommand(&rng).line
                if Bool.random(using: &rng), !l.hasPrefix("frame") { l = "frame \(["", "f", "#"].randomElement(using: &rng)!)\(Int.random(in: 0...99, using: &rng)) " + l }
                if Int.random(in: 0..<6, using: &rng) == 0 { l = "- " + l }
                lines.append(l)
            }
        }
        let sep = Bool.random(using: &rng) ? "\r\n" : "\n"
        var text = lines.joined(separator: sep)
        if Bool.random(using: &rng) { text += sep }
        let whole = run([text], instantTyping: false)
        for _ in 0..<3 {
            let chunks = randomChunks(text, &rng)
            #expect(run(chunks, instantTyping: false) == whole)
            #expect(run(chunks, instantTyping: true) == whole)
        }
        #expect(run(text.unicodeScalars.map { String($0) }, instantTyping: true) == whole)
    }
}

// MARK: - Issues in stream order

/// The items of `chunks`, without `typeDelta` fragments: commands as their final lines, and
/// issues where their lines are.
private func items(_ chunks: [String], instantTyping: Bool) -> [String] {
    var parser = ActionStreamParser(options: .init(instantTyping: instantTyping))
    var out: [ParserItem] = []
    for c in chunks { out += parser.feedItems(c) }
    out += parser.finishItems()
    return out.compactMap { item in
        switch item {
        case .command(let c): if case .typeDelta = c.command { nil } else { "#\(c.seq) \(c.command.line)" }
        case .issue(let i): "line \(i.line) \(i.kind.rawValue)"
        }
    }
}

@Test func issuesComeBetweenTheCommandsAroundThem() {
    let text = "click 1,1\ntype hello\nSure, I will.\nkey return\ndone \"ok\"\n"
    #expect(items([text], instantTyping: false) == ["#1 click 1,1", "line 2 invalidArguments", "line 3 notACommand", "#2 key return", "#3 done \"ok\""])
    var parser = ActionStreamParser()
    _ = parser.feedItems(text)
    #expect(parser.takeIssues().map(\.line) == [2, 3], "takeIssues still has them all")
    #expect(ParseIssue.Kind.invalidArguments.dropsALine && ParseIssue.Kind.lineTooLong.dropsALine)
    #expect(!ParseIssue.Kind.notACommand.dropsALine && !ParseIssue.Kind.repaired.dropsALine)
}

@Test func aLineTooLongComesBeforeTheLinesAfterIt() {
    var parser = ActionStreamParser(options: .init(maxLineBytes: 20))
    var out = parser.feedItems("click 1,1\nkey " + String(repeating: "a", count: 30))
    out += parser.feedItems("\nkey return\n")
    out += parser.finishItems()
    let described: [String] = out.map { $0.command.map { "#\($0.seq)" } ?? "line \($0.issue!.line) \($0.issue!.kind.rawValue)" }
    #expect(described == ["#1", "line 2 lineTooLong", "#2"])
}

@Test func itemOrderDoesNotDependOnChunking() {
    var rng = SplitMix64(seed: 0x17E35)
    for _ in 0..<200 {
        var lines: [String] = []
        for _ in 0..<Int.random(in: 1...10, using: &rng) {
            lines.append(Bool.random(using: &rng) ? randomNoiseLine(&rng) : randomCommand(&rng).line)
        }
        let text = lines.joined(separator: "\n") + "\n"
        let whole = items([text], instantTyping: false)
        for _ in 0..<3 {
            let chunks = randomChunks(text, &rng)
            #expect(items(chunks, instantTyping: false) == whole)
            #expect(items(chunks, instantTyping: true) == whole)
        }
    }
}

// MARK: - Capitalised prose

/// Review 22 Dec: prose that starts with a command word (`Click "=" to see the total.`) parsed
/// as a command with bad arguments and stopped the turn. Commands are written in lower case:
/// a line whose keyword is not all lower case and does not parse is prose.
@Test(arguments: [
    "Click \"=\" to see the total.", "Wait for the page to load.", "Type the URL first.", "Frame the picture.", "Double-click the file.",
    "- Click the button", "1. Wait a moment", "CLICK HERE", "Done with the first step.", "Frame 3 Click the button", "Scroll down to see more.",
])
func capitalisedProseIsNotACommand(_ line: String) {
    let r = ActionLanguage.parse(line, initialFrame: FrameID(1))
    #expect(r.commands.isEmpty, "\(line)")
    #expect(r.issues.map(\.kind) == [.notACommand], "\(line)")
    #expect(!r.issues.contains { $0.kind.dropsALine }, "it does not stop a turn: \(line)")
}

/// A lower-case keyword with bad arguments is still a command line that did not parse.
@Test(arguments: ["click \"=\" to see the total.", "wait for the page to load.", "type the URL first.", "frame the picture.",
                  "frame 3 Click the button"])
func aLowerCaseKeywordWithBadArgumentsStillStopsATurn(_ line: String) {
    let r = ActionLanguage.parse(line, initialFrame: FrameID(1))
    #expect(r.commands.allSatisfy { if case .frame = $0.command { true } else { false } }, "\(line)")
    #expect(r.issues.map(\.kind) == [.invalidArguments], "\(line)")
}

/// A capitalised line that parses in full is a command, as before (keywords ignore case).
@Test(arguments: [
    ("Click e12", Command.clickElement(.id(ElementID(12)), button: .left, count: 1)), ("Wait 300", .wait(ms: 300)),
    ("Type \"hi\"", .type("hi")), ("Key return", .key([KeyChord([], .named(.return))])), ("Click \"Save\"", .clickElement(.label("Save"), button: .left, count: 1)),
    ("Done \"ok\"", .done("ok")),
])
func aCapitalisedCommandThatParsesStillRuns(_ line: String, _ expected: Command) {
    let r = ActionLanguage.parse(line)
    #expect(r.commands.map(\.command) == [expected], "\(line)")
    #expect(r.issues.isEmpty, "\(line)")
}
