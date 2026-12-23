import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandVoice

// The tracker is pure and clock-driven: every test hands it explicit instants, so
// nothing here sleeps or depends on machine speed. Default settings, pauses measured in
// audio the recognizer has processed: a 400 ms pause makes a stable draft (3 words or
// more, confirmed after 100 ms), an 800 ms pause ends the utterance (300 ms grace for
// the final text), backstop after 800 + 1500 ms without any result.

/// Milliseconds after an arbitrary start, as a monotonic instant.
private func at(_ ms: Int) -> MonotonicInstant { MonotonicInstant(nanoseconds: 5_000_000_000 + UInt64(ms) * 1_000_000) }

/// A word of a final result starting at `start` seconds.
private func timed(_ text: String, _ start: Double) -> TimedWord { TimedWord(text: text, start: start) }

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

@Test func aPauseInTheAudioMakesTheDraftStable() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open text edit", 0, 0.9), at: at(0))
    #expect(t.advance(to: at(5000)).filter { if case .stableDraft = $0 { true } else { false } }.isEmpty,
            "wall time alone never makes a stable draft")
    var u = UtteranceTracker()
    _ = u.receive(heard("open text edit", 0, 0.9), at: at(0))
    // The next burst repeats the words over 0.39 s more audio: not yet a pause.
    _ = u.receive(heard("open text edit", 0, 1.29), at: at(1000))
    #expect(u.nextDeadline == at(3300), "only the backstop")
    // 0.4 s of audio past the last new words: a pause, confirmed 100 ms later.
    _ = u.receive(heard("open text edit", 0, 1.3), at: at(1100))
    #expect(u.nextDeadline == at(1200))
    #expect(stable(u.advance(to: at(1199))).isEmpty)
    #expect(stable(u.advance(to: at(1200))) == ["open text edit"])
    #expect(u.isSpeaking, "a stable draft does not end the utterance")
    // The same pause goes on (more silent audio, no new words): no second stable draft.
    _ = u.receive(heard("open text edit", 0, 1.6), at: at(1400))
    #expect(stable(u.advance(to: at(1500))).isEmpty)
}

@Test func newWordsInTheSameBurstCancelThePause() {
    // A burst can start by repeating the old words over more audio, then add new ones a
    // moment later. That is not a pause.
    var t = UtteranceTracker()
    _ = t.receive(heard("open the notes", 0, 1.0), at: at(1000))
    _ = t.receive(heard("open the notes", 0, 2.0), at: at(2000))
    _ = t.receive(heard("open the notes and type", 0, 2.0), at: at(2002))
    #expect(stable(t.advance(to: at(2500))).isEmpty)
    #expect(t.nextDeadline == at(4302))
}

@Test func eachRealPauseMakesAtMostOneStableDraft() {
    var t = UtteranceTracker()
    let e = replay(&t, [
        (1000, heard("open the notes", 0, 1.0)),
        (2000, heard("open the notes", 0, 1.5)), // 0.5 s pause
        (3000, heard("open the notes and type", 0, 2.4)),
        (4000, heard("open the notes and type milk", 0, 3.3)),
        (5000, heard("open the notes and type milk", 0, 3.75)), // 0.45 s pause
        (6000, heard("open the notes and type milk", 0, 3.95)), // the same pause, longer
    ], until: 6200)
    #expect(stable(e) == ["open the notes", "open the notes and type milk"])
    #expect(ended(e) == nil)
}

@Test func twoWordsAreNeverStable() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.5), at: at(0))
    _ = t.receive(heard("open notes", 0, 1.2), at: at(1000)) // a 0.7 s pause
    #expect(t.nextDeadline == at(3300), "only the backstop runs")
    #expect(stable(t.advance(to: at(3299))).isEmpty)
}

@Test func punctuationAndCaseChangesKeepTheDraftStable() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open the notes", 0, 0.6), at: at(0))
    _ = t.receive(heard("open the notes", 0, 1.1), at: at(1000))
    #expect(stable(t.advance(to: at(1100))) == ["open the notes"])
    // A final result only adds a capital and a full stop: same words, no new audio.
    let e = t.receive(heard("Open the notes.", final: true, 0, 0.6), at: at(1150))
    #expect(drafts(e) == ["Open the notes."], "the display still updates")
    #expect(stable(t.advance(to: at(1300))).isEmpty, "no second stable draft for the same words")
}

@Test func aCorrectedPauseMakesOneStableDraftForTheNewWords() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open text edit endty", 0, 1.0), at: at(1000))
    _ = t.receive(heard("open text edit endty", 0, 1.5), at: at(2000))
    #expect(stable(t.advance(to: at(2100))) == ["open text edit endty"])
    // The final result corrects the words during the same pause: one more for the corrected words.
    _ = t.receive(heard("Open text edit and type.", final: true, 0, 1.0), at: at(2150))
    #expect(stable(t.advance(to: at(2250))) == ["Open text edit and type."])
    #expect(stable(t.advance(to: at(2400))).isEmpty)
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
    #expect(stable(e).isEmpty, "no pause, so no stable draft")
    let rest = replay(&t, [
        (7230, heard("Open text edit endty Hello, then make the title bold and save the file to the desktop", 0, 6.69)),
        (7290, heard("Open text edit end type hello, then make the title bold and save the file to the desktop.", final: true, 0, 5.88)),
    ])
    #expect(stable(rest).isEmpty, "the pause and the final text arrive together: the end, without a stable draft")
    #expect(ended(rest) == Utterance(text: "Open text edit end type hello, then make the title bold and save the file to the desktop."))
}

