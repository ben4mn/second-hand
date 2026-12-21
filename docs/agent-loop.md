# Agent loop (outline)

Phase 1 freezes the shape; Phase 4 implements `AgentLoop.run`. Code:
`Sources/SecondHandAgent` (`AgentState`, `AgentEvent`, `AgentLoop`, `LatencyStage`).

The loop only talks to protocols (`FrameSource`, `ActionExecutor`,
`OverlayRenderer`, `ModelSession`, `SafetyPolicy`, `ActionContextProvider`), so
it never imports Capture or Input. The app wires concrete types into
`AgentDependencies`.

## States

| State | Meaning |
|---|---|
| `idle` | No task. |
| `thinking` | A turn was sent; no command from it yet. |
| `acting` | Commands are executing. The model may still be streaming this turn. |
| `waitingForUser(question\|confirmation)` | Blocked on `ask`, `confirm`, or a policy confirmation. |
| `waitingForUser(speech)` | The user talked over the agent (voice). Input has stopped; the task continues when the utterance ends. |
| `paused(userInterrupt\|error)` | Stopped; resumes only when the user asks. |

## Transitions (`AgentState.next(on:)`)

| From | Event | To |
|---|---|---|
| any | `stop` | `idle` |
| `idle`, `paused` | `userMessage` | `thinking` |
| `paused` | `resume` | `thinking` |
| `thinking`, `acting`, `waitingForUser` | `userMessage` | `thinking` (current turn is interrupted) |
| `thinking` | `firstCommand` | `acting` |
| `thinking`, `acting` | `turnDrained(done: true)` | `idle` |
| `thinking`, `acting` | `turnDrained(done: false)` | `thinking` (next turn: fresh frame + receipts) |
| `thinking`, `acting` | `needsUser(w)` | `waitingForUser(w)` |
| `waitingForUser(question)` | `userAnswered` | `thinking` |
| `waitingForUser(confirmation)` | `userConfirmed(true)` | `acting` (queue continues) |
| `waitingForUser(confirmation)` | `userConfirmed(false)` | `thinking` (queue dropped, model told) |
| `thinking`, `acting` | `userInterrupted(k)` | `paused(userInterrupt(k))` |
| `waitingForUser` | `userInterrupted(doubleEscape)` | `paused` (other keys answer the prompt) |
| `thinking`, `acting` | `userSpeaking` | `waitingForUser(speech)` (queued input dropped, turn interrupted) |
| `waitingForUser(speech)` | `userMessage` | `thinking` (the transcript is the next turn's user text) |
| `waitingForUser(speech)` | `resume` | `thinking` (only noise was heard) |
| `thinking`, `acting`, `waitingForUser` | `failed(m)` | `paused(error(m))` |

Anything else is ignored (`next` returns nil).

## Event flow of one turn (Phase 4)

```
user text ──► idle→thinking
  frames.latest() ─► frames.encode(id, maxLongSide: caps.maxImageLongSide)      [capture→encoded]
  model.send(TurnInput{text, [SentFrame], receipts, notes})
  parser = ActionStreamParser(initialFrame: sent frame id)

model.events:
  .actionText(t) ─► parser.feed(t) ─► each ParsedCommand, in order:             [send→first token]
     first one ─► thinking→acting                                                [first token→first command]
     .binding   ─► nothing (parser already rebound)
     .pointer/.keyboard:
        mapper  = CoordinateMapper(frameInfo(cmd.frame).geometry, sent pixel size, session space)
        stale   = frames.hasChanged(since: cmd.frame, until: frame before this turn's first input,
                                    near: mapper(anchor), radius: 48pt)
                  (changes the turn's own input caused never make a chained command stale)
                  ─► receipt .skippedStale, drop the rest of this turn's input commands
        context = contextProvider.context(at: mapped anchor)
        verdict = safety.review(cmd, context)     (+ safety role model for risky ones, below)
                  .block ─► receipt .blocked;  .confirm ─► waitingForUser(confirmation)
        overlay.showIntent(cmd); executor.execute(cmd, mapper) ─► Receipt         [command→executed]
     .timing:  wait ─► sleep (capped);  wait-change ─► frames.waitForSettle(after: latest)  [action→settle]
     .overlay: overlay.draw(cmd, mapper)
     .user:    say ─► UI/TTS; ask/confirm ─► waitingForUser; done ─► remember done
  .textDelta ─► UI only;  .speech ─► audio out
  .turnFinished ─► parser.finish() (run the rest) ─► turnDrained(done:)
  .retrying(error, afterSeconds:) ─► not a reply: the first-byte clock restarts when the
                   request is resent
  no event within firstByteTimeoutMs (120 s for a loopback server) of the request going
  out, or none for streamIdleTimeoutMs after the first
                ─► model.interrupt(), the turn fails with a retryable error (the provider's
                   own, e.g. HTTP 429, if the request had failed before): resent if no input
                   ran (maxTurnRetries, after at least its retry-after), else paused(error)

executor.userInterrupts ─► executor.abortAll, model.interrupt() ─► paused
                           next turn carries TurnNote.userInterrupted(kind)
                           (between turns: the next turn does not run; a double Escape stops)
                           waiting for the user: see "Answers and the user's input" below.
stop() ─► executor shut off for good, every wait (role call, timed wait, question) left
          at once, models interrupted but not waited for beyond stopGraceMs (300 ms)

userStartedSpeaking() (voice, while thinking/acting)
         ─► waitingForUser(speech); abortTurn(.userInterrupt(.voice)): executor.abortAll,
            model.interrupt() (between turns: abortAll, and the next turn is not sent)
userFinishedSpeaking(utterance)
         text     ─► same task; next turn: userText = transcript, TurnNote.userInterrupted(.voice)
         "stop"   ─► the run stops (.stopped)
         nothing  ─► resume: next turn has TurnNote.userInterrupted(.voice) + a "said nothing" note
         (no end within maxSpeechWaitMs: treated as nothing)
```

## Prompts

Every wait for the user's answer, a question (`ask`) or a confirmation (`confirm`, or a
policy `.confirm`), gets a fresh `PromptID` (unique across sessions). The loop publishes
it with the prompt (`AgentUpdate.question(_:id:)`, `.confirmationNeeded(reason:id:)`;
`pendingPromptID` while it waits), and the runtime sends it as
`SessionEvent.promptRequest(PromptRequest{id, prompt})` right before `.prompt(prompt)`.

