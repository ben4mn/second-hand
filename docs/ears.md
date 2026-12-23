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
microphone (AVAudioEngine input tap, 1024-frame buffers, hardware format) ─► AudioInputPath
  ├─ AudioLevel (RMS, -55...-10 dBFS) ─────────────────────────► .level, 15 a second
  ├─ AVAudioConverter ─► SpeechAnalyzer.bestAvailableAudioFormat (16 kHz Int16 mono here)
  │     └─ SpeechAnalyzer + SpeechTranscriber ─► volatile and final results ─┐
  ├─ VoiceActivityDetector ─► VoiceActivity (speech ended at, audio heard through) ─┤
  │                                                                                 ▼
  │     UtteranceTracker ─► .speechStarted, .draft, .stableDraft, .utteranceEnded
  │                     └─► finalize request ─► SpeechAnalyzer.finalize(through: nil)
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
| `utteranceEnded(Utterance)` | The user paused: `text` (empty for noise) and `isStopCommand`; for the timing log, `lastWordsAt` (when its last new words were recognised), `endPauseMs` (the end pause in force), `silenceMs` (the silence measured) and `endedBy` (`UtteranceEndRule`, a number), nil when a source does not say. Two utterances are equal when `text` and `isStopCommand` are. |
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
  volatile words are finalized. While listening, `LiveTranscription.finalize()` calls
  `finalize(through: nil)` when the tracker asks (the end pause is over). File:
  `analyzeSequence(from:)` then `finalizeAndFinish(through:)`.
- Final results carry a time range per word (`audioTimeRange` on each run); the tracker
  reads the start of the last word (`TranscriptResult.lastWordStart`) and of each piece (`TranscriptResult.words`). Volatile results give
  every run the whole range, and the last word's range runs on to the end of the result.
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
- The recognizer sends nothing while the words do not change. After the last new words,
  a further result comes only if the next burst changes something (often just a full
  stop); otherwise nothing comes and only the backstop ends the utterance (3.3 s and 3.8 s
  after the speech in the measurements below).
- `finalize(through: nil)` gives the final text 30 to 120 ms after the call (median about
  60 ms on the ten test sentences). It splits the recognizer's segment: words said after
  the split are recognized without the words before them, and worse. Measured on "Open
  the notes app [700 ms] and type hello world" finalized in the pause: "And Taipello
  World", and in two of six runs a final of "...." in place of the words; "Open Safari
  and [1 s] ..." finalized after "and" gave "Open Safari in." The next segment also tends
  to start with punctuation for the silence before it (`..`, `, ..`).
- Other options, on the ten test sentences (`say`, fed at real speed): smaller buffers
  (256 frames) and the `progressiveTranscription` preset change nothing (bursts 920 to
  1030 ms apart); without `.fastResults` there are no volatile results until the end.
  `DictationTranscriber` with `progressiveShortDictation` sends results 240 to 480 ms
  apart (median), the full text 70 to 350 ms after the speech, with the same words on all
  ten but no punctuation and other formatting ("58×37", "Press command, K"); its own
  final comes about 2 s after the speech. Not used yet: it is a different model with its
  own asset, and the change needs its own live check.
- After a final result, the next volatile range starts where that final ended (1.32 s),
  before the new speech (about 2.9 s).
- The default system voice transcribes well; the compact `Samantha` voice did not
  ("Open TextEdit and type hello" became "open text had an anti-pillow").

## Utterance rules (`UtteranceTracker`)

Pure and clock-driven: the caller passes the time in and calls `advance(to:)` at
`nextDeadline`, so the rules are unit-tested on explicit instants (including replays of
the measured bursts above). Two inputs: recognizer results (`receive(_: TranscriptResult, at:)`)
and the voice-activity detector's view of the raw audio (`receive(_: VoiceActivity, at:)`).
One output besides events: `takeFinalizeRequest()`, true once when the source should ask
the recognizer for its final text now (`LiveTranscription.finalize()`).

