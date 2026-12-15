import Foundation
import SecondHandCore
import Testing
@testable import SecondHandProtocol

// MARK: - Ears contract

@Test func draftJoinsFinalizedTextAndTheVolatileTail() {
    #expect(VoiceDraft(finalized: "Open TextEdit", volatile: "and type").text == "Open TextEdit and type")
    #expect(VoiceDraft(finalized: "", volatile: "open").text == "open")
    #expect(VoiceDraft(finalized: "Open TextEdit.", volatile: "").text == "Open TextEdit.")
    #expect(VoiceDraft(finalized: "  open ", volatile: "  text  ").text == "open text", "segments are trimmed")
    #expect(VoiceDraft().isEmpty)
    #expect(!VoiceDraft(finalized: "", volatile: "x").isEmpty)
}

@Test func utteranceKnowsWhenItSaidNothing() {
    #expect(Utterance(text: "").isEmpty)
    #expect(Utterance(text: "  \n").isEmpty)
    #expect(!Utterance(text: "open notes").isEmpty)
    #expect(!Utterance(text: "stop", isStopCommand: true).isEmpty)
}

@Test func availabilityTellsWhetherVoiceCanListen() {
    #expect(VoiceAvailability.ready.canListen)
    #expect(VoiceAvailability.needsDownload.canListen, "the model downloads when listening starts")
    #expect(!VoiceAvailability.preparing(progress: 0.4).canListen)
    #expect(!VoiceAvailability.needsNewerSystem.canListen)
    #expect(!VoiceAvailability.unsupportedLocale("xx-XX").canListen)
    #expect(!VoiceAvailability.microphoneDenied.canListen)
    #expect(!VoiceAvailability.unavailable("no input device").canListen)

    #expect(VoiceAvailability.needsNewerSystem.summary == "Needs macOS 26")
    #expect(VoiceAvailability.preparing(progress: 0.4).summary == "Downloading speech model (40%)")
    #expect(VoiceAvailability.preparing(progress: nil).summary == "Downloading speech model")
    #expect(VoiceAvailability.unsupportedLocale("xx-XX").summary.contains("xx-XX"))
    #expect(VoiceAvailability.microphoneDenied.summary.contains("Microphone"))
}

@Test func voiceEventsCarryNoAudioUnlessAsked() {
    let chunk = AudioChunk(pcm: Data([1, 2, 3, 4]), sampleRate: 16_000)
    #expect(VoiceEvent.audio(chunk).isAudio)
    #expect(!VoiceEvent.level(0.2).isAudio)
    #expect(!VoiceEvent.speechStarted.isAudio)
}

@Test func voiceIsAnInterruptKind() {
    #expect(UserInterrupt.Kind.allCases.contains(.voice))
    #expect(TurnNote.userInterrupted(.voice) != TurnNote.userInterrupted(.keyboard))
}