- `answer(id:text:source:)` answers only the question `id`, `confirm(id:approved:source:)`
  only the confirmation `id`, and only while that prompt is the one pending. `source`
  (`AnswerSource`: `userInterface`, `voice`, `programmatic`, default `programmatic`)
  says how the user answered; only `userInterface` excuses the input that gave it. Any other answer is
  ignored and the pending prompt stays pending, so an answer meant for one prompt (a
  double click on Allow) can never approve the next one, which the user has not read.
- The id is cleared when the wait ends (answered or stopped); a late answer for it does
  nothing.
- `answer(_:)` and `confirm(_:)` without an id still answer whatever is pending, as they
  always did. They are deprecated (on `AgentLoop` and `Session`). `confirm(_:)` counts as
  answered in the HUD. `AgentLoop.answer(_:)` counts as spoken; `Session.answer(_:)`,
  which voice also uses, counts as spoken when the text is the utterance voice reported
  just before (`noteVoice`), and as answered in the HUD otherwise.
- Voice answers a question only (`VoiceTarget.answer`). An answer, by voice or with the
  confirmation's own id, never approves a confirmation.

## Answers and the user's input

Safety goal: no command planned from an old screen runs after the person has used the
Mac. Hands' arbiter is the only owner of what follows (the prompt, the answer, the
window, "the person acted"); the loop and Hands ask it (`InterruptLatch`). Nothing here
is decided by elapsed time.

