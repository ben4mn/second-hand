import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
import SecondHandCore
@testable import SecondHandInput

@Suite struct EventTagTests {
    @Test func tagPacksAscii() {
        #expect(EventTag.pack(EventTag.ascii) == EventTag.value)
        #expect(EventTag.value == 0x0032_4E44_4841_4E44)
        #expect(EventTag.pack("") == 0)
    }

    @Test func factoryStampsEveryEventType() throws {
        let f = EventFactory()
        let events: [CGEvent?] = [
            f.move(to: CGPoint(x: 1, y: 2), dragging: nil, flags: []),
            f.move(to: CGPoint(x: 1, y: 2), dragging: .right, flags: []),
            f.mouse(.leftMouseDown, at: .zero, button: .left, clickState: 2, flags: .maskShift),
            f.key(0, down: true, flags: []),
            f.modifier(.cmd, flags: .maskCommand),
            f.unicode("hé", down: false),
            f.scroll(wheel1: -3, wheel2: 1, lines: true, at: CGPoint(x: 9, y: 9), flags: []),
        ]
        for e in events {
            let e = try #require(e)
            #expect(EventTag.isTagged(e))
            #expect(EventSnapshot(e).isTagged)
        }
        #expect(events[1]!.type == .rightMouseDragged)
        #expect(events[4]!.type == .flagsChanged)
        #expect(EventSnapshot(events[5]!).unicode == "hé")
        #expect(EventSnapshot(events[2]!).clickState == 2)
        let untagged = CGEvent(source: nil)!
        #expect(!EventTag.isTagged(untagged))
    }

    @Test func mouseTypeTable() {
        let all: [(MouseButton, EventFactory.MousePhase, CGEventType)] = [
            (.left, .down, .leftMouseDown), (.left, .up, .leftMouseUp), (.left, .drag, .leftMouseDragged),
            (.right, .down, .rightMouseDown), (.right, .up, .rightMouseUp), (.right, .drag, .rightMouseDragged),
            (.middle, .down, .otherMouseDown), (.middle, .up, .otherMouseUp), (.middle, .drag, .otherMouseDragged),
        ]
        for (b, p, t) in all { #expect(EventFactory.type(b, p) == t) }
    }

    @Test func snapshotDescriptions() {
        let f = EventFactory()
        for e in [f.key(1, down: true, flags: []), f.scroll(wheel1: 1, wheel2: 0, lines: true, at: .zero, flags: []),
                  f.mouse(.leftMouseDown, at: .zero, button: .left, clickState: 1, flags: [])] {
            #expect(!EventSnapshot(e!).description.isEmpty)
        }
        let names: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                                    .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .keyDown, .keyUp,
                                    .flagsChanged, .scrollWheel, .tapDisabledByTimeout]
        #expect(Set(names.map(\.name)).count == names.count)
        let a = EventSnapshot(f.key(1, down: true, flags: [])!)
        #expect(a == a)
        #expect(Set([a, a]).count == 1)
    }

    @Test func systemSinkTypeExists() {
        // Never posted on a developer Mac; only constructed.
        let s = SystemEventSink()
        #expect(s.location == .cghidEventTap)
    }
}

@Suite struct ChordPlannerTests {
    static let allModifierCombos: [KeyModifiers] = (0..<32).map { KeyModifiers(rawValue: UInt8($0)) }

    /// Simulates the steps and returns the modifiers left down.
    func simulate(_ steps: [KeyStep], held: KeyModifiers) -> (KeyModifiers, [CGKeyCode: Int]) {
        var mods = held
        var keys: [CGKeyCode: Int] = [:]
        for s in steps {
            switch s {
            case let .modifier(k, down, flags):
                if down { mods.insert(k.modifier!) } else { mods.remove(k.modifier!) }
                // The event's flags reflect the state after the change (held ∪ pressed).
                let expected = KeyCodes.flags(for: mods)
                if k.modifier != nil, !(down == false && held.contains(k.modifier!)) {
                    #expect(flags.rawValue & expected.rawValue == expected.rawValue || !down)
                }
            case let .key(c, down, _):
                keys[c, default: 0] += down ? 1 : -1
            case .text: break
            }
        }
        return (mods, keys)
    }