@Test func tenSecondsWithoutAPauseGiveNoStableDraftUntilThePause() {
    var t = UtteranceTracker()
    var steps: [(Int, TranscriptResult)] = []
    var words: [String] = []
    for second in 1...10 { // a burst a second, new words in every one
        words += ["word\(second)a", "word\(second)b"]
        steps.append((second * 1000 + 50, heard(words.joined(separator: " "), 0, Double(second) - 0.05)))
    }
    let talking = replay(&t, steps, until: 10_900)
    #expect(stable(talking).isEmpty)
    #expect(ended(talking) == nil)
    // Then a 0.5 s pause: exactly one stable draft, and the utterance goes on.
    let paused = replay(&t, [(11_050, heard(words.joined(separator: " "), 0, 10.45))], until: 11_400)
    #expect(stable(paused) == [words.joined(separator: " ")])
    #expect(ended(paused) == nil)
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

@Test func aResultRepeatingTheEndedUtteranceKeepsOnlyItsNewWords() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.receive(heard("Open notes.", final: true, 0, 1.5), at: at(1000))
    #expect(!t.isSpeaking)
    // A volatile result from the ended utterance's start re-transcribes its audio: ignored,
    // whatever its words (its new words come again in the final).
    #expect(t.receive(heard("open notes type milk", 0, 3.0), at: at(2500)).isEmpty)
    // A final from there keeps the words that start after the end, by their time.
    let r = TranscriptResult(text: "Open notes. Type milk.", isFinal: true, start: 0, end: 3.2,
                             words: [timed("Open", 0.1), timed(" notes.", 0.4), timed(" Type", 2.0), timed(" milk.", 2.4)])
    let e = t.receive(r, at: at(3300))
    #expect(drafts(e) == ["Type milk."])
}

@Test func aFinalFromTheEndedStartWithoutWordTimesDropsWordsByCount() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.receive(heard("Open notes.", final: true, 0, 1.5), at: at(1000))
    let e = t.receive(heard("Open notes. Type milk.", final: true, 0, 3.2), at: at(3300))
    #expect(drafts(e) == ["Type milk."])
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
    _ = t.receive(heard("open the notes", 0, 0.5), at: at(0))
    #expect(t.nextDeadline == at(2300), "the backstop")
    _ = t.receive(heard("open the notes", 0, 0.9), at: at(1000))
    #expect(t.nextDeadline == at(1100), "the stable draft, once a pause is heard")
    _ = t.advance(to: at(1100))
    #expect(t.nextDeadline == at(3300), "the backstop again")
    _ = t.receive(heard("open the notes", 0, 1.3), at: at(2000))
    #expect(t.nextDeadline == at(2300), "the grace once the end pause is heard")
    _ = t.advance(to: at(2300))
    #expect(t.nextDeadline == nil)
}

