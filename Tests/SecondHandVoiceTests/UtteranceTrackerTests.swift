import Foundation
import SecondHandCore
import SecondHandProtocol
import Testing
@testable import SecondHandVoice

// The tracker is pure and clock-driven: every test hands it explicit instants, so
// nothing here sleeps or depends on machine speed.

/// Milliseconds after an arbitrary start, as a monotonic instant.
private func at(_ ms: Int) -> MonotonicInstant { MonotonicInstant(nanoseconds: 5_000_000_000 + UInt64(ms) * 1_000_000) }

/// A transcriber result covering `start...end` seconds of audio.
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
    let next = t.receive(heard("and type", 1.0, 1.5), at: at(300))
    #expect(drafts(next) == ["Open TextEdit. and type"])
    _ = t.receive(heard("and type hello.", final: true, 1.0, 1.9), at: at(500))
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
    var t = UtteranceTracker() // stable after 400 ms, end after 800 ms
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
    #expect(t.nextDeadline == at(800), "only the end-of-utterance timer runs")
    let e = t.advance(to: at(799))
    #expect(stable(e).isEmpty)
}

@Test func punctuationAndCaseChangesKeepTheDraftStable() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.6), at: at(0))
    #expect(stable(t.advance(to: at(400))) == ["open notes"])
    // The final result only adds a capital and a full stop: same words.
    let e = t.receive(heard("Open notes.", final: true, 0, 0.6), at: at(450))
    #expect(drafts(e) == ["Open notes."], "the display still updates")
    #expect(t.advance(to: at(850)).allSatisfy { if case .stableDraft = $0 { false } else { true } }, "no second stable draft for the same words")
}

@Test func stableDraftHonorsTheSettings() {
    var t = UtteranceTracker(settings: .init(stableMs: 250, endSilenceMs: 1200, minStableWords: 3))
    _ = t.receive(heard("open notes"), at: at(0))
    #expect(stable(t.advance(to: at(1000))).isEmpty, "two words are fewer than three")
    _ = t.receive(heard("open notes now", 0, 1.4), at: at(1000))
    #expect(stable(t.advance(to: at(1250))) == ["open notes now"])
    #expect(ended(t.advance(to: at(2199))) == nil)
    #expect(ended(t.advance(to: at(2200))) == Utterance(text: "open notes now"))
}

// MARK: - End of the utterance

@Test func utteranceEndsAfterTheSilence() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open", 0, 0.3), at: at(0))
    _ = t.receive(heard("open notes", 0, 0.7), at: at(300))
    #expect(ended(t.advance(to: at(1099))) == nil)
    let e = t.advance(to: at(1100))
    #expect(ended(e) == Utterance(text: "open notes"))
    #expect(!t.isSpeaking)
    #expect(t.draft.isEmpty, "the next utterance starts empty")
    #expect(t.nextDeadline == nil)
}

@Test func endingDueAtTheSameTimeAsStableSendsOnlyTheEnd() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes"), at: at(0))
    let e = t.advance(to: at(5000)) // the timer fired late
    #expect(e == [.utteranceEnded(Utterance(text: "open notes"))])
}

@Test func finalizingTheSameWordsDoesNotExtendTheUtterance() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.8), at: at(0))
    // The recognizer finalizes the same audio 700 ms later.
    _ = t.receive(heard("Open notes.", final: true, 0, 0.8), at: at(700))
    #expect(ended(t.advance(to: at(800))) == Utterance(text: "Open notes."), "ends 800 ms after the last new speech, with the final text")
}

@Test func moreAudioWithTheSameWordsExtendsTheUtterance() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.8), at: at(0))
    _ = t.receive(heard("open notes", 0, 1.4), at: at(600)) // still talking ("uh...")
    #expect(ended(t.advance(to: at(1399))) == nil)
    #expect(ended(t.advance(to: at(1400))) == Utterance(text: "open notes"))
}

@Test func severalFinalSegmentsMakeOneUtterance() {
    var t = UtteranceTracker()
    _ = t.receive(heard("Open TextEdit.", final: true, 0, 1.0), at: at(0))
    _ = t.receive(heard("Type hello.", final: true, 1.2, 2.0), at: at(500))
    #expect(ended(t.advance(to: at(1300))) == Utterance(text: "Open TextEdit. Type hello."))
}

@Test func retractedWordsEndAsNoise() {
    var t = UtteranceTracker()
    #expect(t.receive(heard("uh", 0, 0.2), at: at(0)).first == .speechStarted)
    #expect(drafts(t.receive(heard("", 0, 0.4), at: at(100))) == [""])
    let u = ended(t.advance(to: at(900)))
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
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 0.8), at: at(0))
    #expect(ended(t.advance(to: at(800))) != nil)
    // The recognizer finalizes the ended utterance afterwards: not a new one.
    #expect(t.receive(heard("Open notes.", final: true, 0, 0.8), at: at(900)).isEmpty)
    #expect(t.receive(heard("open notes", 0.1, 0.9), at: at(950)).isEmpty)
    #expect(!t.isSpeaking)
    // New speech after it starts a new utterance.
    let e = t.receive(heard("type milk", 1.8, 2.3), at: at(1800))
    #expect(e.first == .speechStarted)
    #expect(ended(t.advance(to: at(2600))) == Utterance(text: "type milk"))
}

@Test func resetForgetsEverything() {
    var t = UtteranceTracker()
    _ = t.receive(heard("open notes", 0, 5), at: at(0))
    _ = t.advance(to: at(800))
    t.reset()
    // A new listening session starts its audio clock at zero again.
    #expect(t.receive(heard("open mail", 0, 0.5), at: at(1000)).first == .speechStarted)
}

@Test func nextDeadlineIsTheEarlierTimer() {
    var t = UtteranceTracker()
    #expect(t.nextDeadline == nil)
    _ = t.receive(heard("open notes"), at: at(0))
    #expect(t.nextDeadline == at(400), "stable first")
    _ = t.advance(to: at(400))
    #expect(t.nextDeadline == at(800), "then the end")
    _ = t.advance(to: at(800))
    #expect(t.nextDeadline == nil)
}

// MARK: - Stop words

@Test(arguments: ["stop", "Stop.", "STOP!", "  cancel ", "Cancel,", "stop?", "Stop!!", "stop, stop"])
func stopAndCancelAloneAreStopCommands(text: String) {
    #expect(UtteranceTracker.isStopCommand(text))
    var t = UtteranceTracker()
    _ = t.receive(heard(text), at: at(0))
    #expect(ended(t.advance(to: at(800))) == Utterance(text: text.trimmingCharacters(in: .whitespacesAndNewlines), isStopCommand: true))
}

@Test(arguments: ["stop the music", "don't stop", "cancel my meeting", "stopping", "cancelled", "", "stop stop now"])
func longerPhrasesAreNotStopCommands(text: String) {
    #expect(!UtteranceTracker.isStopCommand(text))
}
