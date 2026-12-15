import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandVoice

// The tracker is pure and clock-driven: every test hands it explicit instants, so
// nothing here sleeps or depends on machine speed. Default settings: stable after
// 400 ms, an 800 ms pause (recognizer audio) ends an utterance, 300 ms grace for the
// final text, backstop after 800 + 1500 ms without any result.

/// Milliseconds after an arbitrary start, as a monotonic instant.
private func at(_ ms: Int) -> MonotonicInstant { MonotonicInstant(nanoseconds: 5_000_000_000 + UInt64(ms) * 1_000_000) }

/// A recognizer result covering `start...end` seconds of audio.
private func heard(_ text: String, final: Bool = false, _ start: Double = 0, _ end: Double = 1) -> TranscriptResult {
    TranscriptResult(text: text, isFinal: final, start: start, end: end)
}

private func drafts(_ events: [VoiceEvent]) -> [String] {
    events.compactMap { if case .draft(let d) = $0 { d.text } else { nil } }
}

private func ended(_ events: [VoiceEvent]) -> Utterance? {
    events.lazy.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }.first
}

private func stable(_ events: [VoiceEvent]) -> [String] {
    events.compactMap { if case .stableDraft(let t) = $0 { t } else { nil } }
}

/// Feeds (arrival ms, result) pairs, running the timers up to each arrival first, like
/// the live source does. Returns every event.
private func replay(_ t: inout UtteranceTracker, _ steps: [(Int, TranscriptResult)], until end: Int? = nil) -> [VoiceEvent] {
    var out: [VoiceEvent] = []
    func runTimers(to ms: Int) {
        while let d = t.nextDeadline, d <= at(ms) { out += t.advance(to: d) }
    }
    for (ms, r) in steps {
        runTimers(to: ms)
        out += t.receive(r, at: at(ms))
    }
    if let end { runTimers(to: end) }
    return out
}

// MARK: - Speech start and the draft

@Test func firstWordsStartSpeechAndFillTheDraft() {
    var t = UtteranceTracker()
    #expect(!t.isSpeaking)
    let e = t.receive(heard("open"), at: at(0))
    #expect(e == [.speechStarted, .draft(VoiceDraft(finalized: "", volatile: "open"))])
    #expect(t.isSpeaking)
    #expect(t.receive(heard("open text"), at: at(80)) == [.draft(VoiceDraft(finalized: "", volatile: "open text"))])
    #expect(t.receive(heard("open text"), at: at(120)).isEmpty, "an unchanged draft is not sent again")
}

@Test func finalTextReplacesTheVolatileTail() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open text edit", 0, 0.9), at: at(0))
    let e = t.receive(heard("Open TextEdit.", final: true, 0, 0.9), at: at(200))
    #expect(e == [.draft(VoiceDraft(finalized: "Open TextEdit.", volatile: ""))])
    let next = t.receive(heard("and type", 0.9, 1.5), at: at(300))
    #expect(drafts(next) == ["Open TextEdit. and type"])
    _ = t.receive(heard("and type hello.", final: true, 0.9, 1.9), at: at(500))
    #expect(t.draft == VoiceDraft(finalized: "Open TextEdit. and type hello.", volatile: ""))
}

@Test(arguments: ["", "   ", ".", "?!", "\n"])
func emptyOrPunctuationOnlyResultsDoNotStartSpeech(text: String) {
    var t = UtteranceTracker()
    #expect(t.receive(heard(text), at: at(0)).isEmpty)
    #expect(t.receive(heard(text, final: true), at: at(10)).isEmpty)
    #expect(!t.isSpeaking)
    #expect(t.nextDeadline == nil)
}

// MARK: - Stable draft