**Stamps and actions.** The arbiter judges every event by its own `CGEvent` timestamp on
the loop's clock (CLOCK_UPTIME_RAW nanoseconds; `EventStamp` reads the stamp as
nanoseconds or as mach ticks, whichever lands near now, and falls back to the callback
time when the event has no stamp). An *action* is a mouse button down, a key down (not
a repeat), a modifier key going down, or a scroll. Ups, key repeats and pointer movement
are never actions.

**A. The last-moment check (the backbone).** A command that waited between its review
and its execution (a prompt, or waiting for the person to go quiet) is checked again right
before it goes to Hands:
- the stale check near its target, from the frame of its review to the newest frame
  (`hasChanged(since: reviewFrame, until: nil, near: target)`);
- the context: with a target point, the element under it (role, title, description,
  secure flag) must be the one the review saw; for `key`, `type` and any command without
  a target point, the frontmost app and the focused element must be the ones the review
  saw (`AXContextProvider` reports the focused element when there is no point).

On any difference the command does not run (receipt `failed: not run: the screen or
focus changed after it was approved`), the rest of the turn is dropped, and the loop
re-plans (below). Hands then begins the command in one locked step that refuses it if
the person acted (`InputArbiter.beginCommand`), so nothing they do after the check slips
through; what remains uncovered is a change the app makes on its own in the few
milliseconds between the check and the first event posted.

**B. A confirmation answered in the app** (`AnswerSource.userInterface`: the HUD).
- From the moment the prompt is registered (before it is shown) Hands watches, and the
  arbiter records every action with its stamp.
- T is when the loop received the answer. The *answering gesture* is the one action with
  the latest stamp at or before T, with its up, its key repeats and movement while its
  button is held, whenever those events are delivered. It is excused and starts no quiet
  period: after Allow with a still pointer the approved command runs at once (after A).
  Pointer movement after T delays it through the pointer quiet period (600 ms).
- Any other action stamped between the prompt appearing and T (the person used the Mac
  while the prompt was open; a double-click on Allow is two actions), or any action
  stamped after T before the next command begins (they used it after answering), means
  nothing planned earlier may run: the approved command and the rest of the turn are
  dropped with receipts that say why (`failed: not run: the user clicked, typed or
  scrolled while the prompt was open or after answering`), held input is released, the
  loop waits for quiet (a stop ends that wait at once) and a settled screen, and a new
  turn starts from a fresh frame with a note. No pause, no Resume click. The approval is
  not carried over: the model is not told it was given, and if it asks for the action
  again the person is asked again. A new pre-command window opens at the fresh frame,
  with nothing excused.
- A late event that changes which action is the latest before T is judged again; the
  safe direction (re-plan) wins.
- The window closes, atomically with Hands starting to watch, when the next command
  begins (after its quiet wait). Then any real input is a takeover and pauses the run.
  Pressing held keys again after the answer is not the next command: the window stays
  open, and if the person then acts, those keys are released with everything else.
- Input that never goes quiet pauses the run after the give-up time (`maxQuietWait`,
  3 s), as before the first command of a run.

**C. Questions.** The asking turn ends at `ask`; the next turn is planned from a frame
taken after the answer, so input before the answer is irrelevant and never counted,
however the question was answered. After an answer typed in the HUD the window follows
B (an action after T drops the turn in flight and re-plans); after a spoken or
programmatic answer Hands keeps watching and input pauses the run.

**D. A confirmation answered at a terminal** (`AnswerSource.terminal`, the CLI's
`--on-confirm ask`). What was typed or clicked up to the answer is the answering act and
is not counted; input after it pauses the run, as for voice. Check A then decides: a
pointer command runs if its target and the element under it are unchanged; a keyboard
command runs only if the frontmost app and focused element are the ones reviewed, which
they usually are not, because the terminal now has focus. The CLI does not bring the
reviewed app back to the front (a process at a terminal cannot reliably activate another
app), so approve keyboard actions from the app, not from a terminal.

**E. Voice and code** (`AnswerSource.voice`, `.programmatic`) answering a confirmation:
no input gave the answer, so mouse or keyboard input during the wait is a takeover: the
confirmed command does not run and the run pauses. (Voice never approves; it answers
questions only.)

