import Carbon.HIToolbox
import CoreGraphics
import Synchronization
import Testing
import SecondHandCore
@testable import SecondHandInput

// T1: `type` types the way a person does. Each character the current layout makes with one
// key press (with or without Shift or Option) is a real key down and up with that key code,
// so apps that read key codes (Calculator) see it; only characters the layout cannot make go
// as Unicode-only events.

/// The key downs as (key code, shift held, text).
private func downs(_ events: [EventSnapshot]) -> [(Int64, Bool, String)] {
    events.filter { $0.type == .keyDown }.map { ($0.keyCode, $0.flags.contains(.maskShift), $0.unicode) }
}

private func layoutProvider(capsLock: Bool = false, typing: any KeyboardLayout = USKeyboardLayout()) -> TestLayouts {
    TestLayouts(chords: USKeyboardLayout(), typing: typing, capsLock: capsLock)
}

struct TestLayouts: KeyboardLayoutProviding {
    let chords: any KeyboardLayout
    let typing: any KeyboardLayout
    let capsLock: Bool
    func layout() async -> any KeyboardLayout { chords }
    func typingLayout() async -> any KeyboardLayout { typing }
    func capsLockIsOn() async -> Bool { capsLock }
}

@Suite struct TypingKeysTests {
    @Test func digitsAndOperatorsAreRealKeys() async {
        let rig = Rig(layouts: layoutProvider())
        #expect(await rig.run(.type("46*19=")).outcome == .ok)
        let d = downs(rig.events)
        #expect(d.map(\.0) == [Int64(kVK_ANSI_4), Int64(kVK_ANSI_6), Int64(kVK_ANSI_8), Int64(kVK_ANSI_1), Int64(kVK_ANSI_9), Int64(kVK_ANSI_Equal)],
                "the main block, as on a laptop: * is Shift-8, not the keypad")
        #expect(d.map(\.1) == [false, false, true, false, false, false])
        #expect(d.map(\.2).joined() == "46*19=", "each event also carries its character")
        // Shift goes down before the 8 and up after it, as a person's typing does.
        #expect(rig.types() == [.keyDown, .keyUp, .keyDown, .keyUp, .flagsChanged, .keyDown, .keyUp, .flagsChanged,
                                .keyDown, .keyUp, .keyDown, .keyUp, .keyDown, .keyUp])
        #expect(rig.events.allSatisfy { $0.isTagged })
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func upperCaseUsesShiftOnceForARun() async {
        let rig = Rig(layouts: layoutProvider())
        await rig.run(.type("HEllo"))
        let d = downs(rig.events)
        #expect(d.map(\.0) == [Int64(kVK_ANSI_H), Int64(kVK_ANSI_E), Int64(kVK_ANSI_L), Int64(kVK_ANSI_L), Int64(kVK_ANSI_O)])
        #expect(d.map(\.1) == [true, true, false, false, false])
        #expect(rig.events.filter { $0.type == .flagsChanged }.count == 2, "Shift down once for H and E, up once")
        #expect(d.map(\.2).joined() == "HEllo")
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func aCharacterOutsideTheLayoutGoesAsUnicode() async {
        let rig = Rig(layouts: layoutProvider())
        await rig.run(.type("a\u{E9}b\u{1F642}"))
        let events = rig.events.filter { $0.type == .keyDown }
        #expect(events.map(\.unicode) == ["a", "\u{E9}", "b", "\u{1F642}"])
        #expect(events[0].keyCode == Int64(kVK_ANSI_A) && events[2].keyCode == Int64(kVK_ANSI_B))
        #expect(events[1].keyCode == 0 && events[3].keyCode == 0, "\u{E9} needs a dead key on US: Unicode-only")
    }

    @Test func mixedTextKeepsItsOrderAndItsReturns() async {
        let rig = Rig(layouts: layoutProvider())
        await rig.run(.type("Hi \u{E9}!\nok"))
        let d = rig.events.filter { $0.type == .keyDown }
        #expect(d.map(\.unicode) == ["H", "i", " ", "\u{E9}", "!", "", "o", "k"])
        #expect(d[5].keyCode == Int64(kVK_Return))
        #expect(d[2].keyCode == Int64(kVK_Space))
        #expect(balanceProblems(rig.events).isEmpty)
    }

    @Test func withCapsLockOnLettersGoAsUnicodeSoTheirCaseIsAsWritten() async {
        let rig = Rig(layouts: layoutProvider(capsLock: true))
        await rig.run(.type("aB1"))
        let d = rig.events.filter { $0.type == .keyDown }
        #expect(d.map(\.unicode) == ["aB", "1"])
        #expect(d[0].keyCode == 0 && d[1].keyCode == Int64(kVK_ANSI_1), "digits are not changed by Caps Lock")
    }

    @Test func whileHandsHoldsAModifierTypingIsUnicodeOnly() async {
        // `hold shift` then `type "a"`: keys would come out shifted or as shortcuts.
        let rig = Rig(layouts: layoutProvider())
        await rig.run(.hold(.key(.named(.shift))))
        await rig.run(.type("ab"))
        let d = rig.events.filter { $0.type == .keyDown }
        #expect(d.map(\.unicode) == ["ab"] && d[0].keyCode == 0)
    }

    @Test func anEmptyTypingLayoutTypesEverythingAsBefore() async {
        // An input method is active (or the layout cannot be read): Unicode chunks.
        let rig = Rig(layouts: layoutProvider(typing: TableKeyboardLayout([:])))
        await rig.run(.type("46*19="))
        #expect(rig.events.map(\.unicode) == ["46*19=", "46*19="])
    }

    @Test func eachPressIsHeldAndSpacedAtTheConfiguredPace() async {
        var config = InputExecutor.Configuration.instant
        config.pressDuration = 0.012
        config.typingKeyInterval = 0.016
        let rig = Rig(config: config, layouts: layoutProvider())
        await rig.run(.type("12"))
        let keys = rig.events.filter { $0.type == .keyDown || $0.type == .keyUp }
        #expect(keys.count == 4)
        #expect(keys[1].time - keys[0].time >= 12_000_000, "down to up")
        #expect(keys[2].time - keys[1].time >= 16_000_000, "up to the next down")
        #expect(InputExecutor.Configuration().typingKeyInterval == 0.008 && InputExecutor.Configuration().pressDuration == 0.012)
        #expect(InputExecutor.Configuration().typingInterval == 0.002, "between chunks")
    }

    @Test func anInterruptMidWordLeavesNothingHeld() async {
        var config = InputExecutor.Configuration.instant
        config.pressDuration = 0.012
        config.typingKeyInterval = 0.016
        let rig = Rig(config: config, layouts: layoutProvider())
        // The person presses a key while the agent holds Shift and the third letter's key.
        let downs = Mutex(0)
        rig.sink.onPost { [arbiter = rig.arbiter, clock = rig.clock] e in
            guard e.type == .keyDown else { return }
            if downs.withLock({ $0 += 1; return $0 }) == 3 {
                _ = arbiter.observe(TapEvent(kind: .keyDown, location: .zero, keyCode: 0, at: clock.now()))
            }
        }
        #expect(await rig.run(.type("HELLO WORLD")).outcome == .interrupted)
        #expect(rig.events.filter { $0.type == .keyDown }.count == 3, "nothing after the person's key")
        #expect(balanceProblems(rig.events).isEmpty, "every down has its up, Shift included")
    }

    /// The system's US layout data (reading it shows nothing on screen): the typing table has
    /// no dead keys (Option-E on US starts an accent) and takes the main block before the keypad.
    @MainActor @Test func theTypingTableHasNoDeadKeysAndPrefersTheMainBlock() throws {
        let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.US"] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource], let us = list.first,
              let ptr = TISGetInputSourceProperty(us, kTISPropertyUnicodeKeyLayoutData) else { return } // no US layout here
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        let typing = SystemKeyboardLayout.translate(layoutData: data, keyboardType: UInt32(LMGetKbdType()), forTyping: true)
        let chords = SystemKeyboardLayout.translate(layoutData: data, keyboardType: UInt32(LMGetKbdType()))
        #expect(typing["*"] == KeyStroke(CGKeyCode(kVK_ANSI_8), shift: true), "not the keypad's *")
        #expect(typing["7"] == KeyStroke(CGKeyCode(kVK_ANSI_7)) && typing["A"] == KeyStroke(CGKeyCode(kVK_ANSI_A), shift: true))
        // Option-E, -U, -I, -N and -` start an accent on US: dead keys, never typed as keys.
        for code in [kVK_ANSI_E, kVK_ANSI_U, kVK_ANSI_I, kVK_ANSI_N, kVK_ANSI_Grave] {
            #expect(!typing.values.contains(KeyStroke(CGKeyCode(code), option: true)), "\(code)")
        }
        #expect(chords.values.contains(KeyStroke(CGKeyCode(kVK_ANSI_E), option: true)), "chords still know the key")
        #expect(typing["\u{E9}"] == nil, "a dead-key sequence: Unicode")
        #expect(typing["\u{3C0}"] == KeyStroke(CGKeyCode(kVK_ANSI_P), option: true), "Option-P is one press")
        #expect(SystemKeyboardLayout.isKeypad(CGKeyCode(kVK_ANSI_KeypadMultiply)) && !SystemKeyboardLayout.isKeypad(CGKeyCode(kVK_ANSI_8)))
    }
}
