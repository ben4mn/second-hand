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
while the agent thinks or acts, an utterance answers a question, "stop" stops, a stable
draft plans ahead in a warm session, and raw audio goes to a live actor session.
`Session` is its `VoiceTarget`; voice state reaches the HUD as `SessionEvent.voice`.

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
  run when I stop talking, end-of-speech pause, plan while I talk). API keys are never in settings:
  Keychain only.
- View logic for the app, tested with `swift test`: `ReadinessBanner` (none / yellow
  C / red F with "Run anyway"), `SetupPicker`, `CommandBarLogic`, `HUDState` (folds
  session events into what the pill shows), `VoiceCaption` (the orb and the live
  caption), `HotkeySpec`.
- Keys: `EnvironmentKeyResolver` (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`,
  `GEMINI_API_KEY`, `SH_OPENAI_COMPAT_API_KEY`) chained before the Keychain.

## App

- **Menu bar** (`hand.point.up.left`, filled while running): status, New Task,
  Stop, Settings, Permissions, Welcome Guide, Show Audit Log, Quit.
- **Command bar** (global hotkey, default ⌥Space; Carbon hot key, no extra
  permission): "What should I do?", the setup chip with its grade (click to switch
  preset), a hint line (missing key, C warning, F block), "Run anyway" for F, Run.
  It is a non-activating panel, so the app you were in stays frontmost. The mic
  button next to Run (⌘L while the bar is open) listens: a small orb follows the
  level, the live transcript fills the field with the volatile tail dimmer, and the
  task runs when you stop talking ("Run when I stop talking", on by default) or waits
  for Run. Closing the bar turns the microphone off and drops what you were saying;
  voice starts a task only while the bar is open. On macOS 15 the button is disabled
  ("Needs macOS 26").
- **HUD** while running: a pill under the menu bar with the state, the current
  command, elapsed time, Pause and Stop. Inline prompts, no modal dialogs:
  confirmations ("Allow / Deny"), questions (answer field), and "Paused, you took
  over. Resume?". Double Escape stops (Hands' event tap). After a prompt is
  answered the panel gives up keyboard focus so typing never lands in it. With voice
  on: the listening orb, the live caption and a mic toggle. Voice that was on when the
  run started stays on, so you can talk over the agent ("Listening" while it waits for
  you to finish) or say "stop".
- **Settings**: Setup (presets with grades, per-role model overrides, server URL
  for OpenAI-compatible, readiness banner, "Check this setup"), API Keys
  (Keychain only, env-var keys shown as such), General (hotkey recorder, Voice:
  listen when the bar opens, run when I stop talking, plan while I talk (starts capture
  and a planner call on a pause, before the task is committed), end-of-speech pause and
  a status line such as "Needs macOS 26" or "Downloading speech model"; cursor speed, overlay,
  blocked apps, audit log location), Permissions.
- **Onboarding** on first launch: permissions, pick a preset, paste a key, run the
  test task "open TextEdit and type hello".
- `--ui-snapshot <dir>` opens the command bar and settings, writes PNGs and quits
  (for docs; never starts a task).

## CLI

```sh
swift build -c release --product secondhand
secondhand run "<task>" --setup <preset|path.json> [--max-turns N] [--timeout s]
               [--classic] [--latency-json out.json] [--audit out.jsonl] [--base-url URL]
               [--run-anyway] [--no-overlay] [--on-confirm deny|approve|ask]
               [--auto-deny-confirms] [--quiet]
secondhand check-setup <preset|path.json> [--measure] [--base-url URL]
secondhand transcribe <audio-file> [--locale en-US]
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
- `permissions` prints Screen Recording, Accessibility, Post Events and Input
  Monitoring as this process sees them (exit 1 if any is missing).
- Progress goes to stderr, the outcome line to stdout. Confirmations are asked on
  the terminal (y/N) when stdin and stderr are a terminal, and denied when not
  (SSH without a TTY, CI, the e2e runner); `--auto-deny-confirms` (= `--on-confirm
  deny`) denies without asking, `--on-confirm approve` approves. Questions get a
  "nobody can answer" reply.
- `--latency-json` writes the agent's latency report (every `LatencyStage`, with
  `frameToFirstCommand`) plus `usage` (tokens per role: calls, input, output, cache
  read and write, model), `prompts` (each confirmation or question and its answer)
  and `turns`.
- `--setup` takes a preset id or name, or a JSON file holding a `ModelSetup`
  (`{"actor": {"provider": "anthropic", "modelID": "claude-sonnet-5-5"}}`) or a
  preset. `--base-url` (or `SH_OPENAI_COMPAT_BASE_URL`) points the
  OpenAI-compatible provider at Ollama, LM Studio, vLLM or OpenRouter.
- The binary loads the catalog from the `SecondHand_SecondHandProtocol.bundle`
  next to it: copy both when installing elsewhere (for example into the VM).
- With the overlay on it runs an `NSApplication` loop (accessory policy, no Dock
  icon); `--no-overlay` needs no window server objects beyond capture and input.
