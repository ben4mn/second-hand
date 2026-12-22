import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// Clicking by element id (`click e7`) and the frame prefix on one line (`frame 1 click 5,5`).

private func e(_ n: Int) -> ElementID { ElementID(n) }

/// The commands of `text`, without line numbers: (seq, frame, source line, command).
private func commands(_ text: String, initialFrame: FrameID? = nil) -> [ParsedCommand] {
    ActionLanguage.parse(text, initialFrame: initialFrame).commands
}

// MARK: - Element ids

@Test(arguments: [
    ("click e7", Command.clickElement(e(7), button: .left, count: 1)),
    ("click E7", .clickElement(e(7), button: .left, count: 1)),
    ("Click e12", .clickElement(e(12), button: .left, count: 1)),
    ("double-click e3", .clickElement(e(3), button: .left, count: 2)),
    ("doubleclick e3", .clickElement(e(3), button: .left, count: 2)),
    ("right-click e4", .clickElement(e(4), button: .right, count: 1)),
    ("rclick e4", .clickElement(e(4), button: .right, count: 1)),
    ("triple-click e5", .clickElement(e(5), button: .left, count: 3)),
    ("click e7 right x2", .clickElement(e(7), button: .right, count: 2)),
    ("click e7 x3 middle", .clickElement(e(7), button: .middle, count: 3)),
    ("click e07", .clickElement(e(7), button: .left, count: 1)),
    ("- click e9", .clickElement(e(9), button: .left, count: 1)),
    ("  2. click e9  ", .clickElement(e(9), button: .left, count: 1)),
    ("click e9 # the OK button", .clickElement(e(9), button: .left, count: 1)),
    ("click e150", .clickElement(e(150), button: .left, count: 1)),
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
    #expect(Command.clickElement(e(7), button: .left, count: 1).line == "click e7")
    #expect(Command.clickElement(e(3), button: .right, count: 2).line == "click e3 right x2")
    var rng = SplitMix64(seed: 0xE1E)
    for _ in 0..<500 {
        let c = Command.clickElement(e(Int.random(in: 1...9999, using: &rng)), button: MouseButton.allCases.randomElement(using: &rng)!,
                                     count: Int.random(in: 1...10, using: &rng))
        #expect(parseOne(c.line) == c, "\(c.line)")
    }
}

@Test func elementClicksAreClicks() {
    let c = Command.clickElement(e(7), button: .right, count: 1)
    #expect(c.keyword == "click" && c.category == .pointer && c.isInput)
    #expect(c.anchor == nil, "the point is known only once the element is found again")
    #expect(c.element == e(7))
    #expect(c.resolved(at: ActionPoint(412, 88)) == .click(at: ActionPoint(412, 88), button: .right, count: 1))
    #expect(Command.click(at: nil, button: .left, count: 1).element == nil)
    #expect(Command.key([KeyChord([], .named(.return))]).resolved(at: ActionPoint(1, 1)) == .key([KeyChord([], .named(.return))]))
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
                                 .click(at: p(3, 3), button: .left, count: 1), .frame(FrameID(6)), .clickElement(e(2), button: .left, count: 1),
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
