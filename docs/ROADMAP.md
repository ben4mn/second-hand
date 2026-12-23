# Roadmap

Each phase ends with something runnable and measured. Phases can overlap once their dependencies land.

## Phase 0: Scaffold
SwiftPM modules, XcodeGen app target, menu bar app, permissions onboarding (Screen Recording, Accessibility, Microphone, Input Monitoring), Keychain-backed API key settings, scripts, CI, docs.

## Phase 1: Action language spec
A small line-oriented action language the model writes and the client executes as each line arrives: pointer, keys, text, scroll, wait-for-settle, done. Every command carries the frame ID it was issued against. Spec document, parser, serializer, fuzz tests, and the provider protocol (`SecondHandProtocol`).

## Phase 2: Hands (input + overlay)
Synthetic mouse and keyboard via CGEvent, coordinate mapping from frame pixels to screen points across displays, an on-screen overlay that shows what the agent is about to do, and user-input-wins: any real user input pauses the agent at once.

## Phase 3: Eyes (capture + change/settle detection + reaction bench)
Continuous ScreenCaptureKit capture, small downscaled frames, cheap change detection, and a settle detector that replaces fixed sleeps. A reaction benchmark measures action-to-visible-change latency.

## Phase 4: Brain (turn-based providers + classic-loop baseline)
Streaming clients for Anthropic, OpenAI, Gemini and OpenAI-compatible endpoints with the user's own keys. A classic screenshot, think, act loop as the baseline to beat, then the streaming pipeline that executes actions line by line.

## Phase 5: Live (voice + realtime providers)
Microphone input, speech to the model, realtime provider sessions where supported, and interruption: talk over the agent to redirect it.

Landed (Ears, docs/ears.md):
- `SecondHandVoice`: the microphone (AVAudioEngine), on-device speech with SpeechAnalyzer
  and SpeechTranscriber on macOS 26 (volatile and final results, the speech model through
  AssetInventory), and an utterance tracker: speech start, a stable draft, the end of an
  utterance after a pause measured in the raw audio (a voice-activity detector) and on the
  recognizer's audio clock, shorter for a finished quick request, "stop" and "cancel".
- Barge-in: talking over the agent stops its input at once; the same task continues with
  what the user said, "stop" ends it, noise resumes it.
- Starting while the user talks: the app a request begins with opens before the sentence
  ends, and a pause sends the request's first model turn (with a planner, the planner call),
  in a session built ahead; the request takes it when its words match, else it is taken back.
  "Start while I'm still talking" turns it off.
- The live-session seam: raw 16-bit PCM goes to `LiveModelSession.pushAudio` when the
  actor takes audio, and the transcript is then for captions only.
- The app: a mic button and Command-L in the command bar, the live transcript and a
  listening orb, a caption and mic toggle in the HUD, Voice settings.
  `secondhand transcribe <audio-file>` checks the transcriber from Terminal.

Next: the realtime providers (Gemini Live, OpenAI Realtime) as `LiveModelSession`s that
take the raw PCM and stream frames, then spoken replies.

## Phase 6: Safety + benchmarks + signed release
Confirmation gates for risky actions, a global kill switch, an audit log of actions taken, a public task benchmark against the baseline, and a notarized, signed release.