@Test func settingsChangeThePausesAndTheThresholds() {
    var t = UtteranceTracker(settings: .init(stableMs: 250, endSilenceMs: 1200, minStableWords: 4, stableGraceMs: 50))
    _ = t.receive(heard("open the notes", 0, 0.5), at: at(0))
    _ = t.receive(heard("open the notes", 0, 1.0), at: at(900))
    #expect(stable(t.advance(to: at(1000))).isEmpty, "three words are fewer than four")
    _ = t.receive(heard("open the notes now", 0, 1.4), at: at(1000))
    _ = t.receive(heard("open the notes now", 0, 1.65), at: at(1500))
    #expect(stable(t.advance(to: at(1550))) == ["open the notes now"])
    #expect(ended(t.receive(heard("Open the notes now.", final: true, 0, 2.5), at: at(2000))) == nil, "1.1 s is shorter than the 1.2 s pause")
    #expect(ended(t.receive(heard("", 2.5, 2.6), at: at(2100))) == nil)
    #expect(ended(t.advance(to: at(2400))) == Utterance(text: "Open the notes now."))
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

// MARK: - Timing for the log

/// The utterance says when its last new words arrived and the end pause in force, for the
/// timing log; neither is part of what was said.
@Test func theUtteranceSaysWhenItsLastWordsCame() throws {
    var t = UtteranceTracker()
    _ = t.receive(heard("open", 0, 0.3), at: at(0))
    _ = t.receive(heard("open notes", 0, 0.7), at: at(300))
    _ = t.receive(heard("open notes", 0, 1.4), at: at(1000)) // no new words
    _ = t.receive(heard("open notes.", 0, 1.5), at: at(1100)) // punctuation only
    let u = try #require(ended(t.receive(heard("Open notes.", final: true, 0, 0.9), at: at(1150))))
    #expect(u.lastWordsAt == at(300))
    #expect(u.endPauseMs == 800)
    #expect(u == Utterance(text: "Open notes."), "equal to the words alone")
    var other = UtteranceTracker(settings: .init(endSilenceMs: 1200))
    _ = other.receive(heard("open notes", 0, 0.7), at: at(0))
    let lateMs: Int = 1200 + 1500
    let late = try #require(ended(other.advance(to: at(lateMs))))
    #expect(late.lastWordsAt == at(0))
    #expect(late.endPauseMs == 1200)
}

// MARK: - The pause in the raw audio

// The detector's updates arrive every 20 ms of silent audio, on the same clock as the
// audio (the wall time in ms is the audio time, plus `offsetMs`); recognizer results
// arrive later than the audio they cover, as measured (30 to 120 ms after a finalize).

/// The detector's view of the audio: `through` seconds processed, speech ended at `end`.
private func audio(_ through: Double, speechEnd end: Double?) -> VoiceActivity {
    VoiceActivity(through: through, speechEnd: end)
}

/// Feeds silent-audio updates every 20 ms of audio from `from` to `to` seconds, running the
/// timers before each one.
private func silentAudio(_ t: inout UtteranceTracker, from: Double, to: Double, speechEnd: Double?, offsetMs: Int = 0) -> [VoiceEvent] {
    var out: [VoiceEvent] = []
    var step = 0
    while true {
        let s: Double = from + Double(step) * 0.02
        if s > to + 0.0001 { break }
        let ms = Int((s * 1000).rounded()) + offsetMs
        while let d = t.nextDeadline, d <= at(ms) { out += t.advance(to: d) }
        out += t.receive(audio(s, speechEnd: speechEnd), at: at(ms))
        step += 1
    }
    return out
}

@Test func theAudioPauseEndsTheUtteranceBeforeTheNextBurst() throws {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(0.5, speechEnd: 0.5), at: at(500))
    _ = t.receive(heard("Open Slack", 0, 0.7), at: at(700)) // the first burst, before the last word ends
    _ = t.receive(audio(0.76, speechEnd: 0.76), at: at(760))
    let quiet = silentAudio(&t, from: 0.78, to: 1.24, speechEnd: 0.76)
    #expect(ended(quiet) == nil)
    // 500 ms of silence: the pause is over. Ask the recognizer for its final text now.
    var e = t.receive(audio(1.26, speechEnd: 0.76), at: at(1260))
    let asked1: Bool = t.takeFinalizeRequest()
    #expect(asked1)
    let again: Bool = t.takeFinalizeRequest()
    #expect(!again, "asked once")
    #expect(ended(e) == nil, "the volatile words wait for their final text")
    e = t.receive(heard("Open Slack.", final: true, 0, 1.26), at: at(1330))
    let u = try #require(ended(e))
    #expect(u == Utterance(text: "Open Slack."))
    #expect(u.endedBy == .audioPause)
    #expect(u.silenceMs == 500)
    #expect(u.endPauseMs == 500)
    #expect(!t.isSpeaking)
}

@Test func aFinalThatAlreadyCoversTheSpeechEndsItRightAtThePause() throws {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(0.76, speechEnd: 0.76), at: at(760))
    _ = t.receive(heard("Open Slack.", final: true, 0, 0.9), at: at(950))
    let e = silentAudio(&t, from: 0.96, to: 1.3, speechEnd: 0.76)
    let u = try #require(ended(e))
    #expect(u.silenceMs == 500)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(!asked, "nothing to ask for")
}

@Test func finalizeIsAskedOncePerPause() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open the notes", 0, 1.0), at: at(1000))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = silentAudio(&t, from: 1.02, to: 1.7, speechEnd: 1.0)
    let early: Bool = t.takeFinalizeRequest()
    #expect(!early, "not before the 800 ms pause is over")
    _ = silentAudio(&t, from: 1.72, to: 1.8, speechEnd: 1.0)
    let asked1: Bool = t.takeFinalizeRequest()
    #expect(asked1)
    _ = silentAudio(&t, from: 1.82, to: 1.9, speechEnd: 1.0)
    let asked2: Bool = t.takeFinalizeRequest()
    #expect(!asked2)
    _ = t.receive(audio(2.0, speechEnd: 2.0), at: at(2000)) // speech again
    _ = silentAudio(&t, from: 2.02, to: 2.8, speechEnd: 2.0)
    let asked3: Bool = t.takeFinalizeRequest()
    #expect(asked3, "a new pause asks again")
}

@Test func anEarlyFinalizeCanBeAskedFor() {
    var t = UtteranceTracker(settings: .init(finalizeAfterMs: 200))
    _ = t.receive(heard("open the notes", 0, 1.0), at: at(1000))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = silentAudio(&t, from: 1.02, to: 1.2, speechEnd: 1.0)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked)
}