**Runs.** The window is closed when a run starts and when it ends, so nothing carries
over to the next run on the same loop.

**Double Escape** stops the run at any time: during the prompt, in the window, during a
quiet wait, while the run is paused.

## Held input

The loop tracks what the agent holds (`hold` that ran, not yet released).

- Before any wait for the user (question or confirmation) it lets go of everything
  (`abortAll`, "waiting for the user"): the user acts in the HUD meanwhile, and a held key
  or button would change what their input does.
- After the answer, held keys are pressed again (the same `hold` commands, through the
  gate and the quiet period), so an approved click after `hold shift` is still a
  shift-click. A held mouse button is not pressed again (letting it go may have dropped
  what it dragged): the pending command does not run (receipt `failed: not run: what you
  held was released while waiting for the user`), the turn ends, and the next turn has a
  note saying what was let go. The same note goes out if a key cannot be pressed again.
- An error pause (provider error, stall, turn limit) always releases everything; the end
  of the task releases what is held. A takeover and a stop release it already.
- A stalled turn ends after `stopGraceMs` even if the model never ends it.

## Voice (docs/ears.md)

- **Barge-in.** `userStartedSpeaking()` works only while thinking or acting; a question
  is answered with `answer` (the runtime passes the utterance there) and a confirmation
  is never given by voice (see Prompts). Speech that starts before the first turn is sent keeps the
  task: the next turn's user text is the task, a newline, then the transcript. Speech
  during the check of `done` continues the task with the transcript. An utterance that
  ends without a start (the start was missed) barges in at once.
