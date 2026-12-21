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

Safety goal: no command planned from an old screen runs after the user has used the Mac.

1. **During the wait** for an answer Hands watches (`InterruptLatch.watch`, also before
   any command ran): real input latches it.
2. **Spoken or programmatic answer** (`AnswerSource.voice`, `.programmatic`): no input
   gave it, so mouse or keyboard input during the wait is a takeover. The confirmed
   command does not run, the next turn is not sent, the run pauses.
3. **Answer in the app's own UI** (`AnswerSource.userInterface`: the HUD, the CLI's
   terminal): the input during the wait gave the answer. Its latch is cleared and the
   pre-command window opens (`InterruptLatch.openWindow`), from the answer until the next
   command starts. In the window:
   - All input is pre-command input, as before the first command of a run: nothing
     latches. It delays the next command through the normal quiet periods (pointer
     600 ms, click 1.2 s, keyboard 800 ms) and the normal give-up time (`maxQuietWait`,
     3 s), after which the run pauses as before.
   - Input stamped before the answer, or within `answerInputGraceMs` (500 ms) after it,
     is the answering gesture and changes nothing else, whenever its event arrives.
   - Pointer movement alone changes nothing else: once the user is quiet, the pending
     approved command runs, subject to its stale check and Hands' gate.
   - A click, key or modifier press, or scroll after the grace means the screen or focus
     may have changed: nothing planned earlier may run. The pending approved command and
     the turn in flight are dropped; their receipts say `failed: not run: the user
     clicked, typed or scrolled after answering` (Hands refuses the command too, if it
     got that far). Held input is released. The loop waits until the user is quiet and
     the screen settles, then starts a new turn from a fresh frame with a note that the
     user used the Mac after answering (and that held input was let go). The run
     continues; no Resume click. The approval is not carried over (the model is not told
     it was given): if the model asks for the risky action again, the user is asked
     again. A new window opens at the fresh frame, with no grace.
4. **When the next command starts** (after its quiet wait in Hands), the window closes:
   any real input is a takeover and pauses the run, as everywhere else.
5. **Double Escape** stops the run at any time, in every one of these phases.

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
