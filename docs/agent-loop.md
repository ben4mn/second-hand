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
| `waitingForUser(nextRequest)` | A session that stays open after `done` (`staysOpenAfterDone`) waits for the user's next request. Not active: nothing is sent and the user's mouse and keyboard do nothing to the session (see "A session that stays open"). |
| `paused(userInterrupt\|error\|targetChanged)` | Stopped; resumes only when the user asks. `targetChanged(text)`: the last-moment check refused the same command twice; the text tells the user what to do. |

## Transitions (`AgentState.next(on:)`)

| From | Event | To |
|---|---|---|
| any | `stop` | `idle` |
| `idle`, `paused` | `userMessage` | `thinking` |
| `paused` | `resume` | `thinking` |
| `thinking`, `acting`, `waitingForUser` | `userMessage` | `thinking` (current turn is interrupted) |
| `thinking` | `firstCommand` | `acting` |
| `thinking`, `acting` | `turnDrained(done: true)` | `idle` |
| `thinking`, `acting` | `requestDone` | `waitingForUser(nextRequest)` (a `done` taken with `staysOpenAfterDone`) |
| `thinking`, `acting` | `turnDrained(done: false)` | `thinking` (next turn: fresh frame + receipts) |
| `thinking`, `acting` | `needsUser(w)` | `waitingForUser(w)` |
| `waitingForUser(question)` | `userAnswered` | `thinking` |
| `waitingForUser(confirmation)` | `userConfirmed(true)` | `acting` (queue continues) |
| `waitingForUser(confirmation)` | `userConfirmed(false)` | `thinking` (queue dropped, model told) |
| `waitingForUser(confirmation)` | `safetyReviewed(true)` | `acting` (the safety model's ALLOW, only with `safetyModelMayAutoApprove`) |
| `waitingForUser(confirmation)` | `safetyReviewed(false)` | `thinking` (the safety model's BLOCK: blocked, queue dropped) |
| `thinking`, `acting` | `userInterrupted(k)` | `paused(userInterrupt(k))` |
| `waitingForUser` | `userInterrupted(doubleEscape)` | `paused` (other keys answer the prompt) |
| `waitingForUser(nextRequest)` | `userInterrupted(k)` | nothing (the loop ends the session itself on a double Escape) |
| `thinking`, `acting` | `userSpeaking` | `waitingForUser(speech)` (queued input dropped, turn interrupted) |
| `waitingForUser(speech)` | `userMessage` | `thinking` (the transcript is the next turn's user text) |
| `waitingForUser(nextRequest)` | `userMessage` | `thinking` (the next request) |
| `waitingForUser(speech)` | `resume` | `thinking` (only noise was heard) |
| `thinking`, `acting`, `waitingForUser` | `failed(m)` | `paused(error(m))` |
| `thinking`, `acting`, `waitingForUser` | `targetChanged(m)` | `paused(targetChanged(m))` |

Anything else is ignored (`next` returns nil).

## Event flow of one turn (Phase 4)

```
user text ──► idle→thinking
  elements.snapshot(80 ms, 150) ─┐ beside the encode (actor turns only; waited for at most
                                 │ 80 ms + 150 ms from its start, then sent without it)
  frames.latest() ─► frames.encode(id, maxLongSide: caps.maxImageLongSide)      [capture→encoded]
  focus = targets.identity(at: nil)  (the element with keyboard focus at that frame)
  list  = ElementListText.render(snapshot, mapper of the sent picture), kept with that frame
  model.send(TurnInput{text, [SentFrame], receipts, notes, focus, elements: list})  ("Keyboard focus: Claude, text area "Prompt"")
  parser = ActionStreamParser(initialFrame: sent frame id)

model.events:
  .actionText(t) ─► parser.feedItems(t) ─► each ParsedCommand or ParseIssue, in order: [send→first token]
     a line that does not parse (invalidArguments, lineTooLong) ─► the rest of the turn held
                back, a `done` after it not taken (see "A line that does not parse")
     first one ─► thinking→acting                                                [first token→first command]
     .binding   ─► nothing (parser already rebound)
     .pointer/.keyboard:
        mapper  = CoordinateMapper(frameInfo(cmd.frame).geometry, sent pixel size, session space)
        click "Label" / eN / eN "Label": ElementListText.pick(in: the list kept with cmd.frame),
                  then elements.locate(it) ─► its center, mapped to the picture: cmd = click x,y
                  (same button and count), and on as below without the stale check; a miss ─►
                  receipt `not run: "4" is gone; ...`, rest of the turn held back (see "The
                  element list in a turn")
        stale   = frames.hasChanged(since: cmd.frame, until: frame before this turn's first input,
                                    near: mapper(anchor), radius: 48pt)
                  (changes the turn's own input caused never make a chained command stale)
                  ─► receipt .skippedStale, hold back the rest of this turn's input commands;
                     the same verb at the same target stale again (no input between): runs if
                     the element under it is the same one, else the run pauses (below)
        context = contextProvider.context(at: mapped anchor)
        verdict = safety.review(cmd, context, focus, request: the user's own words for this
                  request, with requestCanApprove)
                  .block ─► receipt .blocked;  .confirm ─► waitingForUser(confirmation) at once,
                  the safety role model reviewing beside it (below);  .allowedByRequest ─► runs
                  as .allow, no prompt, no safety call, AgentUpdate.approvedByRequest(seq:)
                  once (docs/brain.md, "The request can approve")
        type/key: each chord or piece only if the focus read right before it is the expected
                  focus and its mark lets it through (see "See before you type") ─► else not
                  run, rest of the turn dropped
        click:    by coordinates, just outside the working app's window, on another app ─► not
                  run, rest of the turn dropped (see "A click just outside the working window")
        overlay.showIntent(cmd); executor.execute(cmd, mapper) ─► Receipt         [command→executed]
     .timing:  wait ─► sleep (capped);  wait-change ─► frames.waitForSettle(after: latest)  [action→settle]
     .app:     open-app ─► launcher: resolve, safety, the person's input, open, wait until in front
     .overlay: overlay.draw(cmd, mapper)
     .user:    say ─► UI/TTS; ask/confirm ─► waitingForUser; done ─► remember done
               (without verifyDone, after input in the same turn: not run, the next turn looks
               first, unless that input was only open-app that came to the front; see
               "`done` waits for the picture after the last input")
  .textDelta ─► UI only;  .speech ─► audio out
  .turnFinished ─► parser.finish() (run the rest) ─► turnDrained(done:)
  .retrying(error, afterSeconds:) ─► not a reply: the first-byte clock restarts when the
                   request is resent
  no event within firstByteTimeoutMs (120 s for a loopback server) of the request going
  out, or none for streamIdleTimeoutMs after the first
                ─► model.interrupt(), the turn fails with a retryable error (the provider's
                   own, e.g. HTTP 429, if the request had failed before): resent if no input
                   ran (maxTurnRetries; a request that got nothing back at once the first time,
                   a provider's error after 500 ms and at least its retry-after), else
                   paused(error)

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
  (`AnswerSource`: `userInterface`, `voice`, `programmatic`, `terminal`; default
  `programmatic`) says how the user answered; only `userInterface` excuses the press that
  gave it. Both return an `AnswerResult` the UI may ignore: `accepted`, `notPending` (not
  the prompt pending: answered, replaced, or the run ended; nothing happens), or `tooSoon`
  (refused; the prompt stays up): a press within 500 ms of the previous answer (see B), or
  an answer by pointer, keyboard or typed terminal input sooner than `promptMinVisibleMs`
  (500 ms) after the prompt appeared, since nobody reads a prompt that fast. Spoken and
  programmatic answers are exempt from the second rule. A refused press is excused, so it
  never counts against a deliberate answer later; the CLI asks again after an answer typed
  ahead. `Session.confirm(id:...)` and `answer(id:...)`
  return the same.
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
Mac, and an approval only ever runs on what was reviewed. Hands' arbiter is the only owner
of the person's input around a prompt (the prompt, the answer, the window, "the person
acted"); the loop and Hands ask it (`InterruptLatch`).

**Stamps.** The arbiter judges every event by its own `CGEvent` timestamp on the loop's
clock (CLOCK_UPTIME_RAW nanoseconds). `EventStamp` reads the stamp as nanoseconds or as
mach ticks, whichever is the one plausible reading near now; where both fit (the first
seconds after startup on Apple Silicon, where ticks read as nanoseconds would look too
early) and where neither does (an event built in code, stamp 0), it uses the callback
time. Where ticks are nanoseconds (timebase 1/1) there is nothing to guess.

**What counts.** From the moment a prompt is registered (before it is shown) the arbiter
records every key and button event with its stamp. A *press* is a mouse button down, a
key down that is not a repeat, a modifier going down, or a scroll. Around a prompt also:
a repeat of a held key counts (the person is typing), unless it is the answering key's
own; and after the answer an up counts when its down was not the answering gesture's (a
drag picked up before the answer and dropped after it). Pointer movement never counts; a
modifier going up never counts.

**A. The last-moment check.** When a prompt is raised (the model's `confirm` or `ask`, or
a policy `.confirm`) the loop records what input would hit (`PromptRecord`, through
`TargetIdentifying`): the newest frame, the element with keyboard focus with its window
and app, and for a reviewed command the element under each of its points (both ends of a
drag). Elements are compared by identity (`CFEqual` on the Accessibility element, in the
runtime), never by their text. Held to it, right before it goes to Hands:
- the approved command itself;
- every later command of the same turn: pointer commands by the screen near their
  target, from the record's frame up to the turn's first input after the prompt (as in
  the turn's own stale check); keyboard commands by the focus, until a click, a drag or
  keyboard input ran after the prompt (from then on the focus is where the agent put it);
- held keys before they are pressed again after the answer;
- after a question, the next turn's first keyboard commands, when the screen did not
  settle after the answer (otherwise that turn's frame already shows what happened).

A pointer command must find the screen near each point unchanged and, where the record
has the element under a point, the same element, in the same window and app. An element
of Second Hand's own (the HUD grows during a prompt and keeps the mouse a moment after an
answer) is never the target: that point falls back to the screen check, as it does when
Accessibility gives nothing. A keyboard command must find the same app in front and,
where both lookups name one, the same focused element in the same window; focus in
Second Hand's own panel is waited out for up to `ownFocusWaitMs` (500 ms) first, and if
it stays there the command does not run. Without element identities (no
`TargetIdentifying`: tests, the script runner) role, title, description and the secure
flag are compared instead.

On any difference the command does not run (receipt `failed: not run: the screen or focus
changed after it was approved`), the rest of the turn is dropped, and the loop re-plans
(below). If check A refuses the same verb at the same target a second time in a row (that
command has not run since; other input in between, like a click that brought the app
forward, does not reset it), asking the model a third time would not help: the run pauses
with `PauseReason.targetChanged(text)`, the text for the user, for example "The target app
is not in front. Click it, then Resume." (the runtime shows it as `PauseInfo.error`).
Hands then begins the command in one locked step that refuses it if the person acted
(`InputArbiter.beginCommand`), so nothing they do after the check slips through; what
remains uncovered is a change the app makes on its own in the few milliseconds between
the check and the first event posted.

### macOS consent and password prompts

The agent never answers a macOS consent or authentication prompt: privacy and Automation
consent ("... wants access to control ..."), password, administrator and keychain prompts,
Touch ID, Gatekeeper, Location Services, Wi-Fi and server sign-in. Such a prompt is almost
never the frontmost app, so the rule goes by who owns what the input would reach
(`ActionContext.pointerOwnerBundleIDs`: every on-screen window that holds the point, any
layer, and the element there; with no point, the windows under the pointer;
`keyboardOwnerBundleIDs`: the app of the focused element, or every app with a window on
screen when the focus cannot be read). `DefaultSafetyPolicy` blocks a click, drag (both
ends), scroll, held button, key, typed text or held key whose owner is one of
`systemPromptBundleIDs` (matched as app families, ignoring case), or keys while such a
process is in front, with `blocked: macOS is asking for a permission or a password here;
only the user answers it`. Moving the pointer and letting go are allowed. The loop checks
it before the command, and Hands' gate checks it again with its own lookup right before it
posts. Either refusal drops the rest of the turn and pauses the run with
`PauseReason.targetChanged("macOS is asking for a permission or a password. Answer it
yourself, then Resume.")`; the model is told why, and on Resume that the person answered
the prompt. A click elsewhere on the screen while a prompt is up runs as usual. While the
keyboard focus is in such a prompt the turn's focus line names it ("a macOS permission or
password prompt (only the user may answer it: ...)"); a prompt visible elsewhere is not
named in the turn text (the turn input carries no window list).

**B. A confirmation answered in the app** (`AnswerSource.userInterface`: the HUD).
- T is when the loop received the answer. Before judging it, Hands syncs with the event
  tap: it posts a tagged marker (a pointer move to where the pointer already is,
  `EventTag.marker`) and waits until the tap reports it; the tap delivers in order, so
  every earlier event has then been classified. If the marker is not seen within 200 ms
  (`tapSyncTimeout`), the person counts as having acted.
- The *answering gesture* is the newest press (button or key down) at or before T, no
  more than `answerGestureMs` (1 s) before it. It is fixed when the answer is judged and
  never reassigned. It, its up, its repeats and drags while its button is held are
  excused and start no quiet period. An answer with no such press (an Accessibility press
  on the button) is legitimate: nothing is excused.
- An answer whose press (or T, without one) came within `repeatedAnswerMs` (500 ms) of the
  previous answer given in the app is refused: `.tooSoon`, nothing changes, that press is
  excused, and the prompt stays up for a deliberate answer. This is the loop's own layer
  on top of the app's debounce (a double-click's second click).
- After the answer nothing new begins (the approved command, a held key pressed again, a
  new prompt) until `answerHoldMs` (400 ms) after T, and then until the person's quiet
  periods have passed. Pointer movement only delays, through the pointer quiet period
  (600 ms): a hand that drifts just after Allow does not pause the run. A new prompt never
  opens while that window is open, and the arbiter refuses to register one if the person
  acted in it (`beginPrompt` returns false): so the second click of a double-click lands
  in the first prompt's window and re-plans instead of approving the next prompt.
- Any other press or repeat stamped during the prompt, or anything that counts stamped
  after T before the next command begins, means nothing planned earlier may run: the
  approved command and the rest of the turn are dropped with receipts that say why
  (`failed: not run: the user clicked, typed or scrolled while the prompt was open or after
  answering`), held input is released, the loop waits for quiet (a stop ends that wait at
  once) and a settled screen, and a new turn starts from a fresh frame with a note (which
  names what was held and let go). No pause, no Resume click. The approval is not carried
  over: the model is not told it was given, and if it asks for the action again the person
  is asked again. A new pre-command window opens at the fresh frame, with nothing excused.
- A late event stamped before T that is not the gesture counts (the safe direction): in
  the window it re-plans; once the command has begun it is a takeover and pauses.
- The window closes, atomically with Hands starting to watch, when the next command
  begins. Then any real input is a takeover and pauses the run.
- Input that never goes quiet pauses the run after the give-up time (`maxQuietWait`,
  3 s), as before the first command of a run.

**C. Questions.** The asking turn ends at `ask`. Input before the answer never counts,
however the question was answered. After the answer the loop waits for the person's
quiet periods (after the hold, for an answer in the HUD) and for the screen to settle, so
the next turn's frame shows what their last action did. After an answer typed in the HUD
the window follows B (anything that counts after T re-plans); after a spoken or
programmatic answer Hands keeps watching and input pauses the run.

**D. A confirmation answered at a terminal** (`AnswerSource.terminal`, the CLI's
`--on-confirm ask`). What was typed or clicked up to the answer, and the ups and repeats
of keys still held then, are the answering act and are not counted; other input after it
pauses the run, as for voice. Check A then decides: a pointer command runs if the screen
near its target and the element under it are unchanged; a keyboard command runs only if
the app in front and the focused element are the recorded ones, which they usually are
not, because the terminal now has focus. The CLI does not bring the reviewed app back to
the front (a process at a terminal cannot reliably activate another app), so approve
keyboard actions from the app, not from a terminal.

**E. Voice and code** (`AnswerSource.voice`, `.programmatic`) answering a confirmation:
no input gave the answer, so mouse or keyboard input during the wait is a takeover: the
confirmed command does not run and the run pauses. Input after the answer pauses the run
too. (Voice never approves; it answers questions only.)

**Runs.** The window is closed when a run starts and when it ends, so nothing carries
over to the next run on the same loop.

**Double Escape** stops the run at any time: during the prompt, in the window, during a
quiet wait, while the run is paused.

## See before you type

Typing and key presses go to whatever has keyboard focus, not to the app the model has in
mind. So the loop holds at most one *expected focus* at a time, and a keyboard command runs
only where it is.

**The model is shown the focus.** Every turn's input carries one line (`TurnInput.focus`,
rendered `Keyboard focus: Claude, text area "Prompt"`): the app, role and title of the
element with keyboard focus when the turn's frame was taken (Second Hand's own window says
so; `unknown` when nothing could be read). The action prompt says, in a fixed place, that
typing goes where that line says; to type in a field, click it and type in the same turn;
that the model may keep going after `open-app`, a shortcut, Return or Tab when it knows
where the focus will be (the loop checks before each keyboard command and holds the rest
back); and if the line does not name the place meant and no command of its own moves the
focus there, not to type but to click the target first.

**A. One expected focus.** A keyboard command (`key`, `type`, and every streamed piece of a
`type`) runs only if the focus read immediately before each of its posts is the expected
focus. A `key` is posted chord by chord and a `type` in pieces (a run of characters, each
Tab, each Return), each checked by the loop before it goes to Hands, and again by Hands:
after its own context lookup and quiet wait, in its locked start, and right before each
20-character chunk of typed text (the loop arms the check with the expected reading,
`InterruptLatch.armFocusGuard`). So at most the chunk in flight can go out after the focus
moved. With no expected focus no keyboard command runs until the next frame. The expected
focus also carries a mark (`FocusMark`): `seen` (the turn's frame, or where the agent's own
click, Tab or Return put it), `afterShortcut` (rule 2) or `notSeen` (rule 3); a mark may hold
a command back although the focus is where it was read (rules 2 and 3 below). A refused
command is held back, not failed: its receipt reads `not run: <why>; <what to do>` (for the
model `#3 not run: ...`, never `failed`; `Receipt.isHeldBack`, `HeldBack`), the rest of the
turn is held back with the same words, the screen settles, and the next turn starts from a
fresh frame whose focus line names the new place, with one line that says what ran and
what to send again, for example "#1 ran; #2 and #3 were not run because open-app ended this
turn. Send them again if they still apply." The causes and their words:

| Cause | Receipt |
|---|---|
| `open-app` or a shortcut, when its mark holds the command back (rules 2 and 3); a key after which the focus left the app or the window (rules 1 and 2); a key of class 5 | `not run: open-app ended this turn; you now see the screen after it. Send this again if it still applies.` (`key escape`, `key cmd+n`, `the Return in your text`, `the Tab in your text`, a pointer command) |
| The focus moved on its own | `not run: the keyboard focus moved; you now see where it is. Send this again if it still applies.` |
| The focus did not arrive where the agent clicked (rule C) | `not run: the keyboard focus did not go where you clicked; you now see the screen after the click. Send this again if it still applies.` |
| Nothing usable had focus at the turn's frame | `not run: nothing that takes typing had keyboard focus; click the field first, then type, in the same turn.` |
| A command that ran in part (steps after the cause) | `not run in full: <why>; ... Send the rest again if it still applies.` |
| Hands saw the focus move between pieces of a `type` | `not run in full: the keyboard focus moved while typing; you now see where it is. Check what was typed, then send the rest again if it still applies.` |
| Written for a frame the model was never sent | `not run: frame N was never sent to you; frames come only with a new turn, and you now see the newest one. Send this again if it still applies.` |
| After a stale command, the rest of the turn | `not run: #4 was stale, so the rest of the turn did not run; you now see the newest screen. Send this again if it still applies.` |
| A click just outside the working app's window, on another app (and the rest of the turn) | `not run: that point is just outside Calculator's window, on Finder; aim inside the window, or use open-app to switch apps.` |
| `done` in the same reply as pointer input, without `verifyDone` (and the rest of the turn) | `not run: you have not seen the result of your clicks yet; look at the new picture and write done if it shows the task is complete, or correct it.` ("your mouse input" when a drag, scroll, move or held button ran) |

The next turn's line ends with "Send it again if it still applies." except for the last two
causes, where sending the same thing again would not help: there it ends with the receipt's
advice ("Aim inside the window, or use open-app to switch apps.").

Hands' own reason when it sees the focus move (`InputExecutor.focusMovedReason`, "Focus
moved, so I looked again.") stays as it is; the loop turns it into the words above.

**B. A focus reading** (`TargetIdentity`, from the runtime's Accessibility lookups): the
app (process id and bundle id), the window, the element (when there is one), the element's
role and frame. For an app with no Accessibility element data the reading is the frontmost
app and its front window from the window list, so the agent can type there, but only into
the window seen in the frame. A reading without an app or a window is unknown, and unknown
equals nothing, not even another unknown reading (`isUsableFocus`, `isSameFocus`). Two
readings are the same focus when they have the same app and the same window, and, when the
expected one names an element, the same element (`CFEqual`), or, because some apps rebuild
their elements, an element with the same parent element (`CFEqual`), the same role, a frame
within 2 points and an unchanged window title. Anything else is a different focus: a new
page's web area or the same field in another tab never passes. This may refuse in apps that
rebuild whole parts of their element tree; it is loosened only with evidence from live runs.
Second Hand's own UI is never the expected focus (focus there is waited out for up to
`ownFocusWaitMs`, 500 ms).

**C. How the expected focus is set.**
- At the start of a turn: the reading taken with the frame the model plans from (the one in
  its focus line); none if that reading is unknown.
- A click: right before it, the loop reads the element under the click point. The next
  keyboard command then waits, up to `clickFocusWaitMs` (500 ms) from the click, until the
  focused element is that element or an ancestor or descendant of it (where ancestry cannot
  be read: an element whose frame holds the click point), in the same app and window, and
  stays so for two reads in a row. When that command types, a focus that takes no typing does
  not end the wait: right after a click on a web page's text area the page, an ancestor of it,
  still has the focus, and the text area gets it 100 to 400 ms later. So it waits, up to
  `clickTypingFocusWaitMs` (800 ms) from the click, for a focus that takes typing and is the
  same for two reads; only then is a quick `type` refused for want of one, and a model's
  `type` begins only then (before, the first read that found the page counted as arrived, so a
  quick `type` was refused and a model's `type` lost its first letters to the late move). At
  the cap it is the newest arrived focus, judged as before. Then that is the expected focus;
  otherwise there is none. A click on something that takes no
  focus (a Dock icon) leaves none. Pointer commands may go on meanwhile; they have their own
  stale check.
- A drag: none. A scroll, a wait or a pointer move: unchanged.
- Return, Enter, Space (outside text) or Escape: read again at the next keyboard command
  (rule 1). A shortcut with Command: read again once it settled (rule 2). A successful
  `open-app`: the app's focus, read at the next keyboard command (rule 3).

**D. Keys fall into five classes.**
1. In place, the expected focus stays. Everywhere: characters (with or without Shift) and
   bare or Shift arrow keys. Only when the focused element takes text (a text field, text
   area, search field or combo box, or an element with a settable value and a selected-text
   range; `TargetIdentity.takesText`): Command or Option arrows, Delete, Forward Delete,
   Home, End, Page Up, Page Down, a bare Space, and the edit shortcuts Command-A, -C, -X, -V,
   -Z, -B, -I, -U and Command-Shift-Z. On any other focus those keys act (Command-Left goes
   back in a browser, Delete removes a selected item, Space presses a button): they run, and
   then those with Command are shortcuts (class 4, read again after `keyFocusWaitMs`), a
   bare Space is class 3, and the others end the keyboard part of the turn, as for class 5.
   The next post is still read and compared (A).
2. Tab and Shift-Tab: after the key the loop waits up to `keyFocusWaitMs` (150 ms) for the
   focus to settle; if the new focus is in the same app and window, it becomes the expected
   focus (a focus marked `afterShortcut` or `notSeen` becomes `afterShortcut`: no text has
   gone into the new element); otherwise there is none. A tab character in `type` is a Tab.
3. Return and its variants, a bare Escape, and a bare Space outside text: rule 1.
4. Any other shortcut with Command (Command-N, -L, -T, -F, -K, Command-Return and so on):
   rule 2.
5. Everything else: function keys, shortcuts with Control or Option but not Command, and the
   shortcuts the system or another app handles, or that send the working app away
   (`AgentLoop.endsKeyboard`): Command-Space and the other Command-Space panels, Command-Tab,
   Command-Escape (with Option: Force Quit), Command-Control-Q, Command-Shift-3 to -6,
   Command-Q, -H and -M (with Option or Shift too), and Command with a function key.
   Afterwards there is no expected focus: another process may take the focus long after the
   key, so the model types in the next turn, after it has seen where the focus went.

**Keeping the turn going (rules 1 to 4).** The *working app* is the app in front in the
frame the model saw, or the one a click of this turn put the focus in (C), or the one this
turn's latest successful `open-app` brought to the front. *Takes typing* is
`TargetIdentity.takesText`.

1. After Return, Enter, Space or Escape, the next keyboard command reads the focus again,
   `keyFocusWaitMs` (150 ms) after the key (no wait if it comes later). If it is in the same
   app and the same window (a sheet or dialog that appeared is another window), it becomes
   the expected focus, with the mark it had (after a shortcut: no text put in yet), and the
   turn goes on. Otherwise there is none, and that command is held back (`key return ended
   this turn`).
2. After a shortcut with Command (class 4), the next keyboard command reads the focus once
   it settled: it moved and two reads 30 ms apart agree, or `shortcutFocusWaitMs` (500 ms;
   `keyFocusWaitMs` for an edit shortcut outside text) passed since the key. When that
   command is `type` and the focus read takes no typing (a new window whose text area gets
   the focus a moment later), the loop keeps reading every 30 ms until an element that takes
   typing has the focus in the working app, or until `shortcutTypeWaitMs` (1000 ms) after
   the shortcut (not after an edit shortcut outside text), and goes on with the newest
   reading. If the same app is still in front with the focus, that focus becomes the
   expected one, even in a new window, tab or sheet, marked `afterShortcut`. Then a `type`
   runs only into an element that takes typing, and Return, Enter, Space or Escape only if a
   command of this turn after the shortcut put text into the focused element (typed text, a
   character key, or Command-V there) or the focused element is a text field or text area
   (`AXTextField`, `AXTextArea`, `AXSearchField`, `AXComboBox`). Otherwise the command is
   held back (`key cmd+t ended this turn`).
3. After a successful `open-app`, once the app is in front, the next keyboard command reads
   the app's focus (up to `shortcutFocusWaitMs` for it to arrive in the app with that bundle
   id and for the front-app reading to name that app too), marked `notSeen`, and that app
   (the focus's own) is the working app. The front-app reading is the Accessibility focused
   application (docs/hands.md, "The app in front"); the workspace's frontmost app, refreshed
   only when the main run loop turns, had named the old app: first the `type` after `key
   cmd+n` was held back, then, while waiting for it to agree, every command after `open-app`
   in the command-line tool. A click by coordinates that comes before the next keyboard
   command reads the opened app's focus the same way, so the near-miss guard judges it
   against the opened app, not the one in front before. While it is not seen, a shortcut
   runs; a `type` runs only into an element that takes typing; Return, Enter, Space and
   Escape are held back (`open-app ended this turn`). The mark clears when a shortcut of
   this turn ran (rule 2 then applies, also when the focus did not move: Command-L on an
   address bar that has focus already), when Tab moved the focus (rule 2's limits), or when
   a click put the focus somewhere (C). A failed `open-app` ends the keyboard part.
4. Always held back, as before: any keyboard command when the app in front is not the
   working app, when the focus is in Second Hand's own UI or a macOS consent or password
   prompt, after a click whose focus did not go where it clicked, after a drag, and every
   safety and confirm rule.

So these run in one turn: `open-app "Safari"`, `key cmd+l`, `type "example.com"`, `key
return`; a click on a field, `type`, `key return`, `wait-change`; `type` and `key return` on
web content that does not move the focus; `key cmd+n` and `type` into the new window's text
area; `open-app "TextEdit"`, `key cmd+n` and `type`, when the new window's text area gets the
focus within `shortcutTypeWaitMs` of the shortcut; `key cmd+a cmd+c cmd+t cmd+v return`;
`key tab`, `type`, `key tab`, `type`. And these are held back, with a receipt and a fresh
frame: `open-app` then `key return`; `open-app` then `type` into an element that takes no
typing; a `type` after a shortcut when no element that takes typing has the focus by
`shortcutTypeWaitMs` after it; anything after a Return that opened a sheet or dialog; `type`
after Command-Space; any keyboard command after another app came to the front. What the loop
cannot see: a window that takes the focus later than `shortcutFocusWaitMs` after its shortcut
while the old focus stays where it was. Then the loop reads the old focus; a `type` goes there
if it takes typing, unless the focus moves before it is posted (A).

**E. Return.** Return, keypad Enter (U+0003 in typed text) and every line terminator in
`type` (`\n`, `\r`, `\r\n`, U+000B, U+000C, U+0085, U+2028, U+2029) are Return. Other
control characters in `type` (below U+0020 except Tab, and U+007F) are never typed: the
command is held back (`not run: the text has a control character that Second Hand does
not type; send the text without it.`) and the turn dropped; with instant typing, the text streamed before the character
may already be typed. After a Return, rule 1 applies in every app: the rest of a multi-line
`type` (or later commands) goes on while the focus stays in the same app and window.
Shift-Return follows the same rule. (Before rule 1, typing went on after a Return only in a
known document editor's text area, `DefaultSafetyPolicy.documentEditors`; the loop no longer
reads that list.) A Return still needs a yes where the safety policy asks for one.

**Sending needs a yes.** The safety policy asks before a send (docs/brain.md, Safety).

**`done` waits for the picture after the last input.** Without `verifyDone` (off by default)
the loop makes no watcher call for `done`, and takes a `done` only when the model has seen a
picture taken after the last input that ran. A `done` in the same reply as any input that ran
(keys, typing, a click of any kind and count, a drag, a scroll, a move, a held or released
button, `open-app`), whatever that input's receipt, was written before the model could see what
that input did. Live, with `done` taken at once, 2 of 7 keyboard-only runs reported done with a
wrong result (one typed `58*37=` and pressed Return, which repeated the multiplication; one lost
its `type` line and still pressed Return), and 3 of 6 element-click runs did the same. Such a
`done` does not run (`not run: you have not seen the result of your actions yet; look at the
new picture and write done if it shows the task is complete, or correct it.`), nor does
anything after it in that reply; the turn ends as a normal turn, the screen settles, and the
next turn, with the picture after that input, may say `done` (taken at once if it runs no
input). The prompt says so: after a command that acts, end the reply and look at the new frame.

One exception: when the only input of the turn was `open-app` and the loop saw each app come
to the front (an `ok` receipt, "Opened X." or "X was already in front."), a `done` later in
the same reply is taken at once. The loop checked that result itself, so there is no second
turn just to say `done`, and that turn skips the settle after its input (the next request
waits for its own picture). An `open-app` that failed, or any other input in the turn (keys,
typing, a click, a scroll), keeps the rule above. The prompt says so too: "When opening the
app is the whole request, write `done` right after `open-app`, in the same reply: Second Hand
checks that the app came to the front."

`doneUnseen` (off; `secondhand run --done-unseen`, the settings file's hidden `doneUnseen`)
restores the earlier rule, for measurement: a `done` is taken at once unless input by
coordinates ran in its turn (keyboard input, `open-app` and clicks on listed elements that ran
with an `ok` receipt do not hold it; a click by coordinates, a drag, a scroll, a move, a held
button or a click on a listed element that Hands refused does, with the receipt words `clicks`
or `mouse input`). The actor's prompt then says `done` may follow keys and clicks on listed
elements in the same reply (`AgentPrompts.system(for:coordinateSpace:doneUnseen:)`, set through
`LiveConfiguration.doneUnseen`). It is faster by one model call, but a wrong result can be
reported as done.
With `verifyDone` (`--verify-done always` or `unseen`) a blind `done` is not a result: a
`done` in a turn where input ran was written before the model could see what that input did,
so it is always checked by the watcher from a fresh frame, whatever
`verifyDoneOnlyWhenUnseen` says, and never accepted unchecked: when the watcher gives no
verdict, it is dropped with a note and the next turn, with a fresh frame, may say `done`
again.

**A wrong NO is bounded** (with `verifyDone`). A NO is a note for the actor, `CheckWording.notConfirmed`: "A check
of the screen could not confirm that the task is done: <reason>. Input whose receipt was ok has
run: do not send it again unless the new frame shows its result is missing. If the task is
done, say done again." (after the last check: "If the task is done, say done: it ends the task
without another check."). After `maxDoneRejections` (2) NOs in a run, the next `done`, blind or
not, ends the run without a third check: done, not confirmed (`verified` false; the HUD's "Done,
not confirmed"; the CLI exits 0), with the watcher's last reason after the summary
(`CheckWording.doneNotConfirmed`). After `maxStuckVerdicts` (2) STUCK verdicts on a stall in a
run, the run ends as failed: "No progress: <the watcher's reason>." (the first STUCK is a note,
as before).

Cost, in actor turns, for a model that looks:

| Flow | Turns |
|---|---|
| A quick request ("open Slack", "press command k", "scroll down", "click send", "type hello", "copy"; "Quick requests") | 0 |
| `open-app` and `done` in one reply, when opening the app is the whole request | 1 |
| `open-app`, a shortcut, the text and Return (Safari: Command-L, an address) | 1 |
| Open an app with `open-app`, then type where its focus takes typing | 1 |
| Open an app whose focus takes no typing (Calculator), then type | 2 |
| `open-app`, the text and Return in one turn into Calculator, the model re-sending what was held back | 2 (a third only says `done`) |
| Spotlight, then the app, then type (panel focused 100 ms after cmd+space) | 4 (6 when the panel takes 1.5 s) |
| Click a field, type, Return, `wait-change` | 1 |
| Click a field, select all, type the replacement | 1 |
| A form filled with Tab | 1 |
| Three lines into a document (TextEdit) | 1 |
| Three lines into a browser text area | 1 |
| `open-app "TextEdit"`, Command-N, type (the new window's text area focused 600 ms after Command-N) | 1 |
| Clicks by coordinates that complete the task (Calculator's keys), `done` in the same reply | 2 (the second only says `done`) |
| Clicks by label that complete the task (`click "4"`, `click "="`), `done` in the same reply | 2 (1 with `doneUnseen`) |

Without `verifyDone`, every flow that ends the task with input takes one more turn (the `done`
after it), whatever the input: the counts above are the turns that act. With `verifyDone`, the flows with a `done` after input add one watcher check
instead.

## The element list in a turn

A fast vision model aims badly at small targets, and each miss costs a turn. So every actor
turn also tells the model which elements of the front window it can click by label, and the
loop finds such an element again at click time (`AgentSettings.elementList`, on by default; the
contract is `ElementSource` in Core, docs/hands.md "The element list").

**The read.** At the start of each actor turn the loop asks `AgentDependencies.elements` for a
snapshot (`elementListBudgetMs` 80 ms, `elementListMaxElements` 150) at the same moment the
picture is encoded; the two run side by side. The request waits for the snapshot at most the
budget plus one Accessibility call (`elementListCallMs`, 150 ms, the live source's messaging
timeout) from when the read started; a later one is dropped and the turn goes without a list.
The snapshot is rendered with the turn's own coordinate mapper (`ElementListText.render`) into
`TurnInput.elements`, and kept with the turn's frame: only the elements it listed (an element
whose center is off the picture has no line). The loop keeps the lists of the newest 4 frames
(`AgentLoop.keptLists`, as many as the live source can still find); a turn that sends no list
drops any list kept for its frame. Only the actor gets the list: the planner, watcher and safety
calls never do. Without an element source, with the setting off (`secondhand run
--no-elements`; the app has a hidden setting, on), when Accessibility is not granted, or when
the source gives no snapshot, the turn runs as before, with no list. With the setting off or
no source the loop does not even ask.

**The list's lines.** A line starts with its id only where the label cannot name the element:
an empty label, one longer than 40 characters, or one another listed element shares
(`ElementListText.idsShown`, by `ElementLabel.key`: trimmed, whitespace runs as one space, no
case, `…` as `...`). The header's example is the first line without an id: `Elements in
Calculator (click by label, e.g. click "All Clear"):`. `secondhand elements --list` prints
the same text (centers in screen points).

**A click on a listed element.** `click "Label"`, `click eN` and `click eN "Label"` (any
button, any count) bind to a frame like any command (the turn's own unless a `frame` line says
otherwise). Before the safety review and before anything is posted the loop takes the list kept
with that frame and picks the element (`ElementListText.pick`, docs/action-language.md,
"Element clicks"): a label names the one listed element with it; an id with a label, that
element when its label matches, else the one element with the label (the receipt then says
`ok: clicked "6" (e13, not e16)`); a bare id, only an element whose line showed its id. Those
picked by a label are label-checked (`labelClicks` in the timing log). Then it asks
`ElementSource.locate` where that element is now. When it is found, its center is mapped to the picture's coordinates with that
frame's mapper and the command becomes `click x,y` with the same button and count
(`Command.resolved(at:)`); from there it runs as a click by coordinates: the target lookup, the
safety policy (and the safety model, beside a confirmation), check A after a prompt, the audit
(which records the click that ran, `click 412,88`), the focus after the click. Two checks are
skipped: the pixel stale check, because `locate` has just shown the element is there and on
top, and the near-miss guard (below), for the same reason. The model's line (`click "4"`)
stays the command's source line.

**A miss.** When there is no list for that frame (none was sent, it is older than the newest 4,
or it came from a turn whose read was too late), the pick finds no one element, or `locate`
answers that the element is gone, disabled, covered or off screen, or its center now lies
outside the picture, nothing is posted. The command's receipt says why; a picked element is
named by its label when it was picked by one, else by its id (`ElementMiss.words`):

- `not run: no element is labelled "6"; you now see the newest screen. Pick it from the new list.`
- `not run: "Edit" is the label of e31, e35; click one by id from the new list.`
- `not run: e5 is not an id in the newest list; click by label.`
- `not run: e7 is not in the element list; you now see the newest screen. Pick it from the new list.`
- `not run: "4" is gone; you now see the newest screen. Pick it from the new list.`
- `not run: "Delete" is disabled; ...`, `not run: e7 is covered by something else; ...`, `not run: e7 is off screen; ...`

Like a stale click, the rest of the turn is held back (`not run: #3 did not find its element,
so the rest of the turn did not run; you now see the newest screen. Send this again if it still
applies.`, and one line in the next turn: `#1 ran; #4 was not run because #3 did not find its
element, ...`), and the next turn, with a new picture and a new list, starts without a settle
unless input ran. Its timing line ends `heldBack`.


## Settle after a turn

When a turn's input ran, the next picture waits for the screen to settle after the last input
(`AgentLoop.settleAfterTurn`). Only what happens after the last input was posted counts. Live,
six clicks on Calculator's keys about 90 ms apart, ending in "Equals", got a picture 35 to 53 ms
after the last click (`actionToSettle`), before its result showed; the model clicked "Equals"
again or wrote prose, and the task took 9 to 14 s instead of 4. The frame read before the last
click (`frameBeforeLastInput`, taken before the pointer's glide) was older than an earlier
click's change, so that change counted as "changed", and the quiet time was measured from it,
partly before the last click. Now:

- the picture is never taken sooner than `settleQuietMs` (120 ms) after the last input;
- it waits until the screen has been quiet for `settleQuietMs` from the last input or the
  last change after it, whichever is later;
- when nothing has changed since the frame before the last input, the app has until
  `turnChangeTimeoutMs` (300 ms) after the input to start changing; an input that changes
  nothing costs that;
- `turnSettleTimeoutMs` (800 ms) caps the whole wait.

The timing log's `lastInputToFrameMs` says how long after the last input the picture was
captured (numbers only).

## A line that does not parse

A line that looks like a command but does not parse (`ParseIssue.Kind.invalidArguments`, such
as `type hello` without quotes or `key bogus+`, or `lineTooLong`) stops the rest of the turn.
The model wrote the lines after it expecting it to run: live, a `type` line was lost, `key
return` ran alone and `done` ended the task; in a chat app that sends whatever is in the box.
The parser gives its issues in stream order (`ActionStreamParser.feedItems`), so the loop
sees the bad line between the commands before and after it, in streaming and classic mode
alike. On one, nothing more from that turn runs: later input and `open-app` get the receipt
`not run: line 2 of your reply was not understood, so the rest of the turn did not run; you
now see the newest screen. Send this again if it still applies.`, a `done` after it gets the
same receipt and is not taken, and the model's stream is cut off. What ran before the line
stands. A line whose keyword is not all lower case and does not parse (`Click "=" to see the
total.`, `Wait for the page to load.`) is prose, not a command line (`LineParser`): it never
stops a turn. The next turn carries the issue (`These lines were not understood and did not run:
line 2 (invalidArguments): ...`) and one line about what ran (`#1 ran; #2 was not run because
line 2 of your reply was not understood, ...`), after the usual settle. Prose (`notACommand`)
stays ignored and never stops a turn; a repaired line (`repaired`) runs. A bad line after a
`done` that was taken changes nothing. The loop sends `AgentUpdate.parseIssue` as it finds
one; the CLI trace prints it as `  < line 2 invalidArguments: type: expected quoted text`
(kind and message, never the line). The turn's timing line ends `heldBack`.

## A click just outside the working window

A click that misses the working app's window by a few points lands on whatever lies behind
it. When that is another app's window, that app comes to the front and covers the target, and
the rest of the run goes wrong. So before a click by coordinates (any button, any count:
`click x,y`, `x2`, `right`, `double-click`, `right-click`) is posted, the loop reads the element
under the point (the same lookup as rule C), and holds the click back when all of these hold:

- the element belongs to another app than the turn's working app (and not to Second Hand);
- that app is a regular app, one with a Dock icon (not the Dock, the menu bar, Control Centre
  or another system UI process): `AppFacts.isRegular`;
- the point lies outside the frame of the working app's focused window
  (`AppFacts.focusedWindowFrame`), by no more than `nearMissPoints` (40 points).

The receipt reads `not run: that point is just outside Calculator's window, on Finder; aim
inside the window, or use open-app to switch apps.`; the rest of the turn is held back with
the same words, the screen settles and the next turn starts from a fresh frame. A click
farther than 40 points from that window runs as before (a deliberate switch to another
visible window). If any of the facts cannot be read (no element identities, no app facts,
no focused window), the click runs as before. The facts come from
`TargetIdentifying.appFacts(pid:)`, whose default answers nil; in the app and the CLI the live
context (`LiveContext`, SecondHandRuntime) answers it from the system backend
(`AXBackend.app(pid:)`, docs/hands.md): the app's name and whether its activation policy is
regular, from the workspace's running app, and its focused window's frame, from Accessibility
(read only for a regular app). A click on a listed element is never held back here: `locate`
found its element at that point and on top, so a working app's popover or menu just over its window's
edge is clicked.

## Opening apps (`open-app`)

`open-app "Name"` starts the named app, or brings it to the front if it runs. It uses no
pointer and no keyboard; the loop runs it through `AppLauncher` (the runtime wires the
workspace: `AppOpener`).

- **The name.** An exact match, ignoring case, on an installed app's display name or bundle
  name, or an exact bundle id. Installed means in the standard application folders (the
  system's own apps and utilities, `/Applications` and its utilities, the person's own
  `~/Applications`, the system's core services, the system's app cryptex where Safari
  lives), or running, or known to LaunchServices by that bundle id. No near matches, no
  file paths, no URLs, no documents. Of several apps with the name, a running one comes
  first, then the folders' order; the note says which one was opened. No match: it does
  not run, receipt `failed: No app named X is installed.`, so the model can find another
  way.
- **Where it may start apps from.** A running app may be brought to the front wherever it
  lives (the person started it). One that does not run is started only from an Applications
  folder, and never while it was downloaded and not yet opened by the person (a quarantine
  attribute without the user-approved flag). When only such copies match: `failed: X is not
  in an Applications folder, so it was not opened.` or `failed: X was downloaded and has not
  been opened by the person yet, so it was not opened.`
- **Safety.** Protected apps (`blockedBundleIDs`, the person's own additions included) and
  Second Hand itself are refused like other protected targets: `blocked: <bundle id> is
  protected; Second Hand does not operate it`. Nothing else needs a confirmation; it is not
  a send and not a keyboard command. There is no stale check: nothing on the screen is its
  target.
- **The person's input.** It is a command like any other. It never runs while a prompt is
  open. In the window after an answer it waits out the hold and the quiet periods and then
  begins in the arbiter's locked step, so an action by the person re-plans. Otherwise Hands
  watches from before it starts: input before or during the wait is a takeover, the wait
  ends at once, and the run pauses (receipt `interrupted`).
- **Running it.** The app is opened through the workspace, then the loop waits until it is
  the frontmost app with a window on screen, up to `openAppWaitMs` (5 s). "Frontmost" is read
  live: the Accessibility focused application (the source of the focus readings), and the
  windows from the window list; never the workspace's cached frontmost app, which refreshes
  only when the main run loop turns. If the app is not in front `openAppActivateMs` (500 ms)
  after the workspace was asked (a running app behind another one: the request need not be
  honoured), the loop asks the launcher to bring it forward another way
  (`AppLauncher.activate`; live: the app's Accessibility frontmost attribute), again every
  500 ms until that is done once. An app already in front is not opened again and nothing
  is waited for. Receipts and notes: `ok` with the note
  "Opened Calculator." (or "Calculator was already in front."; with several matches, "Several
  apps are named X; this one is at <path> (it was running)." is added); `failed: Calculator
  did not come to the front.` at the limit; `failed: Calculator could not be opened.` when the
  workspace refuses at once.
- **Afterwards**, once it is in front (also when it already was), the next keyboard command
  reads the app's focus, marked not seen (rule 3 of "See before you type"): shortcuts run, a
  `type` only into an element that takes typing, Return, Enter, Space and Escape are held
  back. When it failed (or without element identities) there is no expected focus: the next
  keys and typing wait for the next turn's frame (after the usual settle), whose focus line
  names the app.

## Quick requests

Every model call costs 0.7 to 1.3 s before its first token, so requests that need no model
are run by the loop itself (`AgentSettings.quickRequests`, on; `secondhand run --no-quick`
and the settings file's hidden `quickRequests` turn it off). When the whole request, once
normalized, matches a small strict grammar (`QuickRequests`, version 2), the loop runs it as
one local step with no model call and finishes the request. Anything else goes to the model
exactly as before: the check runs before the planner and the first turn, and when it does not
match nothing has run and nothing is logged. The grammar reads only the words; a click's label
is looked up in the element list when the click is next, and an app by its name before the
step starts.

- **Normalizing.** Lower case, single spaces, no punctuation at either end, and none of the
  polite words at the start ("please", "can you", "could you", "would you", "hey", "ok",
  "okay", "now", "and", "then", "also") or at the end ("please", "for me", "now", "real
  quick"), as often as they repeat: "Could you please open Slack for me?" is "open slack".
- **Open an app.** `(open|launch|start|run|switch to|go to|bring up|pull up|show|show me|focus)
  [the] <name> [app|application]`, only when `<name>` (at most four words) is exactly one
  installed or running app by its display name, ignoring case: the lookup `open-app` uses
  (`AppLauncher.candidates(named:)`, which the runtime's observer does not report as a step),
  with "the" dropped first and kept second ("open the unarchiver"). The `open-app` that runs
  takes what this check found (`AppLauncher.reuse`, which the observer reports as the step
  line a lookup gives), so the app is looked up once; the live lookup keeps the installed apps
  for a minute (docs/hands.md, "Opening apps"). Every app the lookup finds counts: two
  different apps with the name, or one found by another of its names, send the request to
  the model; copies of one bundle id count once. "go to example.com", "open
  the message from Clay" and "open settings" (the app is System Settings) go to the model.
- **Press a key.** `(press|hit|tap) <chord>`, only when the whole rest is one chord: any
  modifiers ("command", "control", "option", "shift", "function", or written `cmd+k`,
  `command-l`), then exactly one key ("k", "1" or "one", "enter" or "return", "escape", "tab",
  "space", "delete", "forward delete", "up arrow" or "arrow up" and the other arrows, "page up",
  "page down", "home", "end", "f5", "plus", "comma"...), with "the" before it and "key" after
  it dropped, read by the action language's own key parser (`KeyNames.chord`). When the rest is
  not one chord, "press", "hit" and "tap" click by label (below): "press send" clicks, "press
  return" and "press 7" stay keys.
- **Named shortcuts.** These whole parts, exactly, each with an optional "that", "this" or "it"
  after it ("copy that"): "copy" (`cmd+c`), "paste" (`cmd+v`), "cut" (`cmd+x`), "undo"
  (`cmd+z`), "redo" (`cmd+shift+z`), "select all" (`cmd+a`), "save" (`cmd+s`), "new tab"
  (`cmd+t`), "close tab", "close window", "close this window" and "close the window"
  (`cmd+w`), "new window" (`cmd+n`), "zoom in" (`cmd+plus`), "zoom out" (`cmd+minus`),
  "minimize" or "minimise" (`cmd+m`), "full screen" (`ctrl+cmd+f`); and a bare key name,
  without "that": "enter", "return", "escape", "tab", "space", "delete", "backspace", as after
  "press". They run as `key` commands. "quit", "reload", "refresh", "find", "go back", "cancel"
  and "stop" are not among them ("cancel" and "stop" end a session), and "delete that" goes to
  the model.
- **Click by label.** `(click|tap|select|choose|press|hit) [on] [the] <label> [role word]`,
  with a role word of `button` or `icon` (buttons), `tab`, `link`, `menu` (menu buttons and
  pop-up buttons), `checkbox` or `check box`, `item` (menu items and rows), `menu item`, `field`
  (fields and search fields), `text field` or `search field`; a role word alone is the label
  ("click the menu"). The label is at most 40 characters and does not end in "the", "a", "an",
  "my", "your", "this", "that", "and" or "then". When the click is next, the loop reads the
  element list (as for a turn: `elementList`, the same budget and cap) and looks for the
  listed elements with that label (`QuickRequests.matches`): the element list's own comparison
  (`ElementLabel.key`: case, spaces, `…` as `...`), with a shortcut hint in round or square
  brackets at the end left out ("Bold (⌘B)", "Undo [Ctrl+Z]"; "Inbox (3)" keeps its count), a
  trailing ellipsis left out ("Save…" is "save"), and for a one-word label a number word as its
  digit ("seven" is "7", zero to twenty). With a role word only elements of those roles count.
  No partial or fuzzy match. A label the request ended with polite words ("click buy now",
  "click send please") is looked up with them first and, only when that finds nothing, again
  without them; a lookup that finds two hands over. Exactly one element must match, and it
  must be enabled (`QuickRequests.pick`); on a truncated list (`ElementSnapshot.truncated`:
  the walk stopped at its budget or the cap left elements out, so another element with that
  label may be missing) a quick click never runs and the model takes the request. It is
  clicked with the command a model would write, `click "Save…"` (`click e2 "Send"` when another listed element has the
  same label and the role word ruled it out), so the pick, the find at click time, the review
  and the click are those of a model's click by label.
- **Type.** `type <text>` (only "type": "write Clay a message" goes to the model): `type "<text>"` where the keyboard focus is, only when the
  focus is read to take typing (`TargetIdentity.takesText`; checked right before the text is
  posted, after a click in the chain too; without element identities it never runs). The text
  is the user's own words after the verb, as said, from the original request (capitals and
  inner punctuation kept, and polite words at its end too: "type hello for me" types "hello for
  me"), with a comma at its end dropped, one pair of surrounding quotes stripped, one full stop
  at its end dropped unless another sentence ends inside it ("Hi there. How are you." keeps
  it; an ellipsis stays) or the last word is an abbreviation with full stops inside it, letters
  in pieces of one or two ("e.g.", "5 p.m.", "i.e." keep theirs; "example.com." does not), and, when the request asks ("can you type hello?"), its question mark
  dropped. Not quick, so the model takes it, unless the text is in quotes: text that ends in a
  joiner, a preposition ("in", "into", "to", "on", "at", "for", "with", "from", "of", "by",
  "onto", "about") or "the", "a", "an", "my", "your", "this", "that"; text with a place
  anywhere in it ("in", "into", "to", "on", "at" or "inside", then "the", "my", "this", "that",
  "a" or "an": "type hello in the message box", "type hello in the message box and send it",
  "type my address into the form and submit"); text where a joiner ("and", "then", "and then")
  is followed by an instruction word (send, post, submit, reply, respond, forward, save, delete,
  remove, close, open, press, hit, tap, click, select, choose, search, find, go, enter, return,
  tab, copy, paste, cut, undo, redo, type, write, scroll, run, start, launch, switch, share,
  publish, attach, add) that did not split off as a whole quick part: "type cut and paste",
  "type hello then delete", "type ready and enter"; and text whose first word makes it read as
  an instruction ("the", "a", "an", "my", "your", "his", "her", "our", "their", "its", "this",
  "that", "these", "those", "some", "any", "it", "them", "him", "me", "us", "something",
  "anything", "everything", "what", "whatever", "and", "then", "in", "into", "out", "up",
  "down", "back", "to", "on": "type the date", "type a reply", "type it again").
- **Scroll.** `scroll (up|down|left|right)` with an optional amount, and `page up` / `page
  down`: `scroll`'s own default of 3 notches with no amount or "more", 1 for "a bit" or "a
  little", 12 for "a page" or "one page" (and `page up` / `page down`), 20 for "a lot". It
  scrolls at the center of the front app's focused window (`TargetIdentifying.appFacts`, read
  when the scroll is next): a `scroll dy,dx at x,y` like a model's, so the safety review sees
  what is under that point. Without element identities, while Second Hand's own window keeps
  the focus, or with no focused window, there is no sound target: the scroll does not run
  (`not run: Second Hand found no front window to scroll in`) and the model takes the request.
- **Chains.** Two to four parts joined by "and then", "then" or "and", each normalized, only
  when every part is itself a quick request ("open Slack and press command k", "open Slack and
  click the message field and type hello and press return"); the kinds mix. "open Slack and
  message Clay" goes to the model whole. A `type` part takes the rest of the request as its
  text, except that the words after the last joiner split off when they are a whole quick part
  on their own that starts with a verb (press, hit, tap, click, select, choose, type, an
  `open-app` verb, scroll), and again for the words before that joiner: "type salt and pepper"
  types "salt and pepper", "type hello and press return" types "hello" and then presses Return.
  A named shortcut or a key named alone never splits off, and then the instruction word after
  the joiner sends the request to the model (above): "type cut and paste", "type search and
  save", "type hello then delete" and "type ready and enter" are for the model to decide,
  never typed whole nor cut short. Quick typing is for plain dictation only. A joiner inside
  quotes never splits, and quoted text skips the place and instruction rules. Every
  other part ends at the next joiner, so a label with "and" in it ("Save and Close") sends the
  request to the model.
- **Running it.** The parts become the commands a model would write (`open-app "Slack"`, `key
  cmd+k`, `scroll 12 at 600,400`, `click "Send"`, `type "hello"`), bound to the newest frame,
  and go through `process` as a model's commands do: the same safety review and protected-app
  blocks, confirmations, focus checks (keys and typing read the focus first, as at the start of
  a model's turn, marked seen; after `open-app`, rule 3 holds), user input wins, receipts and
  audit lines. The review gets the request's own words, as for a model's commands
  (`requestCanApprove`, docs/brain.md "The request can approve"): no word of "press return"
  asks for a send, so a quick "press return" in a chat composer still asks, and "click send"
  on a Send button is approved by its words as a model's `click "Send"` for that request is. A
  quick request can never do what a model-written command could not. The parts run in order;
  one that does not work ends the chain. A click after a part that ran input (an `open-app`, a
  click, a key, typing) waits for the screen to settle as a model's next turn would
  (`settleAfterTurn`), then takes a new picture and reads its element list for it.
- **The result.** The request finishes with a short local summary ("Opened Slack.", "Pressed
  Command-K.", "Scrolled down a page.", "Clicked Send." with the element's label as listed,
  without a shortcut hint or an ellipsis, "Typed 5 characters." with a count and never the
  text, or the parts' summaries in order), as a taken `done` would: `RunOutcome.done`, or
  `requestFinished` in a session that stays open. `verified` is true when every part was
  `open-app` (the loop saw each app in front) and nil (not checked) when a part pressed a key,
  scrolled, clicked or typed.
- **Failures.** A safety block (the policy's, the safety model's, Hands' own) ends the request
  as failed with the block's reason (`paused(.error)`, as a failed request ends) and no model
  call. Anything else (the app did not come to the front, a key held back because the focus
  moved, a stale scroll, a declined confirmation, no window to scroll in, no element list or
  no one element with the label: `not run: Second Hand found no one element labelled "send"`,
  an element that is gone, disabled or covered at click time, no focus that takes typing: `not
  run: nothing that takes typing had keyboard focus; ...`) hands the request to the model as a
  normal turn: the same `User:` text, the step's receipts, and the note "Second Hand ran this
  request itself first, without asking you: #1 open-app "Slack". The receipts say how far it
  got. Look at the new picture and finish the request." after the usual settle. A takeover or
  a stop ends it as it ends a model's turn; talking over it goes to the model with the words,
  as after a turn.
- **Known edges.** A quick click reads the element list once more than a model's turn would
  have (the model's turn after a hand-over reads its own). A stable draft that is a quick click
  whose label finds no one element now gets its early model call ("Starting while the user
  talks"), and when the request starts and the quick path still cannot run it, that call's
  held reply is used. "click send" and "click the send button" both approve a click on Send
  (the named-control rule, docs/brain.md "The request can approve"). "write Clay a message"
  goes to the model; "type hello please" types "hello please". The instruction openers
  send some dictation to the model ("type this is a test"), and a place anywhere sends "type
  I'll see you at the station" to it; both are slower, not wrong.
- **A session that stays open** stays open after a quick request, and the next request, quick
  or not, works. Quick requests are in the roles' record of finished requests like any other
  (`Earlier request (finished): open Slack`), and since the actor never saw them, its next turn
  has the note "Before this request, Second Hand ran this request itself, without asking you,
  and it is finished: "open Slack": Opened Slack." (the newest five). Neither that note nor the
  record is ever request words for the safety policy: only the request that runs can approve
  what it asked for. A quick request needs no new picture before it runs (the next model turn
  still waits for one).
- **Spoken.** A spoken quick request ends after a shorter pause (350 ms instead of the user's
  "End-of-speech pause") when its words are finished and nothing about it is in doubt: every
  part starts with a verb and is an `open-app`, a `press|hit|tap <chord>` or a `scroll` (never
  a shortcut or a key named alone: "Delete... the second paragraph" must not press Delete; no
  `type` part, no click by label), and every app is exactly one installed app with no longer
  name that begins with it (`QuickSpeechShape`, `QuickRequests.parts`, docs/ears.md). While the user still speaks, its first app
  may open early ("Starting while the user talks").
- **Traces.** `AgentUpdate.quickRequest(turn:)` (`SessionEvent.quickRequest`) comes in place of
  `turnStarted` for the step, which counts as a turn of the request; the CLI prints `turn 1
  (quick request, no model call)` and the commands and receipts as usual. The step has its own
  timing line, with `local` 1 and `requestsSent` 0 (below).

## Starting while the user talks

A model call costs 0.7 to 1.3 s before its first token, and a spoken request used to start only
once the tracker judged the sentence finished. With "Start while I'm still talking" on (the
app's `VoiceSettings.planWhileTalking`, `VoiceOptions.planAhead`; on by default) the words of the
request still being spoken reach the session that will run it (`VoiceAction.earlyWords`,
`Session.hear(draft:stable:)`, `AgentLoop.hearDraft(_:stable:)`): every `VoiceEvent.draft`, and
each stable draft. That is before the first request of a warm session (for the first request
only with "Run when I stop talking" on: a request that waits for Run opens nothing), and while
a session that stays open waits for the next request; never in another state, and never for a
live audio session, which hears the speech itself. The speech still going on is never a
barge-in: the first request's session is not running yet, and a waiting session holds its idle
limit as before. Two things may start:

- **The app the request begins with opens.** When the words so far begin with a clause that is
  a complete quick `open-app` request ("open Slack", "switch to Safari", Quick requests above)
  and either a joiner ("and", "then", "and then") with at least one more word follows it, or the
  draft is stable (`EarlyStart.openClauseParts`), the loop opens that app at once, when the name
  is exactly one app (`QuickRequests.resolvePlan`). After a pause with no joiner it opens only
  when no installed app's name goes on from the spoken one: "open Safari" (pause) does not open
  Safari while "Safari Technology Preview" is installed (`EarlyStart.isNamePrefixOfLonger`, over
  `AppLauncher.installedAppNames()`, which the app's launcher reads from its installed-app
  cache, `LiveContext` and `ObservingLauncher`); when a launcher does not know the installed
  names (nil, the protocol's default), a pause with no joiner opens nothing. One open per utterance, whatever comes of
  it (in front, blocked, timed out, waiting for an OK): a later draft that names another app
  opens nothing. It runs as a model's `open-app` does (`process`, `runOpenApp`): the same lookup,
  safety review, protected-app and own-app blocks and audit line, in a step of its own that
  shows no receipt, never asks for an OK (one that would need it does not run early) and leaves
  no note; Hands stops watching when it ends (`earlyStepReason`). The user's own mouse or
  keyboard input during it ends it, as for any command (the interrupt monitor runs from the
  step on, also before the first request). Only `open-app`, only with `quickRequests`: a key, a
  scroll, a click or typing never runs on a partial sentence. The request waits for that step to
  end once it has started (the state is `thinking`), so a stop then stops the request and the
  open; anything that ends the words without a request (the end words, a double Escape, nothing
  said, `maxSpeechWaitMs`, the idle limit, a stop or Close) ends a running open where it is, and
  nothing more of that utterance runs. If the request still begins with that clause and the app
  is still in front, a quick chain runs only its other parts ("open Slack and press command k"
  presses the key, its focus read as after an `open-app` in the chain, rule 3; "open Slack" alone
  finishes with the step's summary), and a request for the model has the note "While the user
  was still speaking, Second Hand ran the start of this request itself, without asking you:
  Opened Slack. Do not open that app again. Look at the picture and do the rest of the request."
  (`EarlyStart.openedNote`). If the app is no longer in front, a chain opens it again and the
  model is told nothing. If the recognizer changed its mind and the request no longer begins
  with it, nothing is undone and nothing is said: the model sees the screen.
- **The first model turn goes out on a pause.** A stable draft that is not a quick request the
  loop could run now (`quickResolvesNow`: a quick request by its words whose apps are found, a
  first click that finds its one element by the quick path's own pick (`QuickRequests.pick`),
  the list read once, and a first `type` whose focus takes typing; a click or `type` after another part
  is counted as running) sends the request's first actor turn with the draft as its text: picture, element list,
  focus line and the notes that turn would carry (`.nextRequest`, the early `open-app`'s note,
  the quick requests the actor never saw), after the early `open-app` if one runs: then with a
  picture taken after that open ended and the screen settled (`settleAfterTurn`, not counted in
  the request's `settleMs`); otherwise, while a session waits, a picture taken then
  (`waitForPicture`). Its reply is read as it streams
  (`sendTurn`, `SentTurn`) but nothing of it is taken: no command runs, no `say`, question,
  confirmation or `done` shows, no receipt, audit line, thought or `turnStarted`, no state
  change. When the request starts (`takeEarlyStart`) and its words equal the draft's
  (`EarlyStart.normalized`: case and spaces, and only `. , ! ? ; :` and quotation marks outside a
  word; every other mark counts, so "by 50" is not "by 50%" and "to 5" is not "to -5"), that turn
  is the request's first: its held commands run at once and it goes on as a
  normal turn, numbered 1 when the request starts, its settle wait the request's. It is still
  checked when the turn begins: the same text, receipts and notes as the turn would send, and
  the same app and window in front (`TargetIdentifying`); otherwise it is taken back and the
  turn is sent as usual. Other words, newer words (a draft whose words differ), a quick request
  the loop can run after all (one it still cannot run keeps the held reply: `runQuickRequest`
  hands it to the model, so that reply is the request's first turn), a stop (`stop()`, `Session.discard()` when the bar closes mid-sentence), the end of
  the conversation (the end words, nothing said, `maxSpeechWaitMs`, the idle limit, a stop while
  waiting) take it back (`TurnRetracting.retractTurn`): it leaves nothing in the actor
  session's history and nothing in the record of requests, and every later request waits until
  it is taken back (`settleDroppedCalls`). Only when the actor session can take a turn back
  (`TurnRetracting.canRetract`), and only without a planner: a setup with a planner keeps the
  planner path ("Voice" below), because its plan belongs in the first turn, and a first turn
  sent before the plan would either go without it or be paid for twice; with `planFirst` (and
  planning on) the first turn waits for a plan anyway. The request's limits and timing count
  from its start, not from the early send; approval by the request's words reads the final
  utterance, never the draft (`requestWords`). The cost: a pause in the middle of a sentence
  can spend one extra model call, taken back when the words go on.

`TurnRetracting` (docs/model-setups.md) is the session's half: every HTTP session takes back
the turn of its newest `send`, open or finished, and restores its history exactly as it was
before that send; tokens already reported stay counted.

## Held input

The loop tracks what the agent holds (`hold` that ran, not yet released).

- Before any wait for the user (question or confirmation) it lets go of everything
  (`abortAll`, "waiting for the user"): the user acts in the HUD meanwhile, and a held key
  or button would change what their input does.
- After the answer (and its hold and quiet periods), held keys are pressed again (the same
  `hold` commands, through the gate and the quiet period), so an approved click after
  `hold shift` is still a shift-click, unless check A finds the focus changed since the
  prompt (then the loop re-plans). A held mouse button is not pressed again (letting it go
  may have dropped what it dragged): the pending command does not run (receipt `failed:
  not run: what you held was released while waiting for the user`), the turn ends, and the
  next turn has a note saying what was let go. The same note goes out if a key cannot be
  pressed again, and when a failed command made Hands let go of what was held.
- A re-plan's note names what was held when it started, including what was let go for
  the wait ("What you held (shift) was let go.").
- An error pause (provider error, stall, turn limit, `targetChanged`) always releases
  everything; the end of the task releases what is held. A takeover and a stop release it
  already.
- A stalled turn ends after `stopGraceMs` even if the model never ends it.

## A session that stays open

`AgentSettings.staysOpenAfterDone` (off by default) makes one run one conversation of one
or more requests. Off, every behaviour, every prompt byte and every timing line is as it was.

- **When `done` is taken** (every rule for taking it holds, "`done` waits for the picture
  after the last input" too), the loop reports the request once, in order
  (`AgentUpdate.requestFinished(summary:verified:)`, as `RunOutcome.done` would give them),
  does what the end of a run does to input (no prompt or window, `executor.abortAll(reason:
  "request done")`, which lets go of held input and disarms user input wins), and keeps the
  model sessions with their history, capture and Hands. It does not return from `run`: it
  moves to `waitingForUser(nextRequest)` and sends `.waitingForNextRequest`.
- **Waiting.** The user's mouse and keyboard do nothing to the session (no interrupt, no
  pause, no end); a double Escape ends it. Speech is not a barge-in: `userStartedSpeaking()`
  holds the idle limit until the utterance ends (at most `maxSpeechWaitMs`, as `takeSpeech`
  waits), and `userFinishedSpeaking(_:)` takes text as the next request, a stop command
  ("stop", "cancel") or the whole utterance "that's all", "that is all" or "all done" (any
  case, any punctuation; `AgentLoop.endsConversation`) as the end, and nothing as nothing said
  (the idle limit starts again). "Stop the video" is a request.
- **The next request.** Typed or programmatic text comes through `submitRequest(_:source:)`;
  given while a request runs (or before `run`), it waits, in order, and starts right after
  the `done` before it (spoken text during a run stays talk-over). The next request is the
  next turn's user text, with the note `TurnNote.nextRequest` ("Your earlier request is
  finished. The User line above is the user's next request."), no receipts from the finished
  request, and a picture captured after the request arrived, never the frame the actor saw
  last: a settle wait from the newest frame makes live capture take a still frame, and the
  first frame that qualifies is used, at most `turnSettleTimeoutMs` later. `.requestStarted(
  number:text:source:)` says so. (A quick request needs no picture; "Quick requests".)
  Per-request counters start again: the turn cap (turns count from 1 in each request),
  failed and stalled turns, turns without a command, the watcher's
  rejections and STUCK verdicts, and the planning before the first turn. User input wins is
  armed again by the request's first command, as in any run.
- **The end.** `endConversation()` while waiting, `stop()` while waiting, a double Escape,
  the end words, or the idle limit (`nextRequestIdleMs`, 120 s, from when the wait started;
  `restartIdleClock()` starts it again from zero, for the app while the pointer rests on the
  result or the command bar is open) make `run` return `.done` with the last request's
  summary and verdict, not `.stopped`. `endConversation()` while a request runs (or before
  `run`) takes no request after those already given: `run` returns after the last of them,
  with no wait (the CLI's `--then`). A request that pauses, fails or is stopped ends the run as
  it always did; a resumed run goes on with the conversation.
- **Resumed by voice.** `resume(note:userText:)` resumes a paused run with the user's words
  as the next turn's user text. The runtime calls it when the user speaks after taking over
  in a session that stays open (docs/ears.md).
- **What the roles read.** The watcher's, planner's and safety model's questions name the
  current request on their `Task:` (`The user's task:`) line, and before it the requests the
  session finished, newest five, one line each: `Earlier request (finished): open Notes`. Words
  the user added by talking over the agent, or by resuming by voice, are part of the current
  request there: `Task: open Notes` then `The user added: the blue one`. With one request
  and no talk-over the questions are byte for byte as before.
- **The timing log** numbers each turn's request (`request`, below). A spoken request's
  first line says how long after its last recognised words it started
  (`lastSpeechToRequestMs`), the end pause in force (`speechEndPauseMs`), the silence measured
  and the rule that ended it (`speechSilenceMs`, `speechEndedBy`); the utterance carries them
  (`Utterance.lastWordsAt`, `.endPauseMs`, `.silenceMs`, `.endedBy`, docs/ears.md).

## Voice (docs/ears.md)

- **Barge-in.** `userStartedSpeaking()` barges in only while thinking or acting (waiting for
  the next request it holds the idle limit instead, "A session that stays open"); a question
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
  No input is sent before the run starts. In a setup with a planner this is how a pause
  starts work early; without one, the first actor turn goes out instead ("Starting while the
  user talks").

Commands run strictly in `seq` order, one at a time. Parsing never waits for
execution: the parser buffers, the executor drains. Receipts accumulate and go
out with the next turn.

## Model roles in the loop

See docs/model-setups.md for the setups. Unset roles fall back to the actor.

| Role | Called when | On the critical path? | Latency cost |
|---|---|---|---|
| actor | Every turn: frames in, commands out. | Yes, always. | Full turn: first token (catalog estimate 0.5–1.5 s) plus streaming. Sets the grade. |
| planner | Before the first turn only with `planFirst` (off by default; a plan made ahead by voice is used if it is finished). After `failedTurnsBeforePlanning` (2) failed turns in a row (stale/failed receipts, no progress), and when the stall check says STUCK. | Yes, on those turns: the next turn waits for the plan. | One stronger-model call, ~1–3 s, then its plan goes into the actor's next turn as a note. |
| watcher | Two checks. When a turn ran `done` and `verifyDone` is on (off by default; then also always for a `done` after input in the same turn): "is the task complete?" (YES/NO) from a fresh frame. After `stallTurns` (3) turns in a row without a screen change: PROGRESSING, STUCK or BLOCKED. | Yes: the task ends, or the next turn starts, after the answer. | Short classifier call (~0.3–0.6 s, estimate). |
| safety | Input commands that the rule-based `SafetyPolicy` marks risky (send, delete, pay, post, settings): the person's prompt opens at once, and the call runs beside it. A send, delete or publish the user's own request asked for in plain words (`AgentSettings.requestCanApprove`, on; `SafetyVerdict.allowedByRequest`) raises no prompt and no call. A BLOCK before the answer closes the prompt and blocks; an ALLOW before it approves only with `safetyModelMayAutoApprove`; otherwise the person's answer decides. Nothing runs before one of them. | No: the prompt does not wait for it. | One classifier call (~0.3–0.6 s) beside the prompt; plain clicks and typing skip it. The prompt shows the local rule's reason (the model's own reason comes too late for it). |

Each role gets its own `ModelSession` with `SessionConfig.role` set. Every role call is
bounded by `roleTimeoutMs` (5 s).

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
recorded. Version 1 reports still decode, with `task` nil. Each turn's `turnTotal` sample
also has `requestsSent` (copies of the actor request sent, as in the timing log) and the
turn's element numbers, as in the timing log: `elementsMs`, `elementsCount`,
`elementsTruncated`, `elementClicks`, `labelClicks`, `pointClicks` (`TurnElementNumbers`; on no other
sample). `secondhand run
--latency-json` writes this report plus `usage`, `prompts` and `turns`. Frame → first command
(the readiness headline) is recorded directly as `frameToFirstCommand`; it equals
`captureToEncoded + encode→send + sendToFirstToken + firstTokenToFirstCommand`.

### The timing log

The app writes the same per-turn numbers for every run, so a slow run can be read
afterwards: `AgentSettings.timingLogDirectory`, which `AppSettings.agentSettings(for:)` sets
to `TimingLogLocation.defaultDirectory`, `Latency/` beside the audit log in this copy's own
Application Support folder (`~/Library/Application Support/SecondHand/Latency/`; it follows
the home folder the process was started with, so a walk with a scratch home writes there).
The CLI writes none (it has `--latency-json`). `TimingLog` appends one JSON line per turn, in
order and off the loop's path, to `latency-YYYY-MM-DD.jsonl` (the local day); the first line
a loop writes deletes the files whose day is more than 7 days back. A turn sent again (an
empty reply, a retryable error) has a line for each try.

| Key | Value |
|---|---|
| `run` | when the run started (Unix time, ms): the lines of one run share it |
| `at` | when the turn ended (Unix time, ms) |
| `turn`, `retries` | the turn's number (from 1 in each request); how often it was sent before |
| `request` | with `staysOpenAfterDone`: the number of the request the turn belongs to, from 1; absent without it |
| `settleMs` | the waits for the screen to settle before this request (after the last turn's input, an answer or a re-plan); absent if none |
| `lastInputToFrameMs` | from the last input the turn before posted to the capture of this turn's picture; negative when no frame came after that input (nothing new on screen); absent when no input ran since the last picture |
| `sendToFirstTokenMs`, `firstTokenToFirstCommandMs` | as the latency stages; absent when there was none |
| `turnTotalMs` | the turn's start → ready for the next one (its own settle included) |
| `commands` | commands in the reply (a streamed `type` once, `frame` not at all) |
| `end` | one word (`TurnEnd`): `continued`, `done`, `question`, `heldBack`, `stale`, `blocked`, `declined`, `replan`, `interrupted`, `stopped`, `stalled`, `failed`, `paused`, `empty`, `noCommand` |
| `pictureLongSide` | the long side of the picture sent, in pixels |
| `requestsSent` | copies of the actor request sent for the turn, 1 to 3 (`TokenUsage.requestsSent`, docs/brain.md "Hedged requests"); absent when the model's turn did not end |
| `elementsMs` | the element list's read, from its start to the snapshot (or, too late, to when the request stopped waiting); absent when the turn asked for no list (setting off, no element source) |
| `elementsCount` | elements in the list sent with the picture; 0 when the read gave none, came too late, or none lay on the picture; absent when no list was asked for |
| `elementsTruncated` | the read stopped at its budget or cap (`true`/`false`); absent when no snapshot came |
| `elementsSeen`, `elementsDropped` | elements the read found that the list could show, before the cut, and of them those the cut left out (the element cap, rows over the row cap; `ElementSnapshot.seen`, `.dropped`, docs/hands.md "When the list is cut"); counted before the picture filter, so `elementsSeen` minus `elementsDropped` can exceed `elementsCount`; absent when no snapshot came; in the timing log only, not in `--latency-json` |
| `elementClicks`, `pointClicks` | clicks that ran with an `ok` receipt: on listed elements (found and clicked), and by coordinates or where the pointer is |
| `labelClicks` | of `elementClicks`, those whose element was picked by its label (`click "4"`, `click e2 "4"`); never the label itself |
| `local` | 1 on the line of a quick request's local step: the loop ran the request itself, `requestsSent` is 0, and there is no picture sent and no element list sent (a quick click reads one, and its numbers are not on the line); absent on a model's turn |
| `lastSpeechToRequestMs` | on the first line of a spoken request: from the arrival of its last recognised words to the start of the request (a next request: when the loop takes it; the first: when the session was asked to run it, through `VoiceHooks.commitSpoken` and `Session.run(task:spoken:)`, before its components are built); absent for a typed request |
| `speechEndPauseMs` | with it: the pause that ended the utterance, as the tracker had it then (`Utterance.endPauseMs`: the user's "End-of-speech pause" adjusted for the words, `UtteranceTracker.Settings.endPause(for:)`: 350 ms for words that look finished, the setting when it cannot tell, the setting plus 700 ms for words that clearly go on) |
| `speechSilenceMs`, `speechEndedBy` | with it: the silence measured when the utterance ended (`Utterance.silenceMs`: in the raw audio for the audio pause, on the recognizer's clock otherwise), and the rule that ended it (`Utterance.endedBy`, `UtteranceEndRule.rawValue`: 1 the pause in the audio, 2 the recognizer's pause, 3 the backstop, 4 listening stopped); absent when the source does not say |
| `earlyRequest`, `earlyRequestMs` | on the first line of a request: 1, and how many ms before the request started (the end of the utterance) its first model turn went out, when that turn was sent while the user was still speaking and used ("Starting while the user talks"); absent otherwise |
| `earlyCallsCancelled` | on the first line of a request: the model calls started early for it and taken back (newer words, other final words, another app in front); absent when none was |
| `appOpenedEarly` | 1 on the first line of a request whose first app was opened while the user was still speaking, and that still begins with it; absent otherwise |

Numbers, booleans and those words only: never the task, a command, a receipt, an element's
label, an app's name or any text from a model.

### Replies without a command

Some servers return a reply with an empty text and everything in a reasoning field; the
loop never reads commands from reasoning. An empty reply (no text, whatever the reasoning)
is a passing server fault: the same turn, with the same receipts and notes and the newest
frame, is sent again at once, at most `emptyReplyRetries` (2) more times, with the same turn
number. A reply with text but no command line is the model's answer: its next turn gets the
note `ReplyWording.noCommandNote` ("Your last reply had no command, so nothing ran. Start
your reply with a command."), unless the note about lines it did not understand is there.
After `noCommandTurnsLimit` (3) turns in a row without a command (an empty reply that was not
sent again counts as one), the run ends as failed with `ReplyWording.noCommandFailure`
("The model answered 3 times without a command. Try again, or choose another setup in
Settings."). Each case is an `AgentUpdate.noCommand`, which the CLI prints under `turn N`.

### Stale twice in a row

The stale check compares the frame a command was written for with what came after, near
the target (`FrameSource.hasChanged`). The frame source keeps a ring of recent frames; the
live app and the CLI keep 30 s of them at the stream's full rate
(`LiveConfiguration.defaultCapture`, 1800 frames, a luma thumbnail each). A smaller ring lost
the frame while the model thought (live: 55 frames a second, so 90 frames lasted 1.6 s), and
without it the check can only say whether anything changed anywhere on the screen.

A blinking caret alone never counts as a change. Something that really changes next to the
target (a spinner, a progress bar, a video) makes a command stale every time. So when the
same command (the same verb within the stale radius) is stale a second time in a row, with
no input run in between, the loop reads the element under the point: if it is the element
that was under it the first time (the same element, window and app), the command runs; if
it is another one, or cannot be read, the run pauses with `PauseReason.targetChanged`
("What the agent was about to act on has changed. Check the screen, then Resume.") instead
of asking the model a third time. A stale command on another target is not a repeat, and
without element identities (tests, the script runner) every drop re-plans as before.

## Defaults (`AgentSettings`)

`wait-change` timeout 3000 ms, settle quiet period 120 ms, max `wait` 10 s, stale
radius 48 pt, JPEG quality 0.7, longest wait for a barged-in utterance to end
(`maxSpeechWaitMs`) 30 s. A `done` ends the run (`staysOpenAfterDone` false; `secondhand run
--then` turns it on); with it on, the wait for the next request lasts `nextRequestIdleMs`
(120 s). No planner call before the first turn (`planFirst` false;
`secondhand run --plan-first` turns it on; the app's "Plan before acting" is off by default).
`done` is taken with no watcher call (`verifyDone` false; `--verify-done never`), once the model
has seen a picture after the last input that ran: one in the same reply as input waits for the
next turn's picture (`doneUnseen` false; `--done-unseen` takes it at once after keys and clicks
on listed elements; a `done` after `open-app` alone that came to the front is taken at once).
A request that is only opening an app, pressing a key or a named shortcut, scrolling, clicking
an element by its label or typing runs with no model call (`quickRequests` true; `--no-quick`
off; "Quick requests"). The request's own words may approve
a send, a delete or a publish it asked for (`requestCanApprove` true; `--ask-always` off).
Every actor turn carries the element list (`elementList` true; `--no-elements` off), read
within `elementListBudgetMs` (80 ms) and `elementListMaxElements` (150), and waited for at
most `elementListCallMs` (150 ms) longer.
`--verify-done always` checks every `done` with the watcher, and a `done` written in the same
turn as input always (see "See before you type"); `verifyDoneOnlyWhenUnseen` (off;
`--verify-done unseen`) then skips the check when the turn that wrote `done` ran no input,
the screen has not changed since the frame the actor saw, and the watcher has not rejected a
`done` since the last input (a NO is never overridden by repeating `done`). After a turn's
input the loop takes the next frame only after the screen settles after the last input (see
"Settle after a turn"): never sooner than `settleQuietMs` (120 ms) after it, quiet for 120 ms
from the last input or the last change after it, up to `turnChangeTimeoutMs` (300 ms) after the
last input for a screen that has not changed, and `turnSettleTimeoutMs` (800 ms) in all. After an answer in the app the next command, prompt or re-pressed key
waits `answerHoldMs` (400 ms) from the answer; the last-moment check of a keyboard command
waits up to `ownFocusWaitMs` (500 ms) for focus to leave Second Hand's own UI. After a click
the next keyboard command waits up to `clickFocusWaitMs` (500 ms) for the focus to arrive and
hold for two reads, and up to `clickTypingFocusWaitMs` (800 ms) when it types, for a focus that
takes typing;
after Tab the loop reads the focus again within `keyFocusWaitMs` (150 ms), and after Return,
Enter, Space or Escape the next keyboard command reads it `keyFocusWaitMs` after the key.
After a shortcut with Command, and after `open-app`, the next keyboard command waits up to
`shortcutFocusWaitMs` (500 ms) for the focus to settle or arrive; after such a shortcut a
`type` waits up to `shortcutTypeWaitMs` (1000 ms) from the shortcut for an element that takes
typing. A click by coordinates within `nearMissPoints` (40 points) outside the working app's
focused window, on another regular app, is held back. `open-app` waits up to `openAppWaitMs` (5 s) for the app to be in
front with a window, and brings it forward through Accessibility after `openAppActivateMs`
(500 ms). An answer by pointer, keyboard or terminal sooner than
`promptMinVisibleMs` (500 ms) after its prompt appeared is refused. A watcher, safety or
planner call gets `roleTimeoutMs` (5 s). An actor turn
whose stream sends nothing for 8 s after the request goes out (`firstByteTimeoutMs`;
120 s, `localFirstByteTimeoutMs`, for a loopback server), or goes quiet for 30 s once it
has started (`streamIdleTimeoutMs`), is cancelled; the provider's backoff is not counted;
0 turns a limit off. A request that got nothing back is resent at once the first time; one
the provider answered with an error waits 500 ms (then 1 s) and at least its `retry-after`.
An empty reply is sent again at once.