@Test func stableDraftOnceTheWordsStopChanging() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open", 0, 0.3), at: at(0))
    _ = t.receive(heard("open text", 0, 0.6), at: at(100))
    _ = t.receive(heard("open text edit", 0, 0.9), at: at(200))
    #expect(t.nextDeadline == at(600))
    #expect(t.advance(to: at(599)).isEmpty)
    #expect(stable(t.advance(to: at(600))) == ["open text edit"])
    #expect(t.advance(to: at(700)).isEmpty, "sent once per draft")
    #expect(t.isSpeaking, "a stable draft does not end the utterance")
}

@Test func newWordsMakeANewStableDraft() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.6), at: at(0))
    #expect(stable(t.advance(to: at(400))) == ["open notes"])
    _ = t.receive(heard("open notes and type", 0, 1.2), at: at(500))
    #expect(t.advance(to: at(899)).isEmpty)
    #expect(stable(t.advance(to: at(900))) == ["open notes and type"])
}

@Test func oneWordIsNeverStable() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open"), at: at(0))
    #expect(t.nextDeadline == at(2300), "only the backstop runs")
    #expect(stable(t.advance(to: at(2299))).isEmpty)
}

@Test func punctuationAndCaseChangesKeepTheDraftStable() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.6), at: at(0))
    #expect(stable(t.advance(to: at(400))) == ["open notes"])
    // The final result only adds a capital and a full stop: same words.
    let e = t.receive(heard("Open notes.", final: true, 0, 0.6), at: at(450))
    #expect(drafts(e) == ["Open notes."], "the display still updates")
    #expect(stable(t.advance(to: at(900))).isEmpty, "no second stable draft for the same words")
}

// MARK: - End of the utterance

@Test func theRecognizersPauseEndsTheUtterance() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open", 0, 0.3), at: at(0))
    _ = t.receive(heard("open notes", 0, 0.7), at: at(300))
    // 0.7 s of audio past the last new words: not yet.
    #expect(ended(t.receive(heard("open notes", 0, 1.4), at: at(1000))) == nil)
    // 0.8 s: the pause is heard; the volatile tail waits for its final text.
    #expect(ended(t.receive(heard("open notes.", 0, 1.5), at: at(1100))) == nil)
    #expect(t.nextDeadline == at(1400))
    let e = t.receive(heard("Open notes.", final: true, 0, 0.9), at: at(1150))
    #expect(ended(e) == Utterance(text: "Open notes."), "ends on the final text, not the volatile guess")
    #expect(!t.isSpeaking)
    #expect(t.draft.isEmpty, "the next utterance starts empty")
    #expect(t.nextDeadline == nil)
}

@Test func withoutAFinalTheGraceEndsIt() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.receive(heard("open notes", 0, 1.5), at: at(1000))
    #expect(ended(t.advance(to: at(1299))) == nil)
    #expect(ended(t.advance(to: at(1300))) == Utterance(text: "open notes"))
}

@Test func newWordsDuringTheGraceKeepItGoing() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.receive(heard("open notes", 0, 1.5), at: at(1000)) // the pause...
    _ = t.receive(heard("open notes and mail", 0, 1.5), at: at(1000)) // ...ended in the same burst
    #expect(ended(t.advance(to: at(1300))) == nil)
    #expect(t.isSpeaking)
    #expect(ended(t.receive(heard("open notes and mail", 0, 2.4), at: at(2000))) == nil)
    #expect(ended(t.receive(heard("Open notes and mail.", final: true, 0, 1.6), at: at(2050))) == Utterance(text: "Open notes and mail."))
}

@Test func aCorrectingFinalDoesNotRestartThePause() {
    // Measured: the volatile guess "endty Hello" became the final "end type hello."
    // just after the pause was heard. The correction must not count as new speech.
    var t = UtteranceTracker()
    _ = t.receive(heard("Open text edit endty Hello", 0, 2.02), at: at(2100))
    _ = t.receive(heard("Open text edit endty Hello.", 0, 3.02), at: at(3150))
    let e = t.receive(heard("Open text edit end type hello.", final: true, 0, 2.16), at: at(3190))
    #expect(ended(e) == Utterance(text: "Open text edit end type hello."))
}