    @Test func everyNamedKeyWithEveryModifierCombo() throws {
        let layout = USKeyboardLayout()
        var planned = 0
        for key in NamedKey.allCases {
            for mods in Self.allModifierCombos {
                let steps = try ChordPlanner.plan(KeyChord(mods, .named(key)), layout: layout)
                planned += 1
                let (left, keys) = simulate(steps, held: [])
                #expect(left.isEmpty, "\(mods.names)+\(key.rawValue) leaves \(left.names)")
                #expect(keys.values.allSatisfy { $0 == 0 })
                let downs = steps.filter { if case .modifier(_, true, _) = $0 { true } else { false } }.count
                if let m = key.modifier {
                    // Tapped modifier: one down for each chord modifier, plus the tap itself.
                    #expect(downs == mods.subtracting(m).names.count + (mods.contains(m) ? 1 : 0) + 1)
                    continue
                }
                #expect(downs == mods.names.count)
                let keyDown = steps.first { if case .key(_, true, _) = $0 { true } else { false } }
                guard case let .key(code, _, flags)? = keyDown else { Issue.record("no key step"); continue }
                #expect(code == KeyCodes.code(for: key))
                let want = KeyCodes.flags(for: mods).union(KeyCodes.implicitFlags(for: key))
                #expect(flags.rawValue == want.rawValue, "\(mods.names)+\(key.rawValue)")
                // Modifiers press in canonical order and release in reverse.
                let order = steps.compactMap { s -> NamedKey? in if case let .modifier(k, true, _) = s { k } else { nil } }
                #expect(order == KeyCodes.modifierKeys.filter { mods.contains($0.0) }.map(\.1))
            }
        }
        #expect(planned == NamedKey.allCases.count * 32)
    }

    @Test func everyUSCharacterWithModifiers() throws {
        let layout = USKeyboardLayout()
        for (c, stroke) in USKeyboardLayout.table {
            for mods in [KeyModifiers.cmd, [.cmd, .opt], .ctrl] {
                let steps = try ChordPlanner.plan(KeyChord(mods, .character(c)), layout: layout)
                guard case let .key(code, true, flags)? = steps.first(where: { if case .key(_, true, _) = $0 { true } else { false } }) else {
                    Issue.record("no key for \(c)"); continue
                }
                #expect(code == stroke.keyCode)
                #expect(flags.contains(.maskShift) == stroke.shift)
                #expect(simulate(steps, held: []).0.isEmpty)
            }
        }
    }

    @Test func heldModifiersAreNotRepressed() throws {
        let steps = try ChordPlanner.plan(KeyChord([.cmd, .shift], .character("z")), held: [.cmd], layout: USKeyboardLayout())
        #expect(steps == [
            .modifier(.shift, down: true, flags: KeyCodes.flags(for: [.cmd, .shift])),
            .key(6, down: true, flags: KeyCodes.flags(for: [.cmd, .shift])),
            .key(6, down: false, flags: KeyCodes.flags(for: [.cmd, .shift])),
            .modifier(.shift, down: false, flags: KeyCodes.flags(for: [.cmd])),
        ])
        // A tapped modifier that is already held keeps its flag on the way up.
        let tap = try ChordPlanner.plan(KeyChord([], .named(.shift)), held: [.shift], layout: USKeyboardLayout())
        #expect(tap == [.modifier(.shift, down: true, flags: KeyCodes.flags(for: .shift)),
                        .modifier(.shift, down: false, flags: KeyCodes.flags(for: .shift))])
    }

    @Test func plusUsesShiftOnUS() throws {
        let steps = try ChordPlanner.plan(KeyChord(.cmd, .character("+")), layout: USKeyboardLayout())
        #expect(steps.first == .modifier(.cmd, down: true, flags: KeyCodes.flags(for: .cmd)))
        #expect(steps[1] == .modifier(.shift, down: true, flags: KeyCodes.flags(for: [.cmd, .shift])))
        #expect(steps[2] == .key(24, down: true, flags: KeyCodes.flags(for: [.cmd, .shift])))
    }

    @Test func unmappable() {
        #expect(throws: HandsError.unmappableKey("€")) {
            try ChordPlanner.plan(KeyChord(.cmd, .character("€")), layout: USKeyboardLayout())
        }
        #expect((try? ChordPlanner.plan(KeyChord([], .character("€")), layout: USKeyboardLayout())) == [.text("€")])
    }

    @Test func stepHashing() {
        let s: Set<KeyStep> = [.text("a"), .text("a"), .key(1, down: true, flags: []), .modifier(.cmd, down: true, flags: [])]
        #expect(s.count == 3)
        #expect(KeyStep.text("a") != .key(1, down: true, flags: []))
    }
}