| Rule | Default |
|---|---|
| Speech starts with the first result that has letters or digits. | |
| The draft is every final result of the utterance plus the newest volatile one. Punctuation a segment starts with (`..`, `, ..`, for the silence before it) is dropped. | |
| The end pause depends on the words so far (`shape`, see below): `shortPauseMs` (at most `endSilenceMs`) when they look finished, `endSilenceMs` (the user's setting) when it cannot tell, `endSilenceMs + unfinishedExtraMs` (the extra at most `resultGapMs`) when they clearly go on. | 350 ms, the setting, + 700 ms |
| Audio pause: the silence since speech last ended in the raw audio (`VoiceActivityDetector`). When it reaches the end pause less `finalizeLeadMs`, the recognizer is asked for its final text at once (once per pause). The utterance ends when the silence has reached the end pause and the final text covers the speech. | lead 0 ms |
| Without that final text `finalGraceMs` after the pause, the utterance ends on a volatile result that covers the speech by 0.25 s or more, never on an older one; failing that, the recognizer is asked once more and the rules below decide. | 300 ms |
| The audio pause counts only for speech the detector heard after the last utterance ended, and not for an utterance whose final text has a word that starts more than 0.2 s after the detected end of speech (the detector missed quiet speech). `audioPause` turns it off. | on |
| Detector speech that brings no words is noise (music, a voice from a video) and holds nothing: a stretch that starts, after 0.3 s of silence, later than the last change of words plus the end pause; and any detector speech more than the end pause plus 1.2 s (one recognizer burst with room to spare) past the last change of words, after which the pause counts from where the detector's speech was at that change. New words make all detector speech so far count again. Real speech brings new words every burst, so it is never noise (tested with a burst 1.3 s late); speech the rule takes for noise by mistake still shows in the final text, and a word there that starts after the detected end turns the audio pause off (the rule above). | 0.3 s, 1.2 s |
| Recognizer pause: the recognizer has processed the end pause of audio past the last change of words, and the final text is in (or `finalGraceMs` has passed). It does not end an utterance while the audio shows a pause that is still shorter than the end pause, and speech in the audio cancels it. | |
| A final result that only corrects words already heard (no new audio) is not new speech. | |
| Stable draft, once per set of words, with at least `minStableWords`: the audio has been silent for `stableMs` and the text covers the speech (a final, or a volatile result past it); or, on the recognizer's clock, `stableMs` of audio past the last change of words, confirmed `stableGraceMs` later (new words in that time cancel it). An end due at the same time sends only the end. | 400 ms, 3 words, 100 ms |
| Backstop: no result at all for `endSilenceMs + resultGapMs` of wall time. | 2.3 s |
| Words of audio before the end of an utterance never start or join a later one. The ended utterance's audio runs to the newest audio heard when it ended, by the recognizer or the detector; results inside it are late corrections and are ignored. A result that transcribes it again from its start: a volatile one is ignored (its new words come again in the final); a final one keeps only its words that start after that audio (word times), and without word times it is ignored after an end on a volatile result, or loses as many leading words as the utterance had after an end on a final one. An utterance that ends on a volatile result asks the recognizer to finalize at once, so that late final comes now and not with the next speech. | |
| An utterance of only "stop" or "cancel" (up to three times, any case and punctuation) is a stop command. | |
| The utterance carries when the result that last changed its words arrived (`lastWordsAt`), the end pause in force (`endPauseMs`, shape included), the silence measured when it ended (`silenceMs`, in the audio for the audio pause) and the rule that ended it (`endedBy`: 1 audio pause, 2 recognizer pause, 3 backstop, 4 stopped). A spoken request writes them to the timing log as `lastSpeechToRequestMs`, `speechEndPauseMs`, `speechSilenceMs` and `speechEndedBy` (docs/agent-loop.md): a next request in a session that stays open through `userFinishedSpeaking`, the first one through `VoiceHooks.commitSpoken` (the app passes the utterance to `Session.run(task:spoken:)`). Numbers only, never the words. | |

New settings (`LiveVoiceSource.setTrackerSettings`) apply to the utterance in progress at
once: its next decision uses them, and the source moves its timer to the new deadlines.

`shape` is a hook, `@Sendable (String) -> SpeechShape` (`.complete`, `.unfinished`,
`.unknown`), called with the draft's text and never logged. The default,
`SpeechShape.trailingConnective`, says `.unfinished` when the last word is one of "and",
"then", "to", "the", "a", "an", "in", "on", "for", "with", "of", "so", "but", "or", "um",
"uh", "like", "that", and `.unknown` otherwise; it never says `.complete`. A grammar that
knows when a request is finished plugs in here (`Settings.shape`); `Settings` equality
ignores it.

The app plugs in `QuickSpeechShape` (SecondHandRuntime, so this module never imports the
agent): every voice source it builds takes its settings from `VoiceSettings.tracker`, which
carries it. It says `.complete` only for a whole quick request (`QuickRequests.looksComplete`:
"open Slack", "scroll down", "press command k", "copy that") with no `type` part (people pause
while they dictate) and no click by label (the label may go on, and nothing here knows the
screen), and only when every app it opens is exactly one installed app by that name with no
longer installed name that begins with it ("open Safari" is not finished while "Safari
Technology Preview" is installed: `EarlyStart.isNamePrefixOfLonger`). Anything else gets the
default above, so "open Slack and" waits longer and a sentence that is not a quick request
waits the user's pause. The installed names come from a lock-protected snapshot the audio side
reads from any thread (`InstalledAppNames.shared`), filled when the command bar opens or
listening starts and whenever a session's app lookups read the Applications folders afresh;
while it is empty, a request that opens an app never ends early. The command line tool has no
utterance tracking (its `transcribe` prints the recognizer's results), so it has no shape.

Neither pause is measured on the wall clock: the recognizer's results come in bursts
about a second apart, so a wall-clock "no result for 800 ms" rule ended utterances between
two bursts, in the middle of a sentence, and a wall-clock stable rule fired on almost every
burst (each time a planner call with a screenshot). A 10-second request spoken without a
pause makes no stable draft. The user setting "End-of-speech pause" is `endSilenceMs`.

## Voice activity (`VoiceActivityDetector`)

A small detector on the raw samples of each microphone buffer (channel 0, hardware rate),
in `AudioInputPath` next to the level meter, after the buffer is fed to the analyzer (so a
finalize it leads to covers that buffer). Pure: samples in, `VoiceActivity` out
(`through`, the audio processed; `speechEnd`, where the newest speech ended). The clock is
samples counted, the same audio clock the recognizer's ranges use.

| Rule | Default |
|---|---|
| Frames of `frameMs`; a frame is loud when its level is `thresholdDB` above the noise floor and above `minimumDB`. | 10 ms, 10 dB, -62 dBFS |
| The floor falls to quieter frames at once (half the gap a frame) and rises slowly through frames that are not loud (2 % of the gap a frame). | |
| Loud audio that stays within `steadyRangeDB` for `steadyMs` is noise (a fan, a hum): it becomes the floor, and the speech end goes back to where it was before it began. Speech always rises and falls between syllables. | 6 dB, 1 s |
| After `onsetGapMs` of silence, speech starts again only with `onsetMs` of loud frames in a row, so a click does not restart the silence. Inside speech every loud frame counts. | 150 ms, 30 ms |
| Updates: the first of each stretch of speech, one every 200 ms of audio while it goes on (so the tracker can tell sound that brings no words), then one per buffer of silence for up to 10 s. | |

Tested on synthetic buffers: silence, tone bursts standing in for syllables, steady noise
under them (-42 dBFS), a fan that starts after the speech, a 60 Hz hum, a 5 ms click,
quiet speech (-45 dBFS over a -65 dBFS floor), and any buffer size. Not tested on a real
microphone: its floor, its tap's real buffer size (the end is as late as one buffer) and
non-steady noise (music, other voices, which count as speech, so the recognizer's own
pause ends the utterance as before).

## The end of speech, measured

`SH_EARS_TIMING=1 swift test --filter EarsTimingTests` plays ten sentences made with `say`
through the microphone's own path (`AudioInputPath`, 21 ms buffers), the on-device
transcriber and `LiveVoiceSource` on its real timers, at real speed, then 4.5 s of silence,
with no microphone and no sound. It prints one table per variant and end pause
(`SH_EARS_VARIANTS`, `SH_EARS_PAUSES`; `SH_EARS_TRACE=1` prints every result and event).
Times are ms after the true end of speech, measured from the samples (the last 10 ms frame
above -50 dBFS); a negative end means the utterance ended inside the sentence. s08 has a 700 ms pause in the middle, s09 stops on "and" for 1 s, s10 is
20 words with a 340 ms pause at its comma.

| Sentence | Before, 800: full text / stable / end | Before, 500: end | After, 800: full text / stable / end | After, 500: end |
|---|---|---|---|---|
| s01 Open Slack. | +318 / - / +1311 | +1293 | +335 / - / +866 | +582 |
| s02 Open Slack and search for Clay. | +102 / - / +1094 | +1091 | +101 / - / +903 | +577 |
| s03 Scroll down. | +251 / - / +1241 | +1237 | +255 / - / +837 | +539 |
| s04 Press command K. | +163 / - / +1143 | +1146 | +156 / - / +862 | +555 |
| s05 Send Clay a message saying I am running late. | +708 / - / +1713 | +1713 | +713 / +713 / +881 | +577 |
| s06 Now make it bold. | +122 / - / +1100 | +1107 | +115 / - / +889 | +558 |
| s07 Work out fifty eight times thirty seven. | +920 / - / +3314 (backstop) | +2943 | +839 / - / +870 | +553 |
| s08 ... notes app [700 ms] and type hello world. | +260 / - / +1261 | +1261 | +258 / +395 / +875 | split: -1275 |
| s09 Open Safari and [1 s] go to the weather page. | split: -292 | split: -310 | +642 / +642 / +860 | +667 |
| s10 (20 words) | +349 / - / +3763 (backstop) | +3435 | +345 / +413 / +904 | +587 |
| Median end (worst) | +1261 (+3763) | +1261 (+3435) | +875 (+904) | +577 (+667) |

Before: the rules of the previous release (variant `old`, the same numbers as the code
before the change). After: the defaults. Full text is the first result whose words are
the utterance's words; stable is the last stable draft before the end. Recognizer results
came about 950 ms apart during speech (890 to 1060) in both. Before, a stable draft never
fired on these sentences; after, it fires at +400 to +710 at 800 and rarely at 500, where
the end comes first.

- s08 at 800 is one utterance; at 500 the 700 ms pause ends it (the words give no reason
  to wait), and the rest comes out as "And Taipello World." (the finalize split, above).
- s09 is one utterance at both settings ("Open Safari in. Go to the weather page."):
  the trailing connective gives 1500 / 1200 ms. Before, it was two utterances at both.
- What gave the gain, measured the same way: the audio pause alone (variant `audio`, no
  finalize) only ends when a burst covers the speech (median +1110 at 800, +936 at 500);
  asking for the final text at the pause is what removes the wait for the next burst. An
  early finalize after 200 ms of silence (`early200`) ends about 70 ms sooner but splits
  the segment at every short pause: s08 lost its second half and s10 became "Open the
  calendar. Find my meeting..."; dropped.
- With a grammar that says when a request is complete (variant `grammar`, which knows each
  full sentence), the five short commands end +402 to +435 ms after the speech at either
  setting; longer ones only once the recognizer's text is complete (s05 +736 at 800), since
  the grammar sees the words so far, which lag up to a burst. A grammar that calls any
  finished-looking words complete (`naive`) ends everything at about +420 but cuts s08 at
  its 700 ms pause ("Open the notes app" is a request on its own); with a 300 ms short
  pause it also cut s10 at its 340 ms comma, with 350 ms it does not. Hence 350 ms, which a
  real voice's pauses must confirm.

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
- on a stable draft that is not a quick request the loop can run now (a quick request whose
  app is not found, whose click finds no one element by its label, or whose `type` meets a
  focus that takes no typing counts as not one), send the request's first model turn with the
  draft as its text and hold its reply; when the utterance ends with the same words (ignoring
  case, spaces, and the marks a recognizer adds or moves) the held commands run at once, with
  no second call. Other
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
draft (the tracker needs three words); it ends after the short pause for a finished quick
request (350 ms, `QuickSpeechShape`) and runs as one.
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
live session that takes audio (none yet), and it is never written to disk. With "Start
while I'm still talking" on, screen frames can reach the actor's provider (or, with a
planner, the planner's) before you finish speaking: a pause sends the request's first model
turn or starts the plan. The setup's screen line says so ("... while a task runs and while
you talk", `ScreenDestination.sendsWhileTalking`). Turn it off in Settings > General > Voice to
send nothing until the task is committed. Neither the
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
swift test --filter SecondHandVoiceTests                        # tracker, voice activity, audio helpers, LiveVoiceSource on a fake backend
SH_LIVE_SPEECH=1 swift test --filter LiveSpeechTests            # the real transcriber (macOS 26)
SH_EARS_TIMING=1 swift test --filter EarsTimingTests            # the end of speech, timed (about 2.5 min per variant)
```

The live tests make their audio at test time with `/usr/bin/say` (no audio is stored in
the repo): a file transcribed on device, "Stop." as a stop command, buffers streamed
the way the microphone feeds them, and the whole `LiveVoiceSource` on its real timers
with a file played at real speed in place of the microphone. They need no microphone,
and the speech model downloads once.

## Not covered yet

- The real microphone path and the app's voice UI have been built and compiled but not
  exercised by a person here. The end-of-speech timings above are on synthetic speech
  with digital silence between words; a real voice, room noise and the microphone's own
  buffer size can only be judged live.
- An AVAudioEngine tap may never fire with some Bluetooth microphones (one forum
  report); not worked around.
- `DictationTranscriber`, Apple's fallback for languages `SpeechTranscriber` lacks, is
  not used: those languages report "unsupported".