@Test func silenceBeforeAnyWordsStillAsksForTheText() {
    // A short command: the audio goes quiet before the recognizer's first burst.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(0.77, speechEnd: 0.77), at: at(770))
    _ = silentAudio(&t, from: 0.79, to: 1.27, speechEnd: 0.77)
    #expect(!t.isSpeaking)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked)
}

@Test func aSevenHundredMillisecondPauseMidSentenceDoesNotEndIt() {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 800))
    _ = t.receive(heard("Open the notes app", 0, 1.0), at: at(1000))
    _ = t.receive(audio(1.05, speechEnd: 1.05), at: at(1050))
    var e = silentAudio(&t, from: 1.07, to: 1.75, speechEnd: 1.05)
    let split: Bool = t.takeFinalizeRequest()
    #expect(!split, "a pause shorter than the end pause never splits the recognizer's segment")
    #expect(ended(e) == nil)
    // The user goes on.
    e += t.receive(audio(2.79, speechEnd: 2.79), at: at(2790))
    e += t.receive(heard("Open the notes app and type hello world", 0, 2.8), at: at(2800))
    e += silentAudio(&t, from: 2.81, to: 3.59, speechEnd: 2.79)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked)
    e += t.receive(heard("Open the notes app, and type hello world.", final: true, 0, 3.59), at: at(3660))
    let utterances = e.compactMap { if case .utteranceEnded(let u) = $0 { u } else { nil } }
    #expect(utterances == [Utterance(text: "Open the notes app, and type hello world.")])
}

@Test func atFiveHundredTheSameMidSentencePauseEndsIt() {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(heard("Open the notes app", 0, 1.0), at: at(1000))
    _ = t.receive(audio(1.05, speechEnd: 1.05), at: at(1050))
    var e = silentAudio(&t, from: 1.07, to: 1.55, speechEnd: 1.05)
    e += t.receive(heard("Open the notes app.", final: true, 0, 1.55), at: at(1620))
    #expect(ended(e) == Utterance(text: "Open the notes app."), "nothing marks it unfinished")
}

@Test(arguments: [500, 800])
func wordsThatClearlyGoOnGetALongerPause(pause: Int) {
    var t = UtteranceTracker(settings: .init(endSilenceMs: pause))
    _ = t.receive(heard("Open Safari and", 0, 0.98), at: at(990))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    var e = silentAudio(&t, from: 1.02, to: 1.2, speechEnd: 1.0)
    e += t.receive(heard("Open Safari and.", final: true, 0, 1.2), at: at(1290))
    e += silentAudio(&t, from: 1.3, to: 2.0, speechEnd: 1.0) // a whole second of silence
    #expect(ended(e) == nil, "\"and\" is not the end")
    #expect(t.isSpeaking)
}

@Test func theLongerPauseStillEnds() throws {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = t.receive(heard("Open Safari and.", final: true, 0, 1.2), at: at(1290))
    let e = silentAudio(&t, from: 1.3, to: 2.3, speechEnd: 1.0)
    let u = try #require(ended(e))
    #expect(u.endPauseMs == 1200, "the setting plus 700 ms")
    #expect(u.silenceMs == 1200)
}

@Test func theExtensionIsCappedByTheBackstop() {
    let s = UtteranceTracker.Settings(endSilenceMs: 800, resultGapMs: 400)
    #expect(s.endPause(for: "open safari and") == 1200)
    #expect(s.endPause(for: "open safari") == 800)
}

@Test func aCompleteRequestEndsAfterTheShortPause() throws {
    var settings = UtteranceTracker.Settings(endSilenceMs: 800)
    settings.shape = { $0.lowercased().hasPrefix("open slack") ? .complete : .unknown }
    var t = UtteranceTracker(settings: settings)
    _ = t.receive(heard("Open Slack", 0, 0.7), at: at(700))
    _ = t.receive(audio(0.76, speechEnd: 0.76), at: at(760))
    _ = silentAudio(&t, from: 0.78, to: 1.10, speechEnd: 0.76)
    let early: Bool = t.takeFinalizeRequest()
    #expect(!early)
    _ = silentAudio(&t, from: 1.12, to: 1.12, speechEnd: 0.76)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked, "at 350 ms for words that look finished")
    let e = t.receive(heard("Open Slack.", final: true, 0, 1.12), at: at(1180))
    let u = try #require(ended(e))
    #expect(u.endPauseMs == 350)
    #expect(u.silenceMs == 360)
}

@Test func theShortPauseNeverExceedsTheSetting() {
    var s = UtteranceTracker.Settings(endSilenceMs: 200)
    s.shape = { _ in .complete }
    #expect(s.endPause(for: "open slack") == 200)
    s.endSilenceMs = 800
    #expect(s.endPause(for: "open slack") == 350)
}