@Suite struct KeyCodeTests {
    @Test func namedKeyCodesAreDistinct() {
        let codes = NamedKey.allCases.map { KeyCodes.code(for: $0) }
        #expect(Set(codes).count == codes.count)
        #expect(KeyCodes.code(for: .return) == 36)
        #expect(KeyCodes.code(for: .escape) == KeyCodes.escape)
        #expect(KeyCodes.code(for: .f20) == 90)
    }

    @Test func implicitFlags() {
        #expect(KeyCodes.implicitFlags(for: .up).contains(.maskNumericPad))
        #expect(KeyCodes.implicitFlags(for: .f5) == .maskSecondaryFn)
        #expect(KeyCodes.implicitFlags(for: .home) == .maskSecondaryFn)
        #expect(KeyCodes.implicitFlags(for: .return).isEmpty)
    }

    @Test func modifierFlags() {
        #expect(KeyCodes.flags(for: .cmd).contains(.maskCommand))
        #expect(KeyCodes.flags(for: .cmd).rawValue & 0x08 != 0)
        #expect(KeyCodes.flags(for: .fn) == .maskSecondaryFn)
        #expect(KeyCodes.flags(for: []).isEmpty)
        for (m, k) in KeyCodes.modifierKeys {
            #expect(KeyCodes.namedKey(for: m) == k)
            #expect(k.modifier == m)
        }
        #expect(KeyCodes.namedKey(for: [.cmd, .shift]) == nil)
    }

    @Test func usLayoutTable() {
        let us = USKeyboardLayout()
        #expect(us.stroke(for: "a") == KeyStroke(0))
        #expect(us.stroke(for: "A") == KeyStroke(0, shift: true))
        #expect(us.stroke(for: "?") == KeyStroke(44, shift: true))
        #expect(us.stroke(for: " ") == KeyStroke(49))
        #expect(us.stroke(for: "é") == nil)
        #expect(KeyStroke(1, shift: true, option: true).modifiers == [.shift, .opt])
    }

    @Test func layeredLayoutFallsThrough() {
        let custom = TableKeyboardLayout(["a": KeyStroke(12)])
        let l = LayeredKeyboardLayout([custom, USKeyboardLayout()])
        #expect(l.stroke(for: "a") == KeyStroke(12))
        #expect(l.stroke(for: "b") == KeyStroke(11))
        #expect(l.stroke(for: "€") == nil)
    }

    @MainActor
    @Test func systemLayoutReadsWithoutPosting() async {
        let layout = SystemKeyboardLayout.current()
        // Whatever the layout, the US fallback guarantees ASCII letters resolve.
        #expect(layout.stroke(for: "a") != nil)
        #expect(layout.stroke(for: "z") != nil)
        #expect(SystemKeyboardLayout.translate(layoutData: Data(), keyboardType: 0).isEmpty)
    }

