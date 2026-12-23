# Ears (`SecondHandVoice`)

Voice input: the microphone, on-device speech to text, and utterance tracking.
`LiveVoiceSource` implements the `VoiceSource` contract
(`Sources/SecondHandProtocol/Voice.swift`, next to `AudioChunk`, because a source also
hands raw microphone audio to live model sessions). The runtime routes what the user
says (`Sources/SecondHandRuntime/Voice.swift`) and the agent loop handles barge-in and
starting while the user talks (docs/agent-loop.md).

On-device speech needs macOS 26. On macOS 15 the source reports "Needs macOS 26", the
app disables its voice controls with that reason, and the microphone never turns on.

```
microphone (AVAudioEngine input tap, 1024-frame buffers, hardware format)
  ├─ AudioLevel (RMS, -55...-10 dBFS) ─────────────────────────► .level, 15 a second
  ├─ AVAudioConverter ─► SpeechAnalyzer.bestAvailableAudioFormat (16 kHz Int16 mono here)
  │     └─ SpeechAnalyzer + SpeechTranscriber ─► volatile and final results
  │           └─ UtteranceTracker ─► .speechStarted, .draft, .stableDraft, .utteranceEnded
  └─ rawAudio on: AVAudioConverter ─► 16 kHz Float32 mono ─► PCM Int16 ─► .audio(AudioChunk)
```

## Contract

`VoiceSource`: `checkAvailability()` (no side effects), `startListening(rawAudio:)`
(asks for the microphone, downloads the speech model if needed, never throws),
`setRawAudio(_:)`, `stopListening()` (an utterance in progress ends now), `close()`.
One single-consumer `events` stream of `VoiceEvent`:

| Event | Meaning |
|---|---|
| `availability(VoiceAvailability)` | `ready`, `needsDownload`, `preparing(progress:)`, `needsNewerSystem`, `unsupportedLocale`, `microphoneDenied`, `unavailable(reason)` |
| `listening(Bool)` | The microphone turned on or off. |
| `level(Double)` | Input level 0...1 for the meter. |
| `speechStarted` | The first words of an utterance were recognized. |
| `draft(VoiceDraft)` | The utterance so far: `finalized` text plus the `volatile` tail. |
| `stableDraft(String)` | The words have not changed for a while: a good moment to plan ahead. |
| `utteranceEnded(Utterance)` | The user paused: `text` (empty for noise) and `isStopCommand`; for the timing log, `lastWordsAt` (when its last new words were recognised) and `endPauseMs` (the end pause in force), nil when a source does not say. Two utterances are equal when `text` and `isStopCommand` are. |
| `audio(AudioChunk)` | Raw 16-bit mono PCM, only while `rawAudio` is on. |
| `error(String)` | Safe to show; never contains audio or recognized text. |

## On-device speech (`OnDeviceTranscriber`)

- `SpeechTranscriber(locale:transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])`
  on a `SpeechAnalyzer`. The locale is `SpeechTranscriber.supportedLocale(equivalentTo:)`
  of the system language; none means `unsupportedLocale`.
- The speech model is a system asset. `AssetInventory.status(forModules:)` gives
  `ready` (installed), `needsDownload` (supported), `preparing` (downloading) or
  `unsupportedLocale`. `startListening` reserves the locale and runs
  `assetInstallationRequest(supporting:)` then `downloadAndInstall()`, reporting
  progress. The first download needs the network; a process that has not used the
  locale before reserves it even when the model is already on disk (seen with the CLI).
- Live: microphone buffers are converted with `AVAudioConverter` to
  `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:)` and fed as
  `AnalyzerInput`; a format the analyzer does not expect gives no error and no text.
  `stopListening` calls `finalizeAndFinishThroughEndOfInput()` (at most 2 s) so the last
  volatile words are finalized. File: `analyzeSequence(from:)` then
  `finalizeAndFinish(through:)`.
- Only macOS 26.0 symbols are used (checked against the 26.5 SDK interface, which
  annotates nothing newer). `AnalyzerInputConverter` and `CaptureInputSequenceProvider`
  are macOS 27 and are not used.