- **Speculative planning.** `prepare(draft:)` starts a planner call on a stable draft
  while the user is still talking. It needs an idle loop, planning not `never` and a
  planner session of its own (never the actor's). One at a time: a newer draft
  interrupts the older call. When the task matches the draft after lowercasing,
  collapsing whitespace and dropping trailing punctuation, `run(task:)` uses the plan if
  it is finished when the run starts. It never waits for it: a call still in flight is
  interrupted and dropped. Only with `planFirst` does the run wait for it, and plan
  afresh for a task that does not match. The question is the same one `run` would ask.
  Nothing is sent to the screen before the run starts.

Commands run strictly in `seq` order, one at a time. Parsing never waits for
execution: the parser buffers, the executor drains. Receipts accumulate and go
out with the next turn.

## Model roles in the loop

See docs/model-setups.md for the setups. Unset roles fall back to the actor.

| Role | Called when | On the critical path? | Latency cost |
|---|---|---|---|
| actor | Every turn: frames in, commands out. | Yes, always. | Full turn: first token (catalog estimate 0.5–1.5 s) plus streaming. Sets the grade. |
| planner | Before the first turn only with `planFirst` (off by default; a plan made ahead by voice is used if it is finished). After `failedTurnsBeforePlanning` (2) failed turns in a row (stale/failed receipts, no progress), and when the stall check says STUCK. | Yes, on those turns: the next turn waits for the plan. | One stronger-model call, ~1–3 s, then its plan goes into the actor's next turn as a note. |
| watcher | Two checks. When a turn ran `done` (`verifyDone`): "is the task complete?" (YES/NO) from a fresh frame. After `stallTurns` (3) turns in a row without a screen change: PROGRESSING, STUCK or BLOCKED. | Yes: the task ends, or the next turn starts, after the answer. | Short classifier call (~0.3–0.6 s, estimate). |
| safety | Before input commands that the rule-based `SafetyPolicy` marks risky (send, delete, pay, post, settings). | Yes, but only for those commands. | One classifier call (~0.3–0.6 s) before the command; plain clicks and typing skip it. |

Each role gets its own `ModelSession` with `SessionConfig.role` set. Every role call is
bounded by `roleTimeoutMs` (10 s).

## Activity

While the loop waits on a role between turns it says why, so the UI can show it:
`AgentUpdate.activity(AgentActivity?)`, forwarded by the runtime as
`SessionEvent.activity(SessionActivity?)` (tag `activity`).

| Activity | From | To |
|---|---|---|
| `planning` | the `planFirst` planner call starts (or the wait for a plan made ahead) | its plan is in |
| `checkingResult` | the watcher's check of `done` starts | its answer is in |
| `recovering` | the stall check, or a recovery plan after failed turns or STUCK, starts | its answer is in |

Each start is followed by `.activity(nil)` when the call ends, also on a timeout or error.

## Latency stages (`LatencyStage`)

| Stage | From → to |
|---|---|
| `captureToEncoded` | `FrameInfo.capturedAt` → `EncodedFrame.encodedAt` |
| `sendToFirstToken` | `model.send` called → first `actionText`/`textDelta` |
| `firstTokenToFirstCommand` | first token → first `ParsedCommand` out of the parser |
| `commandToExecuted` | command parsed → its `Receipt.finishedAt` |
| `actionToSettle` | receipt `finishedAt` → `waitForSettle` returns (after a `wait-change` or the turn's last input) |
| `turnTotal` | turn start (before encoding) → ready for the next turn (after the settle) |
| `frameToFirstCommand` | the later of the turn's frame `capturedAt` and the turn start → first `ParsedCommand` of the turn (a static screen's newest frame can be seconds old; it is still current when the turn starts) |

The per-turn numbers leave out everything around the turns, so the task has its own
stages (`LatencyStage.taskStages`). The loop records `plan`, `firstAction` and
`doneCheck`; the runtime's `Session` records `startup`, `teardown` and `taskTotal`
into the same `AgentLatency`.

| Task stage | From → to |
|---|---|
| `startup` | `Session.run` called → components up, model sessions started, first frame ready |
| `plan` | a planner call the loop waits for starts → its plan is in (the `planFirst` plan, a recovery plan) |
| `firstAction` | the run was requested (`run(task:…, startupNanoseconds:)` counts the caller's startup) → the first input command is handed to Hands, minus any time the run was paused |
| `doneCheck` | the watcher's check of `done` starts (encode included) → its answer is in |
| `teardown` | the loop ended → input released, overlay hidden, capture, models and audit closed |
| `taskTotal` | `Session.run` called → teardown finished |

`AgentLoop.latency` (`AgentLatency`) records each stage into Core's
`LatencyRecorder` (keyed by `stage.rawValue`, nearest-rank percentiles, the same
type SecondHandBench uses) and keeps the command and turn of every sample;
`exportJSON(metadata:)` writes the summaries plus samples, and (report `version` 2, so
a strict older decoder fails cleanly on the new stage names) a `task` object with `startupMs`, `planMs`, `firstActionMs`, `doneCheckMs`,
`teardownMs` and `totalMs`: each the sum of that stage's samples, absent when none was
recorded. Version 1 reports still decode, with `task` nil. `secondhand run
--latency-json` writes this report plus `usage`, `prompts` and `turns`. Frame → first command
(the readiness headline) is recorded directly as `frameToFirstCommand`; it equals
`captureToEncoded + encode→send + sendToFirstToken + firstTokenToFirstCommand`.

## Defaults (`AgentSettings`)

`wait-change` timeout 3000 ms, settle quiet period 120 ms, max `wait` 10 s, stale
radius 48 pt, JPEG quality 0.7, longest wait for a barged-in utterance to end
(`maxSpeechWaitMs`) 30 s. No planner call before the first turn (`planFirst` false;
`secondhand run --plan-first` turns it on). Every `done` is checked by the watcher
(`verifyDone` true). `verifyDoneOnlyWhenUnseen` (off; `--verify-done unseen`) skips the
check when the turn that wrote `done` ran no input, the screen has not changed since
the frame the actor saw, and the watcher has not rejected a `done` since the last input
(a NO is never overridden by repeating `done`); `--verify-done never` turns the check off. An actor turn
whose stream sends nothing for 20 s after the request goes out (`firstByteTimeoutMs`;
120 s, `localFirstByteTimeoutMs`, for a loopback server), or goes quiet for 30 s once it
has started (`streamIdleTimeoutMs`), is cancelled; the provider's backoff is not counted;
0 turns a limit off.