    @Test func providers() async {
        let fixed = FixedKeyboardLayoutProvider()
        #expect(await fixed.layout().stroke(for: "q") == KeyStroke(12))
        let system = SystemKeyboardLayoutProvider(refreshInterval: 60)
        let a = await system.layout()
        let b = await system.layout() // cached
        #expect(a.stroke(for: "a") != nil && b.stroke(for: "a") != nil)
    }
}

@Suite struct TextChunkerTests {
    func joined(_ pieces: [TextChunker.Piece]) -> String {
        pieces.map { p -> String in
            switch p {
            case .text(let s): s
            case .key(.return): "\n"
            case .key(.tab): "\t"
            case .key: "?"
            }
        }.joined()
    }

    @Test func asciiChunksOfTwenty() {
        let text = String(repeating: "x", count: 10_000)
        let pieces = TextChunker.pieces(text)
        #expect(pieces.count == 500)
        #expect(pieces.allSatisfy { if case .text(let s) = $0 { s.utf16.count == 20 } else { false } })
        #expect(joined(pieces) == text)
    }

    @Test func emojiNeverSplit() {
        let family = "👨‍👩‍👧‍👦" // 11 UTF-16 units
        let text = String(repeating: family, count: 5) + "🇺🇸🇫🇷" + String(repeating: "😀", count: 15)
        let pieces = TextChunker.pieces(text)
        for case .text(let s) in pieces {
            #expect(s.utf16.count <= 20)
            #expect(s.unicodeScalars.first?.properties.isGraphemeExtend != true)
        }
        // Each family emoji stays whole: every chunk's characters are whole families or others.
        let chars = pieces.flatMap { p -> [Character] in if case .text(let s) = p { Array(s) } else { [] } }
        #expect(chars == Array(text))
        #expect(joined(pieces) == text)
    }

    @Test func combiningCharactersStayWithBase() {
        let text = String(repeating: "e\u{301}a\u{308}", count: 20)
        let pieces = TextChunker.pieces(text)
        let chars = pieces.flatMap { p -> [Character] in if case .text(let s) = p { Array(s) } else { [] } }
        #expect(chars == Array(text))
    }

    @Test func overlongClusterSplitsAtScalars() {
        let zalgo = "a" + String(repeating: "\u{301}", count: 30) // one cluster, 31 units
        let surrogates = String(repeating: "\u{1F600}\u{200D}", count: 8) // one cluster of 24 units
        for text in [zalgo, surrogates] {
            let pieces = TextChunker.pieces(text)
            #expect(pieces.count == 2)
            for case .text(let s) in pieces {
                #expect(s.utf16.count <= 20)
                #expect(String(decoding: Array(s.utf16), as: UTF16.self) == s) // no broken surrogates
            }
            #expect(joined(pieces).unicodeScalars.elementsEqual(text.unicodeScalars))
        }
    }

    @Test func newlinesAndTabs() {
        #expect(TextChunker.pieces("a\r\nb\rc\nd\te") == [
            .text("a"), .key(.return), .text("b"), .key(.return), .text("c"), .key(.return), .text("d"), .key(.tab), .text("e"),
        ])
        #expect(TextChunker.pieces("") == [])
        #expect(TextChunker.pieces("\n\n") == [.key(.return), .key(.return)])
    }

    @Test func customLimit() {
        #expect(TextChunker.pieces("abcdef", limit: 4) == [.text("abcd"), .text("ef")])
        #expect(TextChunker.pieces("abc", limit: 0) == [.text("ab"), .text("c")]) // floor of 2 units
    }
}

@Suite struct MotionTests {
    let profile = MotionProfile()

    @Test func calibratedAt600() {
        #expect(abs(profile.duration(distance: 600, speed: .fast) - 600.0 / 5200) < 1e-12)
        #expect(abs(profile.duration(distance: 600, speed: .smooth) - 600.0 / 2600) < 1e-12)
        #expect(profile.duration(distance: 600, speed: .instant) == 0)
        #expect(profile.duration(distance: 0.2, speed: .smooth) == 0)
        #expect(profile.speed(.instant) == .infinity)
    }