- Permissions: the microphone (`AVCaptureDevice`, asked on first use). SpeechAnalyzer
  ran in the test process and the CLI without a speech-recognition prompt, so it does
  not appear to need `SFSpeechRecognizer` authorization; the app declares
  `NSSpeechRecognitionUsageDescription` anyway.

Measured on macOS 26.7 (Apple silicon), speech made with `say` and fed at real speed:

- Volatile results arrive in bursts about one second of audio apart (+1.18 s, +2.18 s,
  +3.19 s, ...). Each result covers the audio processed so far (`0.00-2.04`), not the
  last word. Without `.fastResults` there were no volatile results until the end.
- When the user stops, the next burst repeats the words over a longer range
  (`0.00-6.69` after `0.00-5.89`), then the final result follows within about 50 ms,
  with per-word time ranges and corrections ("endty Hello" became "end type hello.").
- After a final result, the next volatile range starts where that final ended (1.32 s),
  before the new speech (about 2.9 s).
- The default system voice transcribes well; the compact `Samantha` voice did not
  ("Open TextEdit and type hello" became "open text had an anti-pillow").

## Utterance rules (`UtteranceTracker`)

Pure and clock-driven: the caller passes the time in and calls `advance(to:)` at
`nextDeadline`, so the rules are unit-tested on explicit instants (including replays of
the measured bursts above).

| Rule | Default |
|---|---|
| Speech starts with the first result that has letters or digits. | |
| The draft is every final result of the utterance plus the newest volatile one. | |
| Stable draft: the recognizer has processed `stableMs` of audio past the last change of words (case and punctuation ignored), with at least `minStableWords`; confirmed `stableGraceMs` later (new words in that time cancel it); once per set of words, so a pause that goes on does not send it again. | 400 ms, 3 words, 100 ms |
| End: the recognizer has processed `endSilenceMs` of audio past the last change of words, and the final text is in. | 800 ms |
| After that pause, wait up to `finalGraceMs` for the final result; new words in that time keep the utterance going. | 300 ms |
| A final result that only corrects words already heard (no new audio) is not new speech. | |
| Backstop: no result at all for `endSilenceMs + resultGapMs` of wall time. | 2.3 s |
| Results inside the audio of the last ended utterance are late corrections and are ignored; a result that repeats it from its start loses those words. | |
| An utterance of only "stop" or "cancel" (up to three times, any case and punctuation) is a stop command. | |
| The utterance carries when the result that last changed its words arrived (`lastWordsAt`) and `endSilenceMs` (`endPauseMs`). A spoken request writes them to the timing log as `lastSpeechToRequestMs` and `speechEndPauseMs` (docs/agent-loop.md): a next request in a session that stays open through `userFinishedSpeaking`, the first one through `VoiceHooks.commitSpoken` (the app passes the utterance to `Session.run(task:spoken:)`). Numbers only, never the words. | |

Both pauses are measured on the recognizer's audio clock because of the bursts: a
wall-clock "no result for 800 ms" rule ended utterances between two bursts, in the
middle of a sentence (seen in the live test), and a wall-clock stable rule fired on
almost every burst, each time a new planner call with a screenshot. Now a 10-second
request spoken without a pause makes no stable draft, and a stable draft comes only
from a real pause of 0.4 s or more. An utterance ends about one burst (roughly a second)
after the last word; when the pause and the final text arrive together it ends without
a stable draft. The user setting "End-of-speech pause" is `endSilenceMs`.

## Routing (`VoiceRouting`, `VoiceController`)

`VoiceController` owns the source and applies `VoiceRouting.actions(for:mode:liveAudio:options:)`,
a pure function, to the session it is attached to (`VoiceTarget`, which `Session`
implements):

| Voice event | No task | Agent thinking or acting | Waiting for speech | Question | Confirmation | Paused |
|---|---|---|---|---|---|---|
| `speechStarted` | - | barge in | - | - | - | - |
| `draft` | the words so far to the session (`earlyWords`; "Start while I'm still talking" and "Run when I stop talking") | caption | caption | caption | caption | caption |
| `stableDraft` | to the session too (`earlyWords`, stable); only plan ahead without "Run when I stop talking" | - | - | - | - | - |
| `utteranceEnded`, text | start the task (if "Run when I stop talking") | to the agent | to the agent | answer it | - (never by voice) | - |
| `utteranceEnded`, noise | - | to the agent (it resumes) | to the agent | - | - | - |
| `utteranceEnded`, stop | forget the draft | stop | stop | stop | stop | stop |
| `audio` | - | to a live session | to a live session | to a live session | to a live session | to a live session |