@Test func withoutTheFinalTextAVolatileResultThatCoversTheSpeechEndsIt() throws {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = t.receive(heard("open notes", 0, 1.3), at: at(1310)) // a burst 300 ms past the speech
    let e = silentAudio(&t, from: 1.32, to: 1.5, speechEnd: 1.0)
    #expect(ended(e) == nil, "the volatile words wait for their final text")
    #expect(t.nextDeadline == at(1800), "the pause was heard at 1500: 300 ms grace")
    let u = try #require(ended(t.advance(to: at(1800))))
    #expect(u.text == "open notes")
    #expect(u.endedBy == .audioPause)
}

@Test func anOlderVolatileResultNeverEndsIt() throws {
    // The newest burst came before the last words: it may lack them. Wait for the final.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(heard("work out 58 times 3", 0, 0.98), at: at(990))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = silentAudio(&t, from: 1.02, to: 1.5, speechEnd: 1.0)
    _ = t.takeFinalizeRequest()
    #expect(ended(t.advance(to: at(1800))) == nil)
    let again: Bool = t.takeFinalizeRequest()
    #expect(again, "asks once more")
    let late = t.receive(heard("Work out 58 times 37.", final: true, 0, 1.5), at: at(2100))
    let u = try #require(ended(late))
    #expect(u.text == "Work out 58 times 37.")
    #expect(u.endedBy == .audioPause)
}

@Test func theAudioPauseNeedsSpeechInTheAudio() {
    // The detector heard nothing (a quiet voice): the recognizer's own clock rules.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(0.2, speechEnd: nil), at: at(200))
    _ = t.receive(heard("open notes", 0, 1.08), at: at(1090))
    let e = silentAudio(&t, from: 1.1, to: 1.9, speechEnd: nil)
    #expect(ended(e) == nil)
    let asked9: Bool = t.takeFinalizeRequest()
    #expect(!asked9)
}

@Test func speechInAnEarlierUtteranceDoesNotCount() throws {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(0.8, speechEnd: 0.8), at: at(800))
    _ = t.receive(heard("Open Slack.", final: true, 0, 1.0), at: at(1000))
    let first = silentAudio(&t, from: 1.02, to: 1.4, speechEnd: 0.8)
    #expect(ended(first)?.text == "Open Slack.")
    // New words the detector did not hear: its silence since 0.8 s is not their pause.
    let next = t.receive(heard(" scroll down", 1.0, 2.5), at: at(2500))
    #expect(next.first == .speechStarted)
    let e = silentAudio(&t, from: 2.52, to: 3.0, speechEnd: 0.8)
    #expect(ended(e) == nil)
}

@Test func wordsAfterTheDetectedEndTurnTheAudioPauseOff() {
    // The final text has a word that starts after the detector said speech ended: it
    // missed quiet speech, so the audio pause no longer counts for this utterance.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(heard("open notes", 0, 0.98), at: at(990))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = silentAudio(&t, from: 1.02, to: 1.6, speechEnd: 1.0)
    let r = TranscriptResult(text: "Open notes and mail.", isFinal: true, start: 0, end: 1.6, lastWordStart: 1.38)
    _ = t.receive(r, at: at(1610))
    let e = silentAudio(&t, from: 1.62, to: 2.2, speechEnd: 1.0)
    #expect(ended(e) == nil)
    #expect(t.isSpeaking)
}

@Test func theAudioPauseMakesTheStableDraftOnceTheWordsAreIn() {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 800))
    _ = t.receive(heard("send Clay a message saying I am", 0, 2.04), at: at(2040))
    _ = t.receive(audio(2.2, speechEnd: 2.2), at: at(2200))
    var e = silentAudio(&t, from: 2.22, to: 2.6, speechEnd: 2.2)
    #expect(stable(e).isEmpty, "400 ms of silence, but the words so far may lack the last ones")
    e = t.receive(heard("send Clay a message saying I am running late", 0, 2.96), at: at(2960))
    #expect(stable(e) == ["send Clay a message saying I am running late"], "the burst covers the speech")
    e = silentAudio(&t, from: 2.98, to: 2.98, speechEnd: 2.2)
    #expect(stable(e).isEmpty, "once per set of words")
    #expect(ended(e) == nil)
}

@Test func theRecognizersPauseWaitsWhileTheAudioShowsAShortPause() {
    // The recognizer's clock says 1 s without new words, but the audio says the user
    // has been quiet only 300 ms (the words came late): not the end yet.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 800))
    _ = t.receive(heard("open the", 0, 1.0), at: at(1000))
    _ = t.receive(audio(1.7, speechEnd: 1.7), at: at(1700))
    _ = t.receive(audio(2.0, speechEnd: 1.7), at: at(2000))
    let e = t.receive(heard("open the", 0, 2.0), at: at(2000))
    #expect(ended(e) == nil)
    #expect(ended(t.advance(to: at(2300))) == nil)
}