    @Test func logScaledMonotonicAndClamped() {
        var last = 0.0
        for d in stride(from: 1.0, through: 20_000, by: 37) {
            let t = profile.duration(distance: d, speed: .fast)
            #expect(t >= last)
            #expect(t >= profile.minDuration)
            #expect(t <= profile.maxDurationFactor * 600 / 5200 + 1e-12)
            last = t
        }
        // Sub-linear: ten times the distance is far less than ten times the time.
        #expect(profile.duration(distance: 1200, speed: .smooth) < 2 * profile.duration(distance: 600, speed: .smooth))
        #expect(profile.duration(distance: 60, speed: .smooth) > 0.1 * profile.duration(distance: 600, speed: .smooth))
    }

    @Test func stepTimeline() {
        let from = CGPoint(x: 10, y: 10), to = CGPoint(x: 610, y: 10)
        let steps = profile.steps(from: from, to: to, speed: .smooth)
        let total = profile.duration(distance: 600, speed: .smooth)
        #expect(steps.count == max(profile.minSteps, Int((total * profile.stepRate).rounded(.up))))
        #expect(steps.last?.point == to)
        #expect(abs(steps.last!.at - total) < 1e-12)
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0.at < $1.at && $0.point.x <= $1.point.x })
        // Ease-in-out: the first and last intervals are shorter than the middle one.
        let xs = [from.x] + steps.map(\.point.x)
        let deltas = zip(xs, xs.dropFirst()).map { $1 - $0 }
        #expect(deltas.first! < deltas[deltas.count / 2])
        #expect(deltas.last! < deltas[deltas.count / 2])
    }

    @Test func shortMovesStillHaveMinSteps() {
        let steps = profile.steps(from: .zero, to: CGPoint(x: 3, y: 4), speed: .fast)
        #expect(steps.count == profile.minSteps)
        #expect(profile.steps(from: .zero, to: CGPoint(x: 3, y: 4), speed: .instant).count == 1)
        #expect(profile.steps(from: .zero, to: .zero, speed: .smooth) == [MotionStep(point: .zero, at: 0)])
    }

    @Test func easing() {
        #expect(MotionProfile.easeInOut(0) == 0)
        #expect(MotionProfile.easeInOut(1) == 1)
        #expect(MotionProfile.easeInOut(0.5) == 0.5)
    }

    @Test func executorFollowsTimeline() async {
        var config = InputExecutor.Configuration.instant
        config.defaultSpeed = .smooth
        let rig = Rig(config: config)
        let t0 = rig.clock.now()
        await rig.run(.move(to: ActionPoint(600, 0), speed: nil))
        let steps = profile.steps(from: .zero, to: CGPoint(x: 600, y: 0), speed: .smooth)
        let times = rig.events.map { Double($0.time - t0.nanoseconds) / 1e9 }
        #expect(times.count == steps.count)
        for (t, s) in zip(times, steps) { #expect(abs(t - s.at) < 1e-6) }
        #expect(rig.events.map(\.location) == steps.map(\.point))
    }
}

@Suite struct HeldStateTests {
    @Test func bookkeeping() {
        var h = HeldState()
        #expect(h.isEmpty)
        h.press(modifier: .cmd)
        h.press(modifier: .cmd)
        h.press(modifier: .shift)
        h.press(key: 4)
        h.press(key: 4)
        h.press(button: .right)
        #expect(h.modifiers == [.cmd, .shift])
        #expect(h.keys == [4])
        #expect(h.dragButton == .right)
        #expect(h.modifierSet == [.cmd, .shift])
        #expect(h.flags.contains([.maskCommand, .maskShift]))
        h.release(modifier: .cmd)
        h.release(key: 4)
        h.release(button: .right)
        #expect(h.modifiers == [.shift])
        h.release(modifier: .shift)
        #expect(h.isEmpty)
    }
}