Voice events (not audio) also go into the running session's events as
`SessionEvent.voice`, which `HUDState.voice` (`VoiceCaption`) folds for the HUD.

A session that stays open after `done` (`AgentSettings.staysOpenAfterDone`, docs/agent-loop.md,
"A session that stays open") reports `VoiceMode.conversation(state)` instead of
`running(state)`. It is routed as `running` except in two states:

| Voice event | Waiting for the next request | Paused after the user took over (mouse or keyboard) |
|---|---|---|
| `speechStarted` | to the agent: the idle limit holds (`listenForRequest`; not a barge-in) | - |
| `draft`, `stableDraft` | to the agent (`earlyWords`; "Start while I'm still talking", not for a live audio session) | - |
| `utteranceEnded`, text | to the agent: the next request | resume, with the words as the user's new instruction (`resumeWith`) |
| `utteranceEnded`, noise | to the agent: the idle limit starts again | - |
| `utteranceEnded`, stop or "that's all", "that is all", "all done" | end the conversation, as done (`endConversation`) | stop |

Waiting for the next request, transcripts drive it for a live audio session too: no turn is
open to hear the audio. Without the option, an utterance while paused does nothing, as
before. Voice never approves a confirmation in any mode.

In the app the option is "Keep the session open after a task" (Settings > General > After a
task, on by default; docs/app.md, "The session after a task"). The microphone is not turned
off when a request ends in `done`: the pill says "Listening" with the result under it and
"Say what's next, or say stop.", and the live caption shows while you speak. An utterance
with words is the next request, whether or not "Run when I stop talking" is on (that switch
is about starting a task from the command bar). The session ends with the end words, Close
or Stop, a double Escape, or after the silence limit ("End after silence of", 2 minutes by
default; the last 10 s are counted out in the pill), and the microphone goes off with it
unless the command bar is open. With the microphone off the result shows for 15 s and the
command bar goes on with the session. The microphone is never on with nothing on screen.

## Barge-in

The user talks over the agent: `AgentLoop.userStartedSpeaking()` stops input at once,
the way real mouse or keyboard input does (queued commands dropped, held keys released,
the model turn interrupted), and the loop waits in `waitingForUser(speech)`. When the
utterance ends:

- with text, the same task continues; the next turn's user text is the transcript and
  its notes carry `userInterrupted(.voice)` ("The user started speaking while you
  worked, so your remaining commands were dropped.");
- "stop" or "cancel" stops the run;
- noise resumes the task with a short note;
- no end within 30 s (`maxSpeechWaitMs`) counts as noise.

A question is answered by voice; a confirmation is never given by voice. Speech that
starts before the first turn goes out keeps the task text, and speech during the check
of `done` continues the task. The transcript becomes part of the task the watcher, planner
and safety model read (`The user added: ...`).

## Starting while the user talks

With "Start while I'm still talking" on (the default; Settings > General > Voice; the saved
key is still `planWhileTalking`, so an earlier choice carries over), the words of a request
still being spoken go to the session that will run it: every `.draft` and each `.stableDraft`
(`VoiceAction.earlyWords`, `VoiceTarget.hear(draft:stable:)`). While nothing runs that is a
session built early (`Session.warmUp()`: readiness gate, components, model sessions, capture,
the agent loop, no task) for any setup that may run now, as soon as a stable draft arrives or
the words begin with a verb that opens an app ("open", "switch to", ...); only with "Run when
I stop talking" on (a request that waits for Run opens nothing; a stable draft then only plans,
with a planner). While a session that stays open waits for the next request, the words go to
it. The agent loop then may (docs/agent-loop.md, "Starting while the user talks"):