@Test func speechInTheAudioKeepsAnEndingGoing() {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 800))
    _ = t.receive(audio(0.7, speechEnd: 0.7), at: at(700))
    _ = t.receive(heard("open notes", 0, 0.7), at: at(700))
    _ = t.receive(heard("open notes", 0, 1.5), at: at(1500)) // the recognizer's pause
    _ = t.receive(audio(1.5, speechEnd: 1.5), at: at(1500)) // but the user speaks again
    #expect(ended(t.advance(to: at(1800))) == nil)
}

@Test func theAudioPauseCanBeTurnedOff() {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500, audioPause: false))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = t.receive(heard("Open Slack.", final: true, 0, 1.1), at: at(1100))
    let e = silentAudio(&t, from: 1.1, to: 2.0, speechEnd: 1.0)
    #expect(ended(e) == nil)
    let asked10: Bool = t.takeFinalizeRequest()
    #expect(!asked10)
}

@Test func theRecognizerPauseAndTheBackstopSayWhichRuleEnded() throws {
    var a = UtteranceTracker()
    _ = a.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = a.receive(heard("open notes", 0, 1.5), at: at(1000))
    let byRecognizer = try #require(ended(a.receive(heard("Open notes.", final: true, 0, 0.9), at: at(1050))))
    #expect(byRecognizer.endedBy == .recognizerPause)
    #expect(byRecognizer.silenceMs == 800)
    var b = UtteranceTracker()
    _ = b.receive(heard("open notes", 0, 0.7), at: at(0))
    let byBackstop = try #require(ended(b.advance(to: at(2300))))
    #expect(byBackstop.endedBy == .backstop)
    var c = UtteranceTracker()
    _ = c.receive(heard("open notes", 0, 0.7), at: at(0))
    #expect(ended(c.flush())?.endedBy == .stopped)
}

@Test func theRecognizerPauseUsesTheShapeToo() {
    // No audio updates: "and" still gets the longer pause on the recognizer's clock.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 800))
    var e = t.receive(heard("Open Safari and", 0, 1.09), at: at(1090))
    e += t.receive(heard("Open Safari and.", 0, 2.05), at: at(2050))
    e += t.receive(heard("Open Safari and.", final: true, 0, 1.3), at: at(2090))
    #expect(ended(e) == nil, "0.96 s is shorter than 1.5 s")
    e += t.receive(heard(" go to", 1.3, 3.0), at: at(3000))
    #expect(ended(e) == nil)
}

@Test(arguments: [
    ("open safari and", SpeechShape.unfinished), ("Open Safari and.", .unfinished), ("send it to", .unfinished),
    ("move the", .unfinished), ("um", .unfinished), ("so", .unfinished), ("it says that", .unfinished),
    ("open slack", .unknown), ("scroll down.", .unknown), ("", .unknown), ("press command K", .unknown),
])
func theDefaultShapeMarksTrailingConnectives(text: String, shape: SpeechShape) {
    #expect(SpeechShape.trailingConnective(text) == shape)
}

@Test func punctuationForTheSilenceBeforeASegmentIsDropped() {
    var t = UtteranceTracker()
    _ = t.receive(heard("Open Safari and...", final: true, 0, 1.4), at: at(1400))
    _ = t.receive(heard(", .. Go to the weather page.", final: true, 1.4, 3.6), at: at(3600))
    #expect(t.draft.text == "Open Safari and... Go to the weather page.")
    _ = t.flush()
    let e = t.receive(heard(".. Scroll down", 3.6, 5.0), at: at(5000))
    #expect(drafts(e) == ["Scroll down"])
    #expect(UtteranceTracker.dropLeadingNonWords("....").isEmpty)
}

@Test func aFinalOfPunctuationAloneKeepsTheWordsHeard() {
    // Measured after a finalize: the volatile result had the words, the final only "...".
    var t = UtteranceTracker()
    _ = t.receive(heard("Open Safari in.", final: true, 0, 1.98), at: at(2000))
    _ = t.receive(heard("Go to the weather page", 1.98, 3.97), at: at(4000))
    _ = t.receive(heard("...", final: true, 1.98, 4.02), at: at(4100))
    #expect(t.draft.text == "Open Safari in. Go to the weather page")
    // An empty final still retracts the guess (noise).
    var u = UtteranceTracker()
    _ = u.receive(heard("uh", 0, 0.3), at: at(300))
    _ = u.receive(heard("", final: true, 0, 0.5), at: at(500))
    #expect(u.draft.isEmpty)
}

// MARK: - Speech starts with words, never with sound alone

