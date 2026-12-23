import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// MARK: - Helpers

/// Deterministic RNG for property tests.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func parseOne(_ line: String) -> Command? {
    let r = ActionLanguage.parse(line)
    return r.commands.count == 1 ? r.commands[0].command : nil
}

func p(_ x: Int, _ y: Int) -> ActionPoint { ActionPoint(x, y) }

// MARK: - Table-driven grammar

struct GrammarCase: CustomTestStringConvertible, Sendable {
    let line: String
    let expected: Command
    var testDescription: String { line }
}

let grammarCases: [GrammarCase] = [
    .init(line: "frame 12", expected: .frame(FrameID(12))),
    .init(line: "frame f7", expected: .frame(FrameID(7))),
    .init(line: "move 10,20", expected: .move(to: p(10, 20), speed: nil)),
    .init(line: "move 10, 20 smooth", expected: .move(to: p(10, 20), speed: .smooth)),
    .init(line: "move (5,6) instant", expected: .move(to: p(5, 6), speed: .instant)),
    .init(line: "click", expected: .click(at: nil, button: .left, count: 1)),
    .init(line: "click 100,200", expected: .click(at: p(100, 200), button: .left, count: 1)),
    .init(line: "click 100,200 right x2", expected: .click(at: p(100, 200), button: .right, count: 2)),
    .init(line: "click x3 middle", expected: .click(at: nil, button: .middle, count: 3)),
    .init(line: "click 100 200", expected: .click(at: p(100, 200), button: .left, count: 1)),
    .init(line: "double-click 1,2", expected: .click(at: p(1, 2), button: .left, count: 2)),
    .init(line: "right-click 1,2", expected: .click(at: p(1, 2), button: .right, count: 1)),
    .init(line: "drag 1,2 -> 3,4", expected: .drag(from: p(1, 2), to: p(3, 4))),
    .init(line: "drag 1,2 to 3,4", expected: .drag(from: p(1, 2), to: p(3, 4))),
    .init(line: "drag 1,2 → 3,4", expected: .drag(from: p(1, 2), to: p(3, 4))),
    .init(line: "scroll 5", expected: .scroll(dy: 5, dx: 0, at: nil)),
    .init(line: "scroll -3,2 at 50,60", expected: .scroll(dy: -3, dx: 2, at: p(50, 60))),
    .init(line: "scroll up 4", expected: .scroll(dy: -4, dx: 0, at: nil)),
    .init(line: "scroll right", expected: .scroll(dy: 0, dx: 3, at: nil)),
    .init(line: "type \"hello\"", expected: .type("hello")),
    .init(line: #"type "a \"q\" \\ \n\t\u00e9\ud83d\ude00""#, expected: .type("a \"q\" \\ \n\t\u{e9}\u{1F600}")),
    .init(line: #"type "C:\Users\x""#, expected: .type(#"C:\Users\x"#)),
    .init(line: "type \"unterminated", expected: .type("unterminated")),
    .init(line: "key cmd+shift+t", expected: .key([KeyChord([.cmd, .shift], .character("t"))])),
    .init(line: "key shift+cmd+T", expected: .key([KeyChord([.cmd, .shift], .character("t"))])),
    .init(line: "key cmd+a cmd+c", expected: .key([KeyChord([.cmd], .character("a")), KeyChord([.cmd], .character("c"))])),
    .init(line: "key enter", expected: .key([KeyChord([], .named(.return))])),
    .init(line: "key cmd++", expected: .key([KeyChord([.cmd], .character("+"))])),
    .init(line: "key cmd+plus", expected: .key([KeyChord([.cmd], .character("+"))])),
    .init(line: "key cmd+,", expected: .key([KeyChord([.cmd], .character(","))])),
    .init(line: "key alt+f4", expected: .key([KeyChord([.opt], .named(.f4))])),
    .init(line: "press esc", expected: .key([KeyChord([], .named(.escape))])),
    .init(line: "key shift", expected: .key([KeyChord([], .named(.shift))])),
    .init(line: "hold shift", expected: .hold(.key(.named(.shift)))),
    .init(line: "hold mouse", expected: .hold(.mouse(.left))),
    .init(line: "hold mouse right", expected: .hold(.mouse(.right))),
    .init(line: "release all", expected: .release(.all)),
    .init(line: "release cmd", expected: .release(.key(.named(.cmd)))),
    .init(line: "release mouse", expected: .release(.mouse(.left))),
    .init(line: "wait 300", expected: .wait(ms: 300)),
    .init(line: "wait 300ms", expected: .wait(ms: 300)),
    .init(line: "wait 1.5s", expected: .wait(ms: 1500)),
    .init(line: "wait-change", expected: .waitChange(timeoutMs: nil)),
    .init(line: "wait-change 5000", expected: .waitChange(timeoutMs: 5000)),
    .init(line: "wait_change 2s", expected: .waitChange(timeoutMs: 2000)),
    .init(line: "say \"hi\"", expected: .say("hi")),
    .init(line: "ask \"which one?\"", expected: .ask("which one?")),
    .init(line: "confirm \"send email\"", expected: .confirm(reason: "send email", at: nil)),
    .init(line: "confirm \"delete\" 10,20", expected: .confirm(reason: "delete", at: p(10, 20))),
    .init(line: "done \"all set\"", expected: .done("all set")),
    .init(line: "done", expected: .done("")),
    .init(line: "point 1,2", expected: .point(p(1, 2), label: nil)),
    .init(line: "point 1,2 \"here\"", expected: .point(p(1, 2), label: "here")),
    .init(line: "circle 10,20,30", expected: .circle(center: p(10, 20), radius: 30)),
    .init(line: "arrow 1,2 -> 3,4", expected: .arrow(from: p(1, 2), to: p(3, 4))),
    .init(line: "box 1,2,3,4", expected: .box(ActionRect(x: 1, y: 2, width: 3, height: 4))),
    .init(line: "label 5,6 \"Save\"", expected: .label(p(5, 6), text: "Save")),
    .init(line: "clear", expected: .clear),
    .init(line: "open-app \"Calculator\"", expected: .openApp("Calculator")),
    .init(line: "open-app \"Visual Studio Code\"", expected: .openApp("Visual Studio Code")),
    .init(line: "open-app \"com.apple.calculator\"", expected: .openApp("com.apple.calculator")),
    // Tolerance
    .init(line: "  CLICK 1,2  ", expected: .click(at: p(1, 2), button: .left, count: 1)),
    .init(line: "- click 1,2", expected: .click(at: p(1, 2), button: .left, count: 1)),
    .init(line: "3. click 1,2", expected: .click(at: p(1, 2), button: .left, count: 1)),
    .init(line: "click 1,2 # the OK button", expected: .click(at: p(1, 2), button: .left, count: 1)),
    .init(line: "click 10.6,20.2", expected: .click(at: p(11, 20), button: .left, count: 1)),
    .init(line: "type \"x\" trailing", expected: .type("x")),
]

@Test(arguments: grammarCases)
func grammar(_ c: GrammarCase) {
    #expect(parseOne(c.line) == c.expected)
}

@Test(arguments: [
    ("click the Save button", ParseIssue.Kind.invalidArguments),
    ("move", .invalidArguments),
    ("move 1", .invalidArguments),
    ("drag 1,2", .invalidArguments),
    ("type hello", .invalidArguments),
    ("key cmd+nonsense", .invalidArguments),
    ("key", .invalidArguments),
    ("wait -5", .invalidArguments),
    ("wait soon", .invalidArguments),
    ("frame x", .invalidArguments),
    ("circle 1,2,-3", .invalidArguments),
    ("click 99999999999,1", .invalidArguments),
    ("clear now", .invalidArguments),
    ("open-app Calculator", .invalidArguments),
    ("open-app \"Calculator\" now", .invalidArguments),
    ("open-app \"Calculator\" 10,10", .invalidArguments),
    ("open-app", .invalidArguments),
    ("open-app \"\"", .invalidArguments),
    ("open-app \"  \"", .invalidArguments),
    ("I will now click the button.", .notACommand),
    ("Done.", .notACommand),
])
func invalidLines(_ line: String, _ kind: ParseIssue.Kind) {
    let r = ActionLanguage.parse(line)
    #expect(r.commands.isEmpty, "\(line)")
    #expect(r.issues.map(\.kind) == [kind], "\(line)")
}

@Test func ignoredLines() {
    let r = ActionLanguage.parse("\n   \n# comment\n```\n```text\n~~~\n")
    #expect(r.commands.isEmpty)
    #expect(r.issues.isEmpty)
}

@Test func repairsAreReported() {
    let r = ActionLanguage.parse("type \"open\nclick 1.5,2\n")
    #expect(r.commands.count == 2)
    #expect(r.issues.map(\.kind) == [.repaired, .repaired])
    #expect(r.issues.map(\.seq) == [1, 2])
}

@Test func proseAndFencesAround() {
    let text = """
    Sure! I'll open the menu first.

    ```
    frame 3
    click 10,20
    wait-change
    ```
    Then I'm done.
    done "opened"
    """
    let r = ActionLanguage.parse(text)
    #expect(r.commands.map(\.command) == [.frame(FrameID(3)), .click(at: p(10, 20), button: .left, count: 1), .waitChange(timeoutMs: nil), .done("opened")])
    #expect(r.commands.map(\.seq) == [1, 2, 3, 4])
    #expect(r.issues.allSatisfy { $0.kind == .notACommand })
}

@Test func frameBinding() {
    let r = ActionLanguage.parse("click 1,1\nframe 5\nclick 2,2\nframe 6\ntype \"a\"\n", initialFrame: FrameID(4))
    #expect(r.commands.map(\.frame) == [FrameID(4), FrameID(5), FrameID(5), FrameID(6), FrameID(6)])
}

@Test func crlfLines() {
    let r = ActionLanguage.parse("click 1,2\r\nwait 5\r\n")
    #expect(r.commands.map(\.command) == [.click(at: p(1, 2), button: .left, count: 1), .wait(ms: 5)])
    #expect(r.commands[0].sourceLine == "click 1,2")
}

@Test func lineTooLongIsDropped() {
    var parser = ActionStreamParser(options: .init(maxLineBytes: 100))
    var out = parser.feed(String(repeating: "z", count: 150))
    out += parser.feed(String(repeating: "z", count: 150) + "\nclick 1,2\n")
    out += parser.finish()
    #expect(out.map(\.command) == [.click(at: p(1, 2), button: .left, count: 1)])
    let issues = parser.takeIssues()
    #expect(issues.map(\.kind) == [.lineTooLong])
    #expect(issues.first?.line == 1)
    // Long type lines are never dropped.
    var p2 = ActionStreamParser(options: .init(instantTyping: false, maxLineBytes: 100))
    let long = String(repeating: "y", count: 500)
    let typed = p2.feed("type \"\(long)\"\n")
    #expect(typed.map(\.command) == [.type(long)])
}

// MARK: - Streaming

@Test func instantTypingStreamsFragments() {
    var parser = ActionStreamParser()
    #expect(parser.feed("frame 2\nty").map(\.command) == [.frame(FrameID(2))])
    #expect(parser.feed("pe \"hel").map(\.command) == [.typeDelta("hel")])
    // Escape split across chunks is held back until complete.
    #expect(parser.feed("lo \\u00").map(\.command) == [.typeDelta("lo ")])
    #expect(parser.feed("e9!\"").map(\.command) == [.typeDelta("\u{e9}!")])
    let end = parser.feed("\nclick 1,1\n")
    #expect(end.map(\.command) == [.type("hello \u{e9}!"), .click(at: p(1, 1), button: .left, count: 1)])
    #expect(end[0].textAlreadyStreamed)
    #expect(end[0].seq == 2)
    #expect(end[0].frame == FrameID(2))
    #expect(!end[1].textAlreadyStreamed)
}

/// `open-app` runs only once its line is complete.
@Test func openAppWaitsForItsWholeLine() {
    var parser = ActionStreamParser()
    #expect(parser.feed("open-app \"Calcu").isEmpty)
    #expect(parser.feed("lator\"").isEmpty, "the line is not complete yet")
    #expect(parser.feed(" \n").map(\.command) == [.openApp("Calculator")])
    var strict = ActionStreamParser()
    #expect(strict.feed("open-app \"Calculator\" and then type\n").isEmpty)
    #expect(strict.takeIssues().map(\.kind) == [.invalidArguments])
}

@Test func instantTypingOff() {
    var parser = ActionStreamParser(options: .init(instantTyping: false))
    #expect(parser.feed("type \"hel").isEmpty)
    let out = parser.feed("lo\"\n")
    #expect(out.map(\.command) == [.type("hello")])
    #expect(!out[0].textAlreadyStreamed)
}

@Test func finishFlushesLastLine() {
    var parser = ActionStreamParser()
    #expect(parser.feed("done \"ok\"").isEmpty)
    #expect(parser.finish().map(\.command) == [.done("ok")])
    // Reusable; sequence keeps counting.
    let again = parser.feed("clear\n")
    #expect(again.map(\.seq) == [2])
}

@Test func finishClosesStreamingType() {
    var parser = ActionStreamParser()
    #expect(parser.feed("type \"abc").map(\.command) == [.typeDelta("abc")])
    let out = parser.finish()
    #expect(out.map(\.command) == [.type("abc")])
    #expect(out[0].textAlreadyStreamed)
}

// MARK: - Random programs

func randomString(_ rng: inout SplitMix64) -> String {
    let pool: [String] = ["a", "b", "Z", " ", "\"", "\\", "\n", "\t", "é", "😀", "e\u{301}", "#", "->", ",", "日本", "\u{1}", "/"]
    return (0..<Int.random(in: 0...8, using: &rng)).map { _ in pool.randomElement(using: &rng)! }.joined()
}

func randomPoint(_ rng: inout SplitMix64) -> ActionPoint { ActionPoint(Int.random(in: 0...3000, using: &rng), Int.random(in: 0...2000, using: &rng)) }

func randomKey(_ rng: inout SplitMix64) -> Key {
    if Bool.random(using: &rng) { return .named(NamedKey.allCases.randomElement(using: &rng)!) }
    return .character(Array("abcz09/.,;'[]=-`+#").randomElement(using: &rng)!)
}

func randomCommand(_ rng: inout SplitMix64) -> Command {
    switch Int.random(in: 0..<24, using: &rng) {
    case 0: return .frame(FrameID(UInt64.random(in: 0...1_000_000, using: &rng)))
    case 1: return .move(to: randomPoint(&rng), speed: [nil, .instant, .fast, .smooth].randomElement(using: &rng)!)
    case 2: return .click(at: Bool.random(using: &rng) ? randomPoint(&rng) : nil, button: MouseButton.allCases.randomElement(using: &rng)!, count: Int.random(in: 1...3, using: &rng))
    case 3: return .drag(from: randomPoint(&rng), to: randomPoint(&rng))
    case 4: return .scroll(dy: Int.random(in: -20...20, using: &rng), dx: Int.random(in: -5...5, using: &rng), at: Bool.random(using: &rng) ? randomPoint(&rng) : nil)
    case 5: return .type(randomString(&rng))
    case 6:
        return .key((1...Int.random(in: 1...3, using: &rng)).map { _ in
            KeyChord(KeyModifiers(rawValue: UInt8.random(in: 0...31, using: &rng)), randomKey(&rng))
        })
    case 7: return .hold(Bool.random(using: &rng) ? .key(randomKey(&rng)) : .mouse(MouseButton.allCases.randomElement(using: &rng)!))
    case 8: return .release([.all, .key(randomKey(&rng)), .mouse(.right)].randomElement(using: &rng)!)
    case 9: return .wait(ms: Int.random(in: 0...10_000, using: &rng))
    case 10: return .waitChange(timeoutMs: Bool.random(using: &rng) ? Int.random(in: 0...10_000, using: &rng) : nil)
    case 11: return .say(randomString(&rng))
    case 12: return .ask(randomString(&rng))
    case 13: return .confirm(reason: randomString(&rng), at: Bool.random(using: &rng) ? randomPoint(&rng) : nil)
    case 14: return .done(randomString(&rng))
    case 15: return .point(randomPoint(&rng), label: Bool.random(using: &rng) ? randomString(&rng) : nil)
    case 16: return .circle(center: randomPoint(&rng), radius: Int.random(in: 0...500, using: &rng))
    case 17: return .arrow(from: randomPoint(&rng), to: randomPoint(&rng))
    case 18: return .box(ActionRect(x: Int.random(in: 0...2000, using: &rng), y: Int.random(in: 0...2000, using: &rng), width: Int.random(in: 0...900, using: &rng), height: Int.random(in: 0...900, using: &rng)))
    case 19: return .label(randomPoint(&rng), text: randomString(&rng))
    case 20: return .clear
    case 21: return .openApp("App " + randomString(&rng))
    case 22:
        let id = ElementID(Int.random(in: 1...500, using: &rng)), label = "L" + randomString(&rng)
        let target: ElementTarget = [.id(id), .label(label), .idAndLabel(id, label)].randomElement(using: &rng)!
        return .clickElement(target, button: MouseButton.allCases.randomElement(using: &rng)!, count: Int.random(in: 1...3, using: &rng))
    default: return .type(String(repeating: "long text ", count: Int.random(in: 1...30, using: &rng)))
    }
}

func randomNoiseLine(_ rng: inout SplitMix64) -> String {
    let pool = ["Sure, here's the plan.", "```", "```swift", "# note", "", "   ", "click the button", "Done.", "- step one", "typo \"x\"", "\u{0}\u{7f}", "frame", "type", "key +", "scroll at", "wait-change soon"]
    return pool.randomElement(using: &rng)!
}

/// Splits at random unicode-scalar boundaries (may split grapheme clusters and CRLF).
func randomChunks(_ text: String, _ rng: inout SplitMix64) -> [String] {
    let scalars = Array(text.unicodeScalars)
    var chunks: [String] = []
    var i = 0
    while i < scalars.count {
        let n = Int.random(in: 1...max(1, Int.random(in: 1...12, using: &rng)), using: &rng)
        var s = ""
        s.unicodeScalars.append(contentsOf: scalars[i..<min(scalars.count, i + n)])
        chunks.append(s)
        i += n
    }
    return chunks
}

struct Normalized: Equatable {
    var commands: [ParsedCommand]
    var issues: [ParseIssue]
}

/// Feeds chunks; drops `typeDelta` fragments after checking they concatenate to the
/// final text, and clears `textAlreadyStreamed`.
func run(_ chunks: [String], instantTyping: Bool) -> Normalized {
    var parser = ActionStreamParser(options: .init(instantTyping: instantTyping))
    var out: [ParsedCommand] = []
    for c in chunks { out += parser.feed(c) }
    out += parser.finish()
    var pending: [Int: String] = [:]
    var final: [ParsedCommand] = []
    for c in out {
        if case .typeDelta(let s) = c.command {
            pending[c.seq, default: ""] += s
            continue
        }
        if c.textAlreadyStreamed, case .type(let full) = c.command {
            #expect((pending[c.seq] ?? "") == full, "fragments must concatenate: \(String(reflecting: pending[c.seq])) vs \(String(reflecting: full)) chunks \(chunks.count)")
            pending[c.seq] = nil
        }
        final.append(ParsedCommand(seq: c.seq, frame: c.frame, sourceLine: c.sourceLine, command: c.command))
    }
    #expect(pending.isEmpty)
    return Normalized(commands: final, issues: parser.takeIssues())
}

@Test func chunkingNeverChangesOutput() {
    var rng = SplitMix64(seed: 0xC0FFEE)
    for _ in 0..<300 {
        var lines: [String] = []
        for _ in 0..<Int.random(in: 1...15, using: &rng) {
            if Int.random(in: 0..<4, using: &rng) == 0 {
                lines.append(randomNoiseLine(&rng))
            } else {
                var l = randomCommand(&rng).line
                if Int.random(in: 0..<6, using: &rng) == 0 { l = "- " + l }
                lines.append(l)
            }
        }
        let sep = Bool.random(using: &rng) ? "\r\n" : "\n"
        var text = lines.joined(separator: sep)
        if Bool.random(using: &rng) { text += sep }

        let whole = run([text], instantTyping: false)
        for _ in 0..<4 {
            let chunks = randomChunks(text, &rng)
            #expect(run(chunks, instantTyping: false) == whole)
            #expect(run(chunks, instantTyping: true) == whole)
        }
        let byScalar = text.unicodeScalars.map { String($0) }
        #expect(run(byScalar, instantTyping: true) == whole)
    }
}

@Test func serializerRoundTrips() {
    var rng = SplitMix64(seed: 42)
    for _ in 0..<3000 {
        let c = randomCommand(&rng)
        let line = c.line
        #expect(!line.contains("\n"))
        #expect(parseOne(line) == c, "\(line)")
    }
    for c in grammarCases.map(\.expected) {
        #expect(parseOne(c.line) == c, "\(c.line)")
    }
}

@Test func garbageNeverCrashesAndGoodLinesSurvive() {
    var rng = SplitMix64(seed: 7)
    for _ in 0..<500 {
        var text = ""
        var expected: [Command] = []
        for _ in 0..<Int.random(in: 1...10, using: &rng) {
            if Bool.random(using: &rng) {
                let len = Int.random(in: 0...60, using: &rng)
                var junk = ""
                for _ in 0..<len {
                    // Random scalars, but never a newline and never starting a command keyword.
                    var v = UInt32.random(in: 0x20...0x2FF, using: &rng)
                    if v == 0x0A { v = 0x21 }
                    junk.unicodeScalars.append(Unicode.Scalar(v)!)
                }
                text += "~" + junk + "\n"
            } else {
                let c = randomCommand(&rng)
                expected.append(c)
                text += c.line + "\n"
            }
        }
        var parser = ActionStreamParser()
        var out: [ParsedCommand] = []
        for chunk in randomChunks(text, &rng) { out += parser.feed(chunk) }
        out += parser.finish()
        let commands = out.filter { if case .typeDelta = $0.command { false } else { true } }.map(\.command)
        #expect(commands == expected)
    }
}

// MARK: - Prompt

@Test func promptLoadsForBothSpaces() throws {
    let template = try ActionLanguagePrompt.template()
    #expect(template.contains("{{COORDINATES}}"))
    let px = try ActionLanguagePrompt.render(coordinateSpace: .pixels)
    let norm = try ActionLanguagePrompt.render(coordinateSpace: .norm1000)
    #expect(!px.contains("{{"))
    #expect(px.contains("pixels"))
    #expect(norm.contains("1000"))
    #expect(px != norm)
    for kw in ["frame", "move", "click", "drag", "scroll", "type", "key", "hold", "release", "wait-change", "say", "ask", "confirm", "done", "point", "circle", "arrow", "box", "label", "clear"] {
        #expect(px.contains(kw), "prompt mentions \(kw)")
    }
}

/// The prompt asks for whole steps in one reply, as the loop now keeps a turn going after
/// open-app, shortcuts, Return and Tab; the confirm rule is unchanged.
@Test func promptAsksForTheWholeStepInOneReply() throws {
    let flat = try ActionLanguagePrompt.render(coordinateSpace: .pixels).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    for rule in ["Do the whole step in one reply: write every command you are sure of",
                 "You may keep going after `open-app`, a shortcut, Return or Tab when you know where the keyboard focus will be",
                 "`open-app \"Safari\"`, `key cmd+l`, `type \"example.com\"`, `key return` in one reply",
                 "Second Hand checks the focus before each keyboard command and holds the rest back when the focus is not where it should be; a new frame follows.",
                 "A new frame comes after every turn, taken when the screen has settled. Do not spend a turn on `wait-change` alone.",
                 "Write `done` only once a picture shows the task is complete.",
                 "After any command that acts (keys, typing, clicks, scrolls, `open-app`), end your reply and look at the new frame: Second Hand does not take a `done` in the same reply as such a command.",
                 "Do not narrate routine steps with `say`.",
                 "Use `confirm` before anything destructive, irreversible, or involving money, messages to other people, or account settings."] {
        #expect(flat.contains(rule), "\(rule)")
    }
    #expect(!flat.contains("end your turn"), "open-app, Return, Escape, Tab and shortcuts no longer end the turn")
    #expect(!flat.contains("stop and look"))
}

/// The prompt tells the model about the element list: what it is, to click a listed element
/// by its label, by id only where a line shows one, coordinates for the rest, and that the
/// list belongs to the newest picture only.
@Test func promptTellsTheModelToClickListedElementsByLabel() throws {
    let flat = try ActionLanguagePrompt.render(coordinateSpace: .pixels).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    for rule in ["Each picture may come with a list of the elements you can click, one per line, such as `button \"Save\" 412,88`.",
                 "Click a listed element by its label: `click \"Save\"`.",
                 "Second Hand finds that element again right before it clicks, so the click cannot miss it.",
                 "A line that starts with an id, such as `e7 button \"\" 300,40`, has no label of its own to click by: use `click e7`.",
                 "Use coordinates only for things the list does not hold.",
                 "The list belongs to the newest picture only.",
                 "click \"Label\" [right] [x2] click the listed element with this label (preferred)",
                 "click eN [right] [x2] click a listed element that shows an id",
                 "and `click \"Label\"` when a button is in the list."] {
        #expect(flat.contains(rule), "\(rule)")
    }
    #expect(!flat.contains("click by id"))
    // The examples in the prompt parse as clicks on listed elements.
    var parser = ActionStreamParser()
    #expect(parser.feed("click \"Save\"\nclick e7\n").map(\.command) == [.clickElement(.label("Save"), button: .left, count: 1),
                                                                         .clickElement(.id(ElementID(7)), button: .left, count: 1)])
}

/// `doneUnseen` gives the actor the earlier rule: `done` at once after keys and clicks on
/// listed elements. Each prompt has one rule and no placeholder.
@Test func promptSaysWhichDoneRuleHolds() throws {
    let looking = try ActionLanguagePrompt.render(coordinateSpace: .pixels).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let atOnce = try ActionLanguagePrompt.render(coordinateSpace: .pixels, doneUnseen: true).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(!looking.contains("{{") && !atOnce.contains("{{"))
    #expect(looking.contains("Second Hand does not take a `done` in the same reply as such a command."))
    #expect(!looking.contains("write `done` in the same reply"))
    #expect(atOnce.contains("After keyboard commands, write `done` in the same reply when the last one plainly completes the task, "
                            + "and after clicks on listed elements (`click \"Save\"`) too."))
    #expect(atOnce.contains("After clicks by coordinates, drags or scrolls, look at the new frame first"))
    #expect(!atOnce.contains("does not take a `done`"))
    #expect(try ActionLanguagePrompt.render(coordinateSpace: .pixels, doneUnseen: false) == ActionLanguagePrompt.render(coordinateSpace: .pixels))
}