@Test func continuousSpeechInOneSecondBurstsNeverEndsEarly() {
    // The measured cadence of the on-device recognizer (macOS 26.7, fast results): a
    // burst about every second of audio, each covering the audio processed so far.
    var t = UtteranceTracker()
    let e = replay(&t, [
        (1180, heard("Open text edit", 0, 1.11)),
        (2180, heard("Open text edit endty Hello", 0, 2.04)),
        (3190, heard("Open text edit endty Hello, then make the", 0, 2.97)),
        (4290, heard("Open text edit endty Hello, then make the title bold and", 0, 3.99)),
        (5300, heard("Open text edit endty Hello, then make the title bold and save the file to the", 0, 4.92)),
        (6280, heard("Open text edit endty Hello, then make the title bold and save the file to the desktop", 0, 5.89)),
    ])
    #expect(ended(e) == nil, "never ends between bursts")
    #expect(stable(e).count == 5, "each burst's words become stable before the next burst (planning starts early)")
    let rest = replay(&t, [
        (7230, heard("Open text edit endty Hello, then make the title bold and save the file to the desktop", 0, 6.69)),
        (7290, heard("Open text edit end type hello, then make the title bold and save the file to the desktop.", final: true, 0, 5.88)),
    ])
    #expect(stable(rest) == ["Open text edit endty Hello, then make the title bold and save the file to the desktop"],
            "the whole request is stable about a second before the utterance ends")
    #expect(ended(rest) == Utterance(text: "Open text edit end type hello, then make the title bold and save the file to the desktop."))
}

@Test func aSilentRecognizerHitsTheBackstop() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.advance(to: at(400)) // stable
    #expect(t.nextDeadline == at(2300))
    #expect(ended(t.advance(to: at(2299))) == nil)
    #expect(ended(t.advance(to: at(2300))) == Utterance(text: "open notes"))
}

@Test func endingDueWithAStableDraftSendsOnlyTheEnd() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    #expect(t.advance(to: at(9000)) == [.utteranceEnded(Utterance(text: "open notes"))], "the timer fired late")
}

@Test func severalFinalSegmentsMakeOneUtterance() {
    var t = UtteranceTracker()
    _ = t.receive(heard("Open TextEdit.", final: true, 0, 1.0), at: at(0))
    #expect(ended(t.receive(heard("Type hello.", final: true, 1.2, 2.0), at: at(500))) == nil, "a final with new audio is new speech")
    _ = t.receive(heard("", 2.0, 2.9), at: at(1500))
    #expect(ended(t.advance(to: at(1800))) == Utterance(text: "Open TextEdit. Type hello."))
}

@Test func retractedWordsEndAsNoise() {
    var t = UtteranceTracker()
    #expect(t.receive(heard("uh", 0, 0.2), at: at(0)).first == .speechStarted)
    #expect(drafts(t.receive(heard("", 0, 0.4), at: at(100))) == [""])
    _ = t.receive(heard("", 0, 1.3), at: at(1000))
    let u = ended(t.advance(to: at(1300)))
    #expect(u == Utterance(text: ""))
    #expect(u?.isEmpty == true)
}

@Test func flushEndsTheUtteranceNow() {
    var t = UtteranceTracker()
    #expect(t.flush().isEmpty, "nothing to end")
    _ = t.receive(heard("open mail"), at: at(0))
    #expect(t.flush() == [.utteranceEnded(Utterance(text: "open mail"))])
    #expect(!t.isSpeaking)
    #expect(t.flush().isEmpty)
}