/// A cough, a click or music is sound the detector hears as speech: it never starts an
/// utterance (`speechStarted`, which barges in on a running step). Only recognised words do.
@Test func soundWithoutWordsNeverStartsSpeech() {
    var t = UtteranceTracker()
    var events: [VoiceEvent] = []
    // The detector hears 1.5 s of "speech" and then silence; the recognizer finds no words.
    for i in 1...15 {
        let s = Double(i) / 10
        events += t.receive(VoiceActivity(through: s, speechEnd: s), at: at(i * 100))
    }
    for i in 16...40 {
        let s = Double(i) / 10
        events += t.receive(VoiceActivity(through: s, speechEnd: 1.5), at: at(i * 100))
        events += t.advance(to: at(i * 100))
    }
    events += t.receive(TranscriptResult(text: "", isFinal: true, start: 0, end: 2), at: at(4100))
    events += t.receive(TranscriptResult(text: "...", isFinal: false, start: 0, end: 2), at: at(4200))
    #expect(!events.contains(.speechStarted), "no words, no start: \(events)")
    #expect(!t.isSpeaking)
    #expect(t.receive(heard("open notes", 4.0, 4.6), at: at(4700)).first == .speechStarted, "the first recognised word starts it")
}

// MARK: - Late finals, wordless sound, settings that change

/// Ends "Taipello world" on a volatile result (the final text is late), as measured when a
/// finalize takes longer than the grace. Returns the tracker after the end.
private func endedOnAVolatile() -> (UtteranceTracker, Utterance?) {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    _ = t.receive(heard("Taipello world", 0, 1.3), at: at(1310))
    var e = silentAudio(&t, from: 1.32, to: 1.5, speechEnd: 1.0)
    _ = t.takeFinalizeRequest()
    e += silentAudio(&t, from: 1.52, to: 1.8, speechEnd: 1.0)
    return (t, ended(e))
}

@Test func aLateFinalAfterAnEndOnAVolatileNeverStartsANewUtterance() throws {
    let (ended0, u) = endedOnAVolatile()
    var t = ended0
    #expect(u?.text == "Taipello world")
    // The recognizer's next burst still repeats the ended utterance (one more word).
    #expect(t.receive(heard("Type hello world", 0, 2.0), at: at(2000)).isEmpty)
    // The late final: three words for the two the utterance ended with; it reaches past the
    // audio heard at the end, so only the word times show it is old.
    let late = TranscriptResult(text: "Type hello world.", isFinal: true, start: 0, end: 2.1,
                                words: [timed("Type", 0.2), timed(" hello", 0.45), timed(" world.", 0.75)])
    #expect(t.receive(late, at: at(2100)).isEmpty, "no speechStarted, no draft")
    #expect(!t.isSpeaking)
    // Without word times, a final from the start of an utterance that ended on a volatile is dropped too.
    var (v, _) = endedOnAVolatile()
    #expect(v.receive(heard("Type hello world.", final: true, 0, 2.1), at: at(2100)).isEmpty)
    // New speech after the end still starts the next utterance.
    let next = t.receive(heard(" scroll down", 2.1, 3.0), at: at(3000))
    #expect(next.first == .speechStarted)
    #expect(drafts(next) == ["scroll down"])
}

@Test func aLateFinalInsideTheAudioHeardAtTheEndIsACorrection() {
    var (t, _) = endedOnAVolatile()
    // Its range ends before the audio the detector had heard when the utterance ended.
    #expect(t.receive(heard("Type hello world.", final: true, 0, 1.7), at: at(1900)).isEmpty)
}

@Test func anEndOnAVolatileAsksTheRecognizerToCloseItsSegment() {
    // The recognizer's own pause, no detector: it ends on the volatile words after the grace.
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.7), at: at(0))
    _ = t.receive(heard("open notes", 0, 1.5), at: at(1000))
    #expect(ended(t.advance(to: at(1300))) == Utterance(text: "open notes"))
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked, "so the late final comes now, not with the next speech")
}

/// The detector's view of `pattern` from `from` to `to` seconds in 20 ms steps: loud where
/// `loud(s)` is true. The speech end follows the loud audio.
private func soundAudio(_ t: inout UtteranceTracker, from: Double, to: Double, lastEnd: inout Double,
                        loud: (Double) -> Bool) -> [VoiceEvent] {
    var out: [VoiceEvent] = []
    var step = 0
    while true {
        let s: Double = from + Double(step) * 0.02
        if s > to + 0.0001 { break }
        if loud(s) { lastEnd = s }
        let ms = Int((s * 1000).rounded())
        while let d = t.nextDeadline, d <= at(ms) { out += t.advance(to: d) }
        out += t.receive(audio(s, speechEnd: lastEnd), at: at(ms))
        step += 1
    }
    return out
}

@Test func musicWithoutWordsAfterTheRequestDoesNotHoldItsEnd() throws {
    // "Open Slack." ends at 0.76 s; music plays from 1.0 s in 250 ms bursts with 100 ms gaps.
    // The recognizer finds no words in it. Before the fix only the backstop ended it (4.0 s).
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    var lastEnd = 0.0
    var e = soundAudio(&t, from: 0.02, to: 0.76, lastEnd: &lastEnd) { _ in true }
    let music: (Double) -> Bool = { s in s >= 1.0 && (s - 1.0).truncatingRemainder(dividingBy: 0.35) < 0.25 }
    e += soundAudio(&t, from: 0.78, to: 1.08, lastEnd: &lastEnd, loud: music)
    e += t.receive(heard("Open Slack", 0, 1.09), at: at(1090))
    e += soundAudio(&t, from: 1.10, to: 1.98, lastEnd: &lastEnd, loud: music)
    e += t.receive(heard("Open Slack.", 0, 2.0), at: at(2000)) // the next burst, in a gap: a full stop
    e += soundAudio(&t, from: 2.02, to: 2.82, lastEnd: &lastEnd, loud: music)
    #expect(ended(e) == nil)
    // Sound that goes on for one burst past the words and the pause brought no words: the
    // pause counts from the speech, so the recognizer is asked for its final text.
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked)
    e += t.receive(heard("Open Slack.", final: true, 0, 2.82), at: at(2890))
    let u = try #require(ended(e))
    #expect(u.text == "Open Slack.")
    #expect(u.endedBy == .audioPause)
}

