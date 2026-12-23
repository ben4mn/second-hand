# App, runtime and CLI

Phase 4b. Code: `Sources/SecondHandRuntime` (the coordinator library),
`Sources/SecondHandCLI` (`secondhand`), `App/SecondHand` (the menu bar app).

```
            App (menu bar, command bar, HUD, settings)        secondhand CLI
                              \                                 /
                               ▼                               ▼
                  SecondHandRuntime: Session ◄── SessionEnvironment
                    │ readiness gate                 │
                    │ events (SessionEvent)          ├─ LiveEnvironment: CaptureFrameSource,
                    │ pause / resume / stop          │  InputExecutor.live (+ ExecutionGate),
                    │ confirm / answer               │  ScreenOverlay, AXContextProvider,
                    │ teardown                       │  ProviderSessionFactory, AuditLog
                    ▼                                └─ tests: fakes (SecondHandTesting)
                 AgentLoop (SecondHandAgent)
```

## Runtime (`SecondHandRuntime`)

`Session` runs one task end to end. Everything it touches comes from a
`SessionEnvironment`, so tests drive it with `FakeFrameSource`,
`ScriptedModelSession`, `RecordingExecutor` and friends.

1. **Readiness gate.** Grades the setup (`AgentReadiness.evaluate`, with the
   user's measured check if there is one). Grade F without "Run anyway" ends the
   run as `.blockedByReadiness` before any component is built: nothing captures the
   screen, nothing posts input. Grade C starts with a warning.
2. **Components.** `environment.makeComponents(for: setup)`. The live environment
   checks keys first (before input or capture exist), then builds the real parts.
3. **Model sessions.** Starts actor, watcher and safety sessions (the planner only
   when the setup names one) with their role prompts.
4. **Capture.** Starts the stream and waits for the first frame (5 s; then fails
   with a Screen Recording hint).
5. **Loop.** Wraps the executor (`ObservingExecutor`: reports each command before it
   runs, and can inject a pause into the same interrupt stream the user's real input
   uses) and the overlay, builds `AgentLoop`, forwards its state changes and updates.
6. **Pause.** When the loop pauses (user took over, `pause()`, or an error), the
   app's policy (`.waitForUser`) emits `.paused` and waits for `resume(note:)` or
   `stop()`; components stay up. The CLI's policy (`.end`) ends the run: a takeover
   is `.stopped`, an error `.failed`.
7. **Warm-up (voice).** `warmUp()` runs steps 1 to 5 without a task, so a plan can
   start while the user is still talking; `run(task:)` then uses those components, and
   `discard()` tears an unused one down (outcome `.stopped`, no latency report).
8. **Teardown, always.** Abort input, release everything (`releaseAll` +
   `shutdown`), clear the overlay, stop capture, close every model session, close
   the audit log. Each step runs even if an earlier one throws; problems are
   reported in `.teardown(issues:)`.

`SessionEvent`s arrive in order on `Session.events`: `.readiness` first,
`.teardown` second to last, `.finished` last (then the stream ends). A command's
`.command` event always precedes its `.receipt`.

`SessionOutcome`: `done`, `failed`, `timedOut`, `stopped`, `blockedByReadiness`,
mapped to exit codes 0, 1, 2, 3, 4.

Voice (docs/ears.md): `VoiceController` owns the `VoiceSource` and routes each event
with `VoiceRouting` (pure): an utterance starts a task when none runs, speech barges in
while the agent thinks or acts, an utterance answers a question, "stop" stops, the words of
a request still being spoken go to the session that will run it ("Start while I'm still
talking": an early `open-app`, an early first model turn, or a plan ahead with a planner;
docs/agent-loop.md), and raw audio goes to a live actor session. The voice source's tracker
ends a finished quick request after a short pause (`QuickSpeechShape`, docs/ears.md).
`Session` is its `VoiceTarget`; voice state reaches the HUD as `SessionEvent.voice`. A
spoken answer goes to the question that was pending when the user began to speak, by its
id (`pendingQuestionID()`, then `answer(id:text:source: .voice)`), never to a
confirmation.

Also in the runtime:

- `RuntimeCatalog`: the bundled catalog plus a turn-based **Gemini** preset
  (`gemini-4-hydrogen`). The catalog's Gemini Live preset needs a live session that
  does not exist yet, so the picker shows it as "Coming later". The catalog's
  Local (Ollama) presets talk to `http://localhost:11434/v1` by default (no key).
- `SetupChecker` + `SyntheticProbeSource`: the readiness check. It draws 10
  offscreen screens (a window with six labeled buttons each), asks the actor to
  click one named button per screen through `ReadinessCheckRunner`, and grades the
  setup from the measured first-token and frame-to-command times and the hit rate.
  It never touches the real screen.
- `AppSettings` (+ `UserDefaultsSettingsStore`): preset, per-role overrides,
  compatible-server URL, hotkey, cursor speed, blocked apps, audit location,
  overlay on/off, measured checks, voice (`VoiceSettings`: listen when the bar opens,
  run when I stop talking, end-of-speech pause, start while I'm still talking), plan before acting
  (`planFirst`), key commands per server, and two hidden settings with no UI, both on:
  `elementList` (each actor turn carries the element list and the model may click listed
  elements by label; `AgentSettings.elementList`) and `askAppsForAccessibility` (the element
  list may ask a Chromium-based app once per run to build its web tree; `LiveConfiguration`,
  docs/hands.md), and one more, off: `doneUnseen` (a `done` is taken at once after keys and
  clicks on listed elements; `AgentSettings.doneUnseen` and `LiveConfiguration.doneUnseen`;
  faster by one model call, but a wrong result can be reported as done), and `quickRequests`,
  on (a request that is only opening an app, pressing a key or scrolling runs with no model
  call; `AgentSettings.quickRequests`, docs/agent-loop.md "Quick requests"). "Keep the session
  open after a task" (`keepsSessionOpen`, on) sets both `AgentSettings.staysOpenAfterDone` and
  `LiveConfiguration.staysOpenAfterDone`, and its silence limit (`silenceLimitSeconds`, 30,
  60, 120 or 300, default 120) sets `AgentSettings.nextRequestIdleMs` to the limit plus 10 s
  (`NextRequestClock.loopIdleMs`): the app's own clock ends the wait, and the loop's limit is
  a backstop after it. "Skip the OK when I asked for it" (`requestCanApprove`, on) sets both
  `AgentSettings.requestCanApprove` and `LiveConfiguration.requestCanApprove` (docs/brain.md,
  "The request can approve"). Missing or bad fields decode as their defaults. API keys are
  never in settings: Keychain only.
- `LiveEnvironment` gives each live run its own `AXElementSource`
  (`SessionComponents.elements`), which the session hands the loop
  (`AgentDependencies.elements`), and the live context (`LiveContext`) answers the near-miss
  check's `appFacts(pid:)` from the workspace and Accessibility (docs/agent-loop.md, "A click
  just outside the working window").
- View logic for the app, tested with `swift test`: `ReadinessBanner` (none / yellow
  C / red F with "Run anyway"; a dash for a setup not tested yet), `SetupPicker`,
  `CommandBarLogic`, `HUDState` (folds session events into what the pill shows),
  `RunResult` and `ProviderProblem` (results and provider failures in plain words),
  `ConfirmationGate`, `PermissionFlow`, `RecentRuns`, `VoiceCaption` (the orb and the live
  caption), `HotkeySpec`, and for a session that stays open after a task `NextRequestClock`
  (when the wait for the next request ends), `RunRecorder` (each request into recent runs
  once) and `MicrophoneRule`.
- Keys: `EnvironmentKeyResolver` (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`,
  `GEMINI_API_KEY`, `SH_OPENAI_COMPAT_API_KEY`) chained before the Keychain. The
  OpenAI-compatible key belongs to one server (`ServerBinding`: scheme, host and port) and
  is read only for the server in use (`ServerBoundKeys`), never over plain http elsewhere
  than this Mac. What a server needs comes from one rule with three kinds (`ServerKind`:
  this Mac, local network, elsewhere). See docs/model-setups.md, "Gateways with short-lived
  keys".

## App

The app's view logic lives in the runtime (`Presentation.swift`, `PermissionFlow.swift`,
`RecentRuns.swift`, `PlainErrors.swift`, tested with `swift test`); the views in
`App/SecondHand` only draw it.

### Menu bar

`hand.point.up.left`, filled while a task runs, and while a session that stays open after a
task listens for the next request. While running: the HUD's headline and Stop. While the
session waits for the next request: "Listening" (the microphone on) or the result's
headline, and Stop, which ends the session; New Task and Recent stay on and go on with it.
Otherwise: a status line ("Ready · Anthropic Fast", "3 permissions needed…",
"Restart to finish…"; the permission lines open the Permissions window). Then where the screen goes ("Screen is
sent to Anthropic while a task runs", "Screen stays on this Mac"), a line when the
shortcut did not register, New Task (with its shortcut), a Recent submenu, Settings,
Permissions, Welcome Guide, Show Audit Log and Quit.

### Command bar

The global shortcut (default ⌥Space; a Carbon hot key, no extra permission) opens a
non-activating panel, so the app you were in stays frontmost. It holds "What should I
do?" (grows to four lines, then scrolls), the microphone button, Run, and below them the
setup chip with its grade (click it to switch setup), one hint line ("Change setup" beside
it for a weak setup), "Run anyway" for a grade F setup, "Not tested yet." with "Check this
setup" for a setup that is not tested yet, and the Settings gear.

- **Microphone** (⌘L while the bar is open): a small orb follows the level, the live
  transcript fills the field with the volatile tail dimmer, and the task runs when you
  stop talking ("Run when I stop talking", on by default) or waits for Run. Closing the
  bar turns the microphone off and drops what you were saying; voice starts a task only
  while the bar is open. When voice cannot run (macOS 15, a language the on-device model
  lacks, the microphone denied) the button looks dimmed and a click says why under the
  field.
- **Recent runs** show under an empty field: the five newest distinct tasks of this app
  session with their outcome, how long they took and when ("6 s · just now"; the tooltip
  says "Took 6 seconds" and shows the whole task). A click puts the task back in the
  field; Up and Down step through earlier tasks like a shell history. Recent runs are
  kept in memory only (at most 20): task text never goes to disk.
- **After a task**, while the session waits for the next request ("Keep the session open
  after a task"), the bar asks "What's next?" and Run gives it to the same session
  (`Session.submitRequest`, source `.userInterface`), with what the agent already knows.
  Opening the bar, from the menu or the shortcut, does not end the session or turn the
  microphone off, and holds its clock while it is open; with "Listen when the command bar
  opens" on, the microphone turns on, and what you say there is the next request when you
  stop talking. A request typed just as the session ended starts as a new task once it has
  ended. While a request runs, the bar is as before.
- **Before Run** the bar checks the permissions a run needs (Screen Recording,
  Accessibility, Input Monitoring). Missing ones show "Turn on 3 permissions first." (or
  "1 permission") with "Open Permissions"; one that is on in System Settings but needs a
  restart shows "Restart Second Hand to finish." with "Restart". Run is disabled
  while a key is missing or the grade is F without "Run anyway".

### HUD

A pill under the menu bar of the captured display, from the moment Run is pressed: the
task at once, the elapsed time, the microphone toggle, Pause and Stop. Its headline and
the line under it, in plain words:

| Headline | Line under it |
|---|---|
| Getting ready | the task |
| Thinking / Working | what it is doing: "Clicking", "Typing", "Scrolling", "Waiting for the screen", ...; while the session waits: "Planning", "Checking the result", "Trying another way" (`SessionActivity`), also after a step failed and the run goes on (Thinking, with the failure on the line under it, such as "No app named Notez is installed."); while a failed or silent turn is sent again: "The model is slow. Trying again."; after you used the Mac during or just after a prompt: "You used the Mac, so I looked again." |
| Listening | the task (voice: you are talking over the agent) |
| Needs your OK | the task, with the reason and Deny / Allow, and under them "Deny skips this action, and the agent goes on without it. Stop ends the task." (`ConfirmCopy`: on Deny the action and the rest of its turn do not run, the model is told, and the run goes on) |
| Has a question | the task, with the question and an answer field |
| Paused, you took over / Paused / Paused on an error | the task, with Resume (an error in plain words; another app in front: "Finder is not in front. Click it, then Resume.", the app the newest command reached, or "The app the agent was working in is no longer in front. Click its window, then Resume." when its name is not known) |

The agent's latest `say` line shows under the headline (up to three lines) while the run
is active. With voice on, the listening orb and the live caption show too.

**Prompts.** Confirmations and questions are inline, never modal. Each prompt has an id
(`SessionEvent.promptRequest`), and the pill answers with the id it drew the prompt
with (`Session.confirm(id:approved:source:)`, `answer(id:text:source:)`, source
`.userInterface`): a button of an old prompt can never answer a newer one, and a question
starts with an empty field. Allow works half a second after a confirmation appears and
not again after an answer until the next prompt (`ConfirmationGate`); Deny is never
delayed. An event the agent posted (it carries the agent's tag) never answers a prompt.
Voice answers questions only, never confirmations, and only the question that was on
screen when you began to speak (source `.voice`). The pill takes keyboard focus only for
the answer field, which needs typing (a click on a button answers without it), and gives
it up after the answer, so the agent's typing never lands in it. A prompt is answerable
only with the id of its own request: a new prompt with the same words as the one just
answered waits for its own, and its field starts empty.

**Your input around a prompt** (docs/agent-loop.md, "Answers and the user's input"). The
one click or key press that gives the answer in the pill is excused: after Allow with a
still pointer the approved action runs at once, and moving the pointer only delays it
until you are still. Any other click, key press or scroll while the prompt is open or
after the answer (the second click of a double-click on Allow counts) makes the agent drop
what it planned, look at the screen again and plan again, and the pill says "You used the
Mac, so I looked again." It does not pause the run, and an action it still needs is asked
again. Right before an approved action runs, the agent checks that the screen and the
focus are as it reviewed them; if not, it looks again and the pill says "The screen
changed, so I looked again." Once the next action starts, your input is a takeover, as
everywhere else. Double Escape stops at any time. After any answer the pill keeps taking
the mouse for half a second, so a second click lands on the pill, not on the app under it.

**The pill and the mouse.** While the agent may act, the pill lets clicks through to what
is under it, and takes the mouse only while your own pointer is over it
(`PillMouseGate`); with a prompt, a pause or a result it always takes the mouse.

**Results stay readable.** A finished run shows its headline ("Done", "Done, not
checked" when the watcher gave no verdict (a neutral symbol and "The agent says it finished.
The check of the result did not run."), "Failed", "Timed out", "Did not start", "Stopped", "Stopped after an error")
and the full summary or message. A provider failure says what happened and what to do
(`ProviderProblem.text(message:)`), with the cause the message names and whether to wait:
"The server refused the key. Check the key in Settings." (401, 403), "Too many requests to
the model provider (HTTP 429). Wait a minute, then try again.", "The model provider is
overloaded (HTTP 529). Wait a minute, then try again.", "The model provider's server had an
error (HTTP 500). Wait a moment, then try again." (503: "is unavailable"), "The model did not
answer in time. You can try again right away.", "No connection to the model server. Check
the network and the server address, then try again." Only a failure that names no cause
reads "The model provider is having trouble. Try again." Copy details puts the headline, that line and the
provider's own message on the clipboard. A failure stays until you close it or start a
task, with Copy details and Try again; a refused or missing saved key adds "Open Settings" as
the main button, at the API Keys tab. A key from a command that was refused names the tool
("The server refused the key from my-gateway-cli. Sign in with it again, then try again.");
Try again stays the main button there, with Open Settings beside it, at the Setup tab. A
run paused on that refusal ends instead (Resume would send the same key again), and so
does a run paused on a refused saved key, with Open Settings and Try again. A key
command that failed shows its own words ("The command failed. It said: ..."), never read as
a model problem; Second Hand's own failures before the task starts (input, screen capture)
are shown as they are too. Any other result hides after 15 s, and the count stops while
the pointer is over the pill.

**The session after a task.** With "Keep the session open after a task" on (the default),
every task, typed or spoken, runs as one session that can take more requests
(docs/agent-loop.md, "A session that stays open"). When a request ends in `done`, its
result goes into the recent runs, as a finished task's does, and the pill shows it while
the session waits for the next request. The microphone stays as it was.

| Microphone | Headline | Under it | Buttons |
|---|---|---|---|
| on | Listening, with the orb | the result's headline ("Done, not checked") and the summary, then "Say what's next, or say stop." | Stop listening, Close |
| off | the result's headline | the task and the summary, then "Press ⌥Space to type what's next." (the shortcut in Settings; "Choose New Task in the menu bar to type what's next." when it did not register) | Listen, Close |

The pill shows after every request, so it leaves out the line "The agent says it finished.
The check of the result did not run." while it waits: the headline says it. A session that
has ended shows its result as above, that line included.

While you speak, the live caption shows under the result. The next request, typed or
spoken, takes the pill back to its running look with that request as the task and its own
elapsed time. The session ends when you say "stop", "cancel", "that's all", "that is all"
or "all done", press Close or Stop (`Session.endConversation()`), press Esc twice, or when
its time runs out: the silence limit with the microphone on, the 15 s of a result with it
off. Turning the microphone on or off starts the new limit; the pointer resting on the pill,
the open command bar and speech hold the count (speech at most 30 s, and an utterance with
nothing to act on starts the limit again, as the loop does), and a wait lasts at most twice
the limit, whatever holds it. In the last 10 s the hint reads "Ends in 8 s". The app's clock
(`NextRequestClock`) ends the session when it shows 0; it restarts the loop's own limit when
the wait starts and every 5 s, and that limit lies 10 s past the longest count, so the loop
never ends the session while the pill shows time left. When the session ends while it waits,
the pill goes away at once (its result was on screen); a request that fails, times out or is
stopped ends the session and stays on screen as before. When the session ends the
microphone goes off, unless the command bar is open.

While "Listening" shows, the microphone is on. What it hears is still turned into text on
the Mac and never saved, but it can hear other people in the room, or a video playing on the
Mac, and the words it makes out become the next request. Close the result or say "stop" when
you are done. The microphone is never on with nothing on screen: the app turns it off
whenever neither the pill nor the command bar shows (`MicrophoneRule`).

### Settings

The window opens at the top with no field focused, is resizable down to 560 x 440, and
each tab scrolls, with the same room under its last row and a scroll indicator that stays
while the page is longer than the window.

- **Setup**: one "Setup" menu (each setup with its grade, "(not tested yet)" when there
  is none; closed, it shows the name only) and a card with its summary, warning and the
  model per role ("No planner" when it has none). For an OpenAI-compatible server the card
  has a "Server address" group: the selected setup's own address, editable and checked
  when you press Return, saved for that setup only ("Saved for this setup.", with "Reset to
  the default address"; "Set by this setup." for a catalog address; an address that is
  saved but refused says both in one line: "Saved, but Second Hand will not use it: no key
  goes over http to a server elsewhere. Change it to https.") and, for
  a server a key can go to, "Key for gateway.example.com" with "Saved key" (the key field
  for that server) or "Key from a command" (the command, a "Test command" button that tries
  the text in the field, and Save, which alone stores it; what Test found: "The command
  printed a key (43 characters). The server was not contacted.", or "The command failed."
  with the tool's own words and Copy details). While the field holds text that is not
  saved, "Check this setup" and the guide's Continue wait ("Press Save to use this
  command, then check this setup."); with nothing typed or saved the line reads "Enter a
  command and press Save to check this setup." A server on the local network says "No key
  saved for this server. Add one if it needs it.", and over http "This server is on your
  network. It will be used without a key, because Second Hand does not send a key over
  http." Plain http to a server elsewhere says "This setup cannot run until the address is
  https. Second Hand does not send a key over http." in the guide's step 4; the address
  field says it is saved but not used, and the command bar names the address and the fix
  ("Second Hand will not use http://gateway.example.com/v1: no key goes over http to a
  server elsewhere. Change it to https in Settings.", with Open Settings and Run drawn as
  the plain button); a local preset's "Nothing leaves your
  network." is not shown then (see docs/model-setups.md, "Gateways with short-lived keys").
  Right under it, Readiness: the grade with what it rests on ("Tested: passed 20 of 20
  real test tasks (14 Dec 2026)", "Measured on this Mac on 11 Dec 2026", "Estimated from the model
  catalog"; a setup that failed most test tasks says so as its headline; a preset's test
  results show only while the setup talks to the server they ran on), "Check this
  setup", and a better setup to switch to, with one sentence saying why and which key it
  would still need. A setup with nothing measured or tested behind its grade shows a dash,
  not a letter, and reads "Not tested yet. Check this setup to see its speed and
  accuracy." in plain text, not as a warning. A setup whose key is missing reads "Needs a
  key", the menu's words, with which key under it ("Add the key for gateway.example.com
  to check this setup."): an OpenAI-compatible key is named by its server everywhere.
  A provider's own key ("Add the Anthropic key to check this setup.") has "Open API Keys"
  beside it, and the card draws the setup's grade in the neutral grey while it cannot run
  now, never a green letter beside "Needs a key". While a check runs the headline reads
  "Checking again" ("Checking" for a setup not tested yet).
  The card follows the saved key source: a command typed and not saved, an empty command,
  or a saved command whose latest test failed ("The key command failed. Change it and
  press Test command.") also read "Needs a key", and "Check this setup" stays off until
  the key is in place. A setup that cannot run because of its address says "Cannot run"
  and "Fix the address above."; the address field says why in full. One
  grade per setup: the card, Readiness, the command bar and both setup lists all grade a
  preset as Settings would once it is chosen (`AppSettings.readiness(of:)`: its own
  address, its measured check). An address that needs a key but whose host cannot hold
  one (`gate%7Cway.example.com`) cannot run, and shows the host in that one form. Then the per-role model pop-ups ("Setup
  default: ...") and "Plan before acting" (`AppSettings.planFirst`, off by default;
  "Starts slower. Can help on long tasks."; disabled, with the reason, for a setup without
  a planner).
- **API Keys**: one row per provider, Keychain only, a key from the environment shown as
  such. The OpenAI-compatible row names its server ("Key for gateway.example.com") and
  lists keys saved for other servers, with Remove; "Key comes from a command" takes the
  paste field's place while a key command is active for the setup's server, with a button
  to the Setup tab. A key an earlier version saved for every server, while no address of
  the person's own ties it to one, gets a row of its own: pick its server, or remove it.
  The footnote: "Saved keys are stored only in your macOS Keychain. Each
  is sent only to its provider; an OpenAI-compatible key only to the server it was saved
  for." (and "A key from a command is kept in memory only." while one is active).
- **General**: the shortcut recorder (with a notice when another app owns it); After a
  task: "Keep the session open after a task" (on; "The next thing you say or type continues
  the same session. While the pill shows Listening, the microphone is on: it can also hear
  other people, or a video playing on this Mac. The session ends when you say "stop", close
  the result, or after the silence below. With the microphone off, it ends when the result
  goes away.") and "End after silence of" (30 seconds, 1 minute, 2 minutes, 5 minutes; off
  while the switch is off); turning the switch off ends a session that waits; Voice
  (listen when the bar opens, run when I stop talking, "Start while I'm still talking"
  ("Opens the app you name and prepares the first step before you finish the sentence. A pause
  in the middle of a sentence can cost one extra model call."), end-of-speech pause, and a
  status line such as "Needs macOS 26"; where voice cannot be used the voice
  controls are off and dimmed, and how to talk is not shown); cursor speed, overlay; Asking
  first: "Skip the OK when I asked for it" (on; "If your request says to send, post or delete
  something, Second Hand does it without asking. It still asks before a payment, and before
  anything you did not ask for."), right above blocked apps; audit log location.
- **Permissions**: the same rows as the Permissions window.

### Permissions and Restart

One list everywhere (the Permissions window, the guide's step 1, the Settings tab). A
one-line headline counts what is left ("Second Hand needs 3 permissions", "2 permissions
left", "Restart to finish", "All set" with a green check), with a three-part progress
under it. Each row has its name, one line ("See your screen", "Click and type for you",
"Let you interrupt it"; the microphone, "Hear you", tagged Optional in its own card) and
one thing on the right: Turn on, a spinner with "Waiting…", "Restart needed", or "On".
While waiting, the line says what to do: after the system's own request for Screen
Recording, Accessibility or Input Monitoring (macOS shows its prompt; System Settings does
not open by itself) "Choose Open System Settings, then switch it on." (one line at the
setup window's width); after the microphone's request (its prompt has Allow) "Choose
Allow in the prompt."; after the app opened System Settings, "Switch on Second Hand in the
list that opened." A footer says where the screen and the audio go. When any row needs a restart, one "Restart Second Hand" button
under the list relaunches the app and reopens the same window (`ResumePoint`).

macOS keeps each grant with the code requirement of the build that asked; an ad-hoc
signed build's requirement is its code directory hash, so after an update the stored grant
belongs to the old build, and turning the switch off and on does not change that. The app
stores the build that asked (`BuildIdentity`, `permissions.askedBuild.<permission>`), and
Turn on decides from it (`PermissionFlow.step`): never asked, the system's own request;
asked by this build, the Settings pane; asked by another build (or by a version that did
not store it), `tccutil reset` for this permission and this app's bundle id, then the
system's request. When a needed permission is off and another build asked, the headline
adds "macOS asks again after an update." After 15 s of waiting a small Fix button does
the same reset and request. No reset runs without this app's bundle id; when one cannot
run, Turn on opens the Settings pane instead.

macOS does not let a running process see some grants made while it runs, so the app asks
a fresh copy of itself (`--permission-probe <permission>`) and tells "restart needed" from
"off". While a window that shows permissions is open, state is checked every second and
the probe runs for every permission this process cannot use, at most every 2 s each, so a
switch turned on in System Settings shows without the row's button pressed; the app also
probes once each time it becomes active. While a grant is in progress the window floats
beside System Settings and comes forward when a row turns on.

A permission button sets a return flag (`permissions.grantPending`), cleared when every
needed permission is on, when the window is closed by hand, or on Quit. macOS sometimes
quits the app itself after a Screen Recording grant ("Quit & Reopen"); when the app starts
with the flag set it opens the Permissions window, or the guide's step 1 while the guide
is not done (`LaunchWindow`).

### The agent never operates the app

Capture leaves the app's windows out, so the model cannot see them, and
`AgentInputGuard` drops every event the agent posted (it carries the agent's tag) before
any of the app's windows sees it; the floating panels refuse such events a second time.

### Onboarding

Selecting a row on the setup step saves nothing: Continue applies the choice, and Skip
setup or closing the window leave the setup as it was. The permissions step shows the
same list as the Permissions window: the three a run needs, then the microphone apart,
tagged Optional, so "All set" is about the needed ones. With a restart needed, "Restart
Second Hand" is the step's main button. The guide opens by itself at launch while it is
not done (`LaunchWindow`). Every control has a name for Accessibility; the setup rows give
their name, summary and selected state (the app is driven through Accessibility, and a
test fails on a symbol-only button without a name).

On first launch, a window titled "Set up Second Hand" with four steps: Permissions; pick a setup (the list opens at the top, and
scrolls to the saved setup only when it is not in the first screenful; the key to the grade
chips is pinned under the list, and a soft fade at the list's bottom edge, and at its top
once scrolled, shows that more rows are there); connect it (named
by what the setup needs, "Connect My Gateway" or "Add your Anthropic key": the server
address when it uses an OpenAI-compatible server, a key per provider it needs, and for a
server that needs a key the choice of a key from a command; a server on this Mac says
once that it needs no key); try
it ("open TextEdit and type hello", with "Check this setup" for a setup not tested yet,
the reason when Run cannot start, and the shortcut or why it does not work; with a
permission off, "Turn on 3 permissions first." (or "1 permission") and "Back to
permissions" is the main button). The short
test and the readiness check are kept apart: a setup not tested yet reads "Speed and
accuracy are not measured yet. Check this setup to measure them." in this step only, and
the test's newest result shows with "Run the test" ("The test passed.", or "The test did
not pass." with the reason and what to do next).

### Offscreen renders

`"Second Hand.app/Contents/MacOS/Second Hand" --render-screens <folder>` builds every
screen's real view in the window or panel the app uses, with fixed test state, draws each
in light and in dark ("dark-" in front of the name) to a 2x PNG, writes `index.json`
(file, screen, state, appearance, size) and exits 0. It registers nothing, asks for and
polls no permission, touches no Keychain and no settings on disk, and starts no capture,
voice or network, so it is safe to run next to the installed app. Two states that draw
the same bytes fail the run (exit 1). Fixtures (`ScreenRenderer.swift`) use generic names
only: a user setup "My Gateway Fast" on `https://gateway.example.com/v1`.

Each screen's accessibility tree is read the way a screen reader reads it, through the
Accessibility API (`AccessibilityAudit`), and written to `accessibility.json` (every button,
toggle, picker, text field, slider and link, with its name). A control a person can act on
with no name (no title, no label, no labelling element) fails the run, and so does a
command bar that offers no AXCancel. The audit needs the Accessibility permission for the
process that runs the render (a trusted terminal passes it on); without it the audit is
skipped and says so, and `accessibility.json` has `"skipped": true`. A hosting view's own
`accessibilityChildren()` is empty until a client asks, so it cannot stand in for the API.

`--ui-snapshot <dir>` opens the real command bar and Settings, writes PNGs and quits (for
docs; never starts a task).

The menu's first line says "Ready · <setup>" only when the setup can run: a key saved for
it (by the names-only list), an address it may use, the permissions granted. Otherwise
it is a short state that opens the place to fix it: "Choose a setup" (the saved setup is
not in the catalog; nothing falls back to another setup, and Settings says so), "Cannot
run · <setup>", "3 permissions needed…" (or "1 permission"), "Restart to finish…",
"Needs a key · <setup>". The saved keys'
names are read once after the first window, off the main thread; until then the line
says "Checking…" where it would depend on them.

A missing key's message in the app names Settings only ("No API key for Anthropic. Add
one in Settings."): the app does not read keys it binds from the environment. The CLI's
also names the variable. The app's Info.plist allows plain http to this Mac and the local
network (`NSAllowsLocalNetworking`), for local models, and nothing wider.

### A QA copy

A live walk-through never uses the real app's bundle id. `scripts/build-qa.sh` builds a
copy with the bundle id `com.ben4mn.secondhand.qa` and the display name "Second Hand QA"
(a test-tube icon in the menu bar) into `.derived-qa/Second Hand QA.app`. What follows the
bundle id, so the copy keeps to itself:

- settings: UserDefaults is the bundle id's domain (`com.ben4mn.secondhand.qa`). Note that
  `CFFIXED_USER_HOME` does not move UserDefaults: only the bundle id does;
- saved keys: the Keychain service `<bundle id>.apikeys`;
- files: `~/Library/Application Support/SecondHand-QA/` (audit log, model catalog
  override; copy a `model-catalog.json` there to test a setup of your own). It never
  writes to the real app's `SecondHand/`;
- privacy grants: macOS keeps them per app, so the copy starts with none. Started from a
  shell by its binary path it would inherit the shell's host app's grants; started through
  LaunchServices (`open -n`) it does not;
- `tccutil reset` (Turn on after an update, and Fix) passes the copy's own bundle id.

Not tied to the bundle id: the global shortcut (both copies ask for the same one; while the
real app runs, the copy says it is not available), the log subsystem
(`com.ben4mn.secondhand`, logs only) and the capture queue's label. There are no URL schemes
and no login item.

```sh
scripts/build-qa.sh                      # builds and unregisters it
SCRATCH="$(mktemp -d)"
open -n --env CFFIXED_USER_HOME="$SCRATCH" ".derived-qa/Second Hand QA.app" --args --keychain-service com.ben4mn.secondhand.qa.walk
# afterwards
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/.derived-qa/Second Hand QA.app"
defaults delete com.ben4mn.secondhand.qa
rm -rf ~/Library/Application\ Support/SecondHand-QA
```

`--keychain-service <name>` (Debug builds only; a Release build has no such argument)
keeps the app's keys under that Keychain service instead of its default, so a walk can
start from no saved keys and never touches another copy's.

### Version

`project.yml` sets the version (`CFBundleShortVersionString`, read by
`scripts/release.sh`) and `SHBuildMarker`, which the menu shows after it: "Second Hand
0.3.0 (test build 1)". The marker is empty for a release.

### The Keychain at launch

Nothing on the launch path touches the Keychain, so the first window never waits on it
and macOS asks nothing before the user does something. Which keys are saved (the API Keys
tab, the welcome guide, the missing-key check) is read by name only, without the
secrets, off the main thread, when a screen that shows keys opens. A secret is read only
when a run or a check is about to send it (`SavedKeyReader`), and only for a key that is
saved: a setup that takes its key from a command, or a server on this Mac with no saved
key, never touches the Keychain. Saving and removing a key happen off the main thread.
"Start while I'm still talking" reads and sends the bound key while the person speaks a
task: that is use at the person's request, not launch.

## CLI

```sh
swift build -c release --product secondhand
secondhand run "<task>" --setup <preset|path.json> [--max-turns N] [--timeout s]
               [--classic] [--plan-first] [--verify-done always|unseen|never]
               [--latency-json out.json] [--audit out.jsonl] [--base-url URL]
               [--run-anyway] [--no-overlay] [--on-confirm deny|approve|ask]
               [--auto-deny-confirms] [--no-elements] [--done-unseen] [--no-quick]
               [--ask-always] [--quiet] [--then "<next request>" ...]
secondhand check-setup <preset|path.json> [--measure] [--base-url URL]
secondhand transcribe <audio-file> [--locale en-US]
secondhand elements [--budget-ms N] [--max N] [--list]
secondhand permissions
```

- Exit codes for `run`: 0 done, 1 failed, 2 timeout, 3 stopped by user (Ctrl-C,
  double Escape, or the user taking over), 4 setup grade F. 64: bad arguments.
- `check-setup` prints the grade, the model per role and every warning; with
  `--measure` it runs the synthetic readiness check (one call per probe). Exit 4
  for grade F.
- `transcribe` runs the on-device transcriber (macOS 26) on an audio file and prints
  each partial and final result with its arrival time and audio range, then the
  transcript. Exit 0 if words were heard, 1 if not. It downloads the speech model first
  if needed and needs no microphone.
- `elements` takes one element-list snapshot of the front window (docs/hands.md, "The
  element list"; default budget 80 ms and cap 150, `--budget-ms` and `--max` change them)
  and prints the app's name, the count, how many elements the walk saw and the cut dropped,
  whether it was cut short, and the time the read took, one per line: `app: Calculator`,
  `elements: 34`, `seen: 34`, `dropped: 0`, `truncated: no`, `time: 12.3 ms`. With `--list` it also
  prints the list as the model would read it, centers in screen points. It reads only: no
  model, no server, no input, and it never asks an app to build its web tree. Exit 1 when
  there is no list (no usable front window, or Accessibility is not allowed for the terminal).
- `permissions` prints Screen Recording, Accessibility, Post Events and Input
  Monitoring as this process sees them (exit 1 if any is missing).
- Progress goes to stderr, the outcome line to stdout. Confirmations are asked on
  the terminal (y/N) when stdin and stderr are a terminal, and denied when not
  (SSH without a TTY, CI, the e2e runner); `--auto-deny-confirms` (= `--on-confirm
  deny`) denies without asking, `--on-confirm approve` approves. Questions get a
  "nobody can answer" reply. A send, post or delete that the task itself asks for in plain
  words ("send Sam a message saying hi") runs without a confirmation, as in the app, and the
  trace has `confirm: not asked, the request asked for this` where the prompt would have been;
  never a payment, a transfer or text that looks like a credential (docs/brain.md, "The
  request can approve").
- `--ask-always`: the task's words never approve anything, so every send, post and delete
  the rules flag asks (`AgentSettings.requestCanApprove` and
  `LiveConfiguration.requestCanApprove` off; the actor's prompt then lacks the sentence about
  it). The app's "Skip the OK when I asked for it" off is the same.
- `--plan-first`: the setup's planner writes a plan before the first action and the actor
  waits for it (`AgentSettings.planFirst`). Without it the actor starts at once; recovery
  planning after failed turns runs either way. The app's "Plan before acting" is the same.
- `--verify-done always|unseen|never`: when the watcher checks a `done` against the
  screen. `never` (the default, `AgentSettings.verifyDone` off) makes no watcher call: a
  `done` with no input in its turn is taken at once; one in the same reply as input that ran
  (keys, typing, clicks, drags, scrolls, an `open-app` that failed) does not run, and the next
  turn, with the picture after it, may say `done`. After `open-app` alone that came to the front
  it is taken at once.
  `always` checks every `done`, and always one written in the same turn as input; `unseen`
  skips the check when the turn that wrote `done` ran no input and the screen did not change.
- `--done-unseen`: a `done` is taken at once after keys and clicks on listed elements, and
  the actor's prompt says so (`AgentSettings.doneUnseen`, `LiveConfiguration.doneUnseen`).
  Faster by one model call, but a wrong result can be reported as done. For measurement.
- `--then "<next request>"`, as often as needed: one session runs the task and then each
  next request in order, with the same model session and its history
  (`AgentSettings.staysOpenAfterDone`, and the actor's prompt says the session stays open:
  `LiveConfiguration.staysOpenAfterDone`). Each next request starts right after the `done`
  before it, as a new `User:` line with a new picture; the session ends after the last one's
  `done`, with no wait for another (docs/agent-loop.md, "A session that stays open").
  `--max-turns` and `--timeout` apply to each request. A request that fails, times out or is
  stopped ends the run with its own exit code, and the requests after it do not run; exit 0
  only when every request ended in `done`. The trace has `request 2: <text>` when a next
  request starts and `result: Done: <summary>` when each request ends in `done`; stdout has
  the one outcome line, as without `--then`. `--latency-json` (with `then` in its metadata)
  and `--audit` cover the whole session. Without `--then`, `run` is one task, as before.
- `--no-quick`: every request goes to the model, also one the loop would run itself
  (`AgentSettings.quickRequests` off), for measuring. By default a request that is only
  opening an app, pressing a key or a named shortcut, scrolling, clicking an element by its
  label or typing ("open Slack", "press command k", "copy", "scroll down a page", "click
  send", "type hello", up to four of them joined by "and" or "then") runs with no model call,
  through the same safety review, focus checks, receipts and audit as a model's commands; the
  trace shows its step as `turn 1 (quick request, no model call)` (docs/agent-loop.md, "Quick
  requests").
- `--no-elements`: the actor's turns carry no element list and `click "Label"` and
  `click eN` are not run (`AgentSettings.elementList` off). By default every turn has one (docs/agent-loop.md, "The
  element list in a turn").
- `--latency-json` writes the agent's latency report (report `version` 2: every
  `LatencyStage`, with `frameToFirstCommand`, and a `task` block with `startupMs`,
  `planMs`, `firstActionMs`, `doneCheckMs`, `teardownMs` and `totalMs`, each absent when
  not recorded; see docs/agent-loop.md; each turn's `turnTotal` sample has `requestsSent`,
  the copies of the actor request sent, and the element numbers `elementsMs`,
  `elementsCount`, `elementsTruncated`, `elementClicks`, `labelClicks`, `pointClicks`) plus `usage` (tokens
  per role: calls, input, output, cache read and write, model), `prompts` (each confirmation
  or question and its answer) and `turns`.
- `--setup` takes a preset id or name, or a JSON file holding a `ModelSetup`
  (`{"actor": {"provider": "anthropic", "modelID": "claude-sonnet-5-5"}}`) or a
  preset. `--base-url` (or `SH_OPENAI_COMPAT_BASE_URL`) points the
  OpenAI-compatible provider at Ollama, LM Studio, vLLM or OpenRouter; without them a
  preset's own `baseURL` is used, then `http://localhost:11434/v1`. An address that is
  not valid ends the run with exit 64. The CLI has no key commands: pass a short-lived key
  in `SH_OPENAI_COMPAT_API_KEY` with `--base-url` naming its server (docs/model-setups.md,
  "Gateways with short-lived keys"); that key never follows a setup's own `baseURL` to
  another server, and such a run stops first (exit 64). A Keychain key goes only to the
  server it was saved for, and a run that sends that key says so on stderr first, with
  `--quiet` too: "Sending the OpenAI-compatible key to gateway.example.com."
- The binary loads the catalog from the `SecondHand_SecondHandProtocol.bundle`
  next to it: copy both when installing elsewhere (for example into the VM).
- With the overlay on it runs an `NSApplication` loop (accessory policy, no Dock
  icon); `--no-overlay` needs no window server objects beyond capture and input.