@Test func lateResultsForAnEndedUtteranceAreIgnored() {
    // Two utterances 2.5 s apart, as measured: after a final, the next volatile range
    // starts where that final ended, before the new speech.
    var t = UtteranceTracker()
    _ = t.receive(heard("Open text edit", 0, 1.11), at: at(1180))
    _ = t.receive(heard("Open text edit.", 0, 2.04), at: at(2180))
    #expect(ended(t.receive(heard("Open text edit.", final: true, 0, 1.32), at: at(2200))) == Utterance(text: "Open text edit."))
    #expect(t.receive(heard("Open text edit.", final: true, 0, 1.32), at: at(2210)).isEmpty, "a repeat of the ended utterance")
    #expect(!t.isSpeaking)
    #expect(t.receive(heard(" T", 1.32, 3.99), at: at(4290)) == [.speechStarted, .draft(VoiceDraft(finalized: "", volatile: "T"))])
    _ = t.receive(heard(" Type hello, please", 1.32, 4.91), at: at(5210))
    _ = t.receive(heard(" Type hello, please.", 1.32, 5.91), at: at(6260))
    #expect(ended(t.receive(heard(" Type hello, please.", final: true, 2.88, 4.98), at: at(6290))) == Utterance(text: "Type hello, please."))
}

@Test func aResultRepeatingTheEndedUtteranceLosesItsWords() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.receive(heard("Open notes.", final: true, 0, 1.5), at: at(1000))
    #expect(!t.isSpeaking)
    // No final split the audio, so the next result starts at 0 again.
    let e = t.receive(heard("open notes type milk", 0, 3.0), at: at(2500))
    #expect(drafts(e) == ["type milk"])
}

@Test func resetForgetsEverything() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 5), at: at(0))
    _ = t.flush()
    t.reset()
    // A new listening session starts its audio clock at zero again.
    #expect(t.receive(heard("open mail", 0, 0.5), at: at(1000)).first == .speechStarted)
}

@Test func nextDeadlineIsTheEarliestTimer() {
    var t = UtteranceTracker()
    #expect(t.nextDeadline == nil)
    _ = t.receive(heard("open notes", 0, 0.5), at: at(0))
    #expect(t.nextDeadline == at(400), "stable first")
    _ = t.advance(to: at(400))
    #expect(t.nextDeadline == at(2300), "then the backstop")
    _ = t.receive(heard("open notes", 0, 1.4), at: at(1000))
    #expect(t.nextDeadline == at(1300), "the grace once the pause is heard")
    _ = t.advance(to: at(1300))
    #expect(t.nextDeadline == nil)
}

@Test func settingsChangeThePauseAndTheThresholds() {
    var t = UtteranceTracker(settings: .init(stableMs: 250, endSilenceMs: 1200, minStableWords: 3))
    _ = t.receive(heard("open notes", 0, 0.5), at: at(0))
    #expect(stable(t.advance(to: at(900))).isEmpty, "two words are fewer than three")
    _ = t.receive(heard("open notes now", 0, 1.0), at: at(1000))
    #expect(stable(t.advance(to: at(1250))) == ["open notes now"])
    #expect(ended(t.receive(heard("Open notes now.", final: true, 0, 2.1), at: at(2000))) == nil, "1.1 s is shorter than the 1.2 s pause")
    #expect(ended(t.receive(heard("", 2.1, 2.2), at: at(2100))) == nil)
    #expect(ended(t.advance(to: at(2400))) == Utterance(text: "Open notes now."))
}

// MARK: - Stop words

@Test(arguments: ["stop", "Stop.", "STOP!", "  cancel ", "Cancel,", "stop?", "Stop!!", "stop, stop"])
func stopAndCancelAloneAreStopCommands(text: String) {
    #expect(UtteranceTracker.isStopCommand(text))
    var t = UtteranceTracker()
    _ = t.receive(heard(text), at: at(0))
    #expect(ended(t.flush()) == Utterance(text: text.trimmingCharacters(in: .whitespacesAndNewlines), isStopCommand: true))
}

@Test(arguments: ["stop the music", "don't stop", "cancel my meeting", "stopping", "cancelled", "", "stop stop now"])
func longerPhrasesAreNotStopCommands(text: String) {
    #expect(!UtteranceTracker.isStopCommand(text))
}