@Test func aVoiceFromAVideoAfterTheRequestDoesNotHoldItsEnd() throws {
    // Phrases of 600 ms with 400 ms gaps from 1.2 s: the ones that start later than the last
    // change of words plus the pause brought no words, so they are noise.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    var lastEnd = 0.0
    var e = soundAudio(&t, from: 0.02, to: 0.76, lastEnd: &lastEnd) { _ in true }
    let video: (Double) -> Bool = { s in s >= 1.2 && (s - 1.2).truncatingRemainder(dividingBy: 1.0) < 0.6 }
    e += soundAudio(&t, from: 0.78, to: 1.08, lastEnd: &lastEnd, loud: video)
    e += t.receive(heard("Open Slack", 0, 1.09), at: at(1090))
    e += soundAudio(&t, from: 1.10, to: 2.30, lastEnd: &lastEnd, loud: video)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked, "500 ms after the first phrase of the video")
    e += t.receive(heard("Open Slack.", final: true, 0, 2.3), at: at(2370))
    let u = try #require(ended(e))
    #expect(u.endedBy == .audioPause)
    #expect(u.silenceMs == 520)
}

@Test func speechTheRecognizerReportsLateIsNotCut() {
    // Continuous speech (syllables with 60 ms gaps) for 3 s; the recognizer adds words in
    // bursts about a second apart, one of them 1.3 s late. Nothing ends before the speech does.
    var t = UtteranceTracker(settings: .init(endSilenceMs: 500))
    var lastEnd = 0.0
    let syllables: (Double) -> Bool = { s in s <= 3.0 && s.truncatingRemainder(dividingBy: 0.2) < 0.14 }
    var e = soundAudio(&t, from: 0.02, to: 1.08, lastEnd: &lastEnd, loud: syllables)
    e += t.receive(heard("Work out", 0, 1.09), at: at(1090))
    e += soundAudio(&t, from: 1.10, to: 2.38, lastEnd: &lastEnd, loud: syllables)
    e += t.receive(heard("Work out 58 times", 0, 2.39), at: at(2390)) // 1.3 s after the last burst
    e += soundAudio(&t, from: 2.40, to: 3.0, lastEnd: &lastEnd, loud: syllables)
    #expect(ended(e) == nil)
    #expect(t.isSpeaking)
    let early: Bool = t.takeFinalizeRequest()
    #expect(!early, "no finalize split while the user talks")
    e += soundAudio(&t, from: 3.02, to: 3.5, lastEnd: &lastEnd, loud: syllables)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked)
    e += t.receive(heard("Work out 58 times 37.", final: true, 0, 3.5), at: at(3570))
    #expect(ended(e)?.text == "Work out 58 times 37.")
}

@Test func changingTheSettingsMidUtteranceTakesEffectAtOnce() throws {
    var t = UtteranceTracker(settings: .init(endSilenceMs: 2000))
    _ = t.receive(heard("open notes", 0, 0.98), at: at(990))
    _ = t.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    var e = silentAudio(&t, from: 1.02, to: 1.6, speechEnd: 1.0)
    #expect(ended(e) == nil, "600 ms is short of 2 s")
    t.settings.endSilenceMs = 500
    e = silentAudio(&t, from: 1.62, to: 1.62, speechEnd: 1.0)
    let asked: Bool = t.takeFinalizeRequest()
    #expect(asked, "the new pause is already over")
    e += t.receive(heard("Open notes.", final: true, 0, 1.62), at: at(1690))
    let u = try #require(ended(e))
    #expect(u.endPauseMs == 500)
    // Turning the audio pause off mid-utterance leaves the recognizer's rules.
    var v = UtteranceTracker(settings: .init(endSilenceMs: 500))
    _ = v.receive(heard("open notes", 0, 0.98), at: at(990))
    _ = v.receive(audio(1.0, speechEnd: 1.0), at: at(1000))
    v.settings.audioPause = false
    let quiet = silentAudio(&v, from: 1.02, to: 1.8, speechEnd: 1.0)
    #expect(ended(quiet) == nil)
    let none: Bool = v.takeFinalizeRequest()
    #expect(!none)
    #expect(v.nextDeadline == at(2990), "the backstop")
}
