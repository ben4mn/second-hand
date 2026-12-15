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

## Phase 6: Safety + benchmarks + signed release
Confirmation gates for risky actions, a global kill switch, an audit log of actions taken, a public task benchmark against the baseline, and a notarized, signed release.