- open the app the words begin with, once per utterance, as soon as a complete "open <app>"
  clause is followed by "and" or "then" and one more word, or the draft is stable and no
  installed app's name goes on from the spoken one ("open Safari" waits while "Safari Technology
  Preview" is installed: `EarlyStart.isNamePrefixOfLonger`, which the speech module may use to
  judge whether such words end a sentence); only `open-app`, through the same safety review and
  protected-app block, never a key, a scroll, a click or typing;
- on a stable draft that is not a quick request, send the request's first model turn with the
  draft as its text and hold its reply; when the utterance ends with the same words (ignoring
  case, spaces and punctuation) the held commands run at once, with no second call. Other
  words, newer words, a stop, closing the bar or the end of the conversation take the call
  back, and it leaves nothing in the model's history. Only for a session that can take a turn
  back, and not in a setup with a planner: there `AgentLoop.prepare(draft:)` starts the planner
  call as before, and `run(task:)` reuses the plan if the task matches the draft after
  lowercasing, collapsing whitespace and dropping trailing punctuation.

No prompt, receipt or pill change comes from the held reply before the utterance ends; the
speech still going on is never a barge-in. An unused warm session is torn down (`discard()`,
which takes an early call back) when the draft is cancelled or the command bar closes, or when
the settings change. Voice starts a task only while the command bar is open, so closing it
mid-sentence runs nothing more.

Cost: a pause of 0.4 s or more in the middle of a sentence can spend one extra model call (or
planner call), taken back when the words go on. A two-word "open Slack" never makes a stable
draft (the tracker needs three words), so it opens when the utterance ends, as a quick request.
With the setting off, the words in progress do nothing: no warm session, no capture, no app
opened, no model or planner call.

## Live-session seam

If the actor session is a `LiveModelSession` whose capabilities say `liveAudioIn`,
the controller turns raw audio on and passes `.audio` chunks (16 kHz, 16-bit mono) to
`pushAudio`; the on-device transcript is then for captions only, apart from the local
"stop". Otherwise the transcript is sent as text and no audio leaves the source. No
provider sets `liveAudioIn` yet; the seam is tested with `ScriptedModelSession`, which
records `pushedAudio`. The realtime providers come next (docs/ROADMAP.md).

## Privacy

Speech is turned into text on the Mac. Audio never leaves it unless the actor is a
live session that takes audio (none yet), and it is never written to disk. With "Plan
while I talk" on, screen frames can reach the planner's provider before you finish
speaking (a pause starts the plan); turn it off in Settings > General > Voice to send
nothing until the task is committed. Neither the
source, the controller nor the session logs audio or recognized text; logs say only
"Listening" and "Stopped listening". Transcripts reach a model provider only as the
user's message, as typed text would.

After a task, while the pill shows "Listening" (a session that stays open), the microphone
is on. Its audio is still turned into text on the Mac and never saved, but it hears
whatever is near the Mac: other people, or a video playing on it, and words it makes out
become the next request. Close the result or say "stop" when you are done, or turn "Keep the
session open after a task" off to have the microphone go off at the end of every task.

## CLI

```sh
secondhand transcribe <audio-file> [--locale en-US]
```

Prints each result as it arrives (`+0.20s  [0.00-1.82]  final    Open text edit end type hello.`),
then `transcript: ...`. Exit 0 if words were heard, 1 if not or on an error, 64 for bad
arguments. It downloads the speech model first if needed. It needs no microphone.

## Tests

```sh
swift test --filter SecondHandVoiceTests                        # tracker, audio helpers, LiveVoiceSource on a fake backend
SH_LIVE_SPEECH=1 swift test --filter LiveSpeechTests            # the real transcriber (macOS 26)
```

The live tests make their audio at test time with `/usr/bin/say` (no audio is stored in
the repo): a file transcribed on device, "Stop." as a stop command, buffers streamed
the way the microphone feeds them, and the whole `LiveVoiceSource` on its real timers
with a file played at real speed in place of the microphone. They need no microphone,
and the speech model downloads once.

## Not covered yet

- The real microphone path and the app's voice UI have been built and compiled but not
  exercised by a person here.
- An AVAudioEngine tap may never fire with some Bluetooth microphones (one forum
  report); not worked around.
- `DictationTranscriber`, Apple's fallback for languages `SpeechTranscriber` lacks, is
  not used: those languages report "unsupported".
