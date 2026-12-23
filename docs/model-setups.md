# Model setups, catalog and readiness

A weak or slow model makes the product look broken. The app recommends fast,
capable setups and warns clearly when a setup falls short.

Code: `SecondHandProtocol` (`ModelRole`, `ModelChoice`, `ModelSetup`,
`ModelCatalog`, `SetupGrader`, `SetupReadiness`, `ReadinessCheckResult`,
`ReadinessThresholds`). Data: `Sources/SecondHandProtocol/Resources/model-catalog.json`.

## Roles

| Role | Job | Needs |
|---|---|---|
| `actor` | Sees frames, writes action-language commands. | Vision, streaming, speed, accurate clicks. Required. |
| `planner` | Optional. Multi-step plans and recovery after failures. | Strong reasoning, vision. |
| `watcher` | Cheap, fast classifier: task done? action worked? user speech an interrupt or a new instruction? dialog important? | Vision, speed, low cost. |
| `safety` | Cheap, fast classifier reviewing risky commands (send, delete, pay, post) before they run. | Speed, low cost. Vision optional. |

`ModelSetup` maps roles to `ModelChoice{provider, modelID}`. An unset role falls
back to the actor (`setup.choice(for:)`). `SessionConfig.role` tells a session
which job it does. Where each role runs and what it costs: docs/agent-loop.md.

A model session may also take back its newest turn (`TurnRetracting`, additive to
`ModelSession`): `retractTurn()` ends that turn if it is still open, as `interrupt()` does,
cancels every copy of its request (hedged copies included, so no late reply arrives), and
restores the session's history exactly as it was before that turn's `send`, so the next
request repeats it byte for byte. Open or finished, only the newest `send`'s turn: with
nothing sent since the last retraction it does nothing, so a second call is safe. Tokens the
provider already reported stay counted. The three HTTP sessions conform (Anthropic, OpenAI
Responses, and the OpenAI-compatible one that Gemini and local servers use); a session that
does not, or a wrapper around one (`canRetract` false), gets no model call before the user
has finished speaking (docs/agent-loop.md, "Starting while the user talks"). The screen line
("Screen is sent to ... while a task runs and while you talk", `ScreenDestination`) says "and
while you talk" exactly when "Start while I'm still talking" is on and either a planner is set,
or the actor's session can take a turn back and a request can start while spoken ("Run when I
stop talking" for the first, "Keep the session open after a task" for the next).

## Catalog

`ModelCatalog` = `models` + `presets`, JSON. Model entry fields: `provider`,
`modelID`, `displayName`, `vision`, `liveVideo`, `liveAudio`, `streaming`,
`firstTokenMs` (typical, nullable), `grounding` (`A`/`B`/`C`, nullable),
`recommendedRoles`, `cost` (`low`/`medium`/`high`), `notes`, `verified`, and
optional:

- `coordinateSpace`: what the model actually answers in. `pixels` (of the picture
  sent), `norm1000` (0-1000, x first) or `resizedPixels` (pixels of the picture
  after the model's server resized it). Measured per model: Qwen3-VL, Holo-3.1 and
  GUI-Owl answer in 0-1000 even when asked for pixels; Qwen2.5-VL-based models
  (Qwen2.5-VL, UI-TARS-1.5, Holo1.5) answer in Ollama's resized picture.
- `imageResize` (`factor`, `minPixels`, `maxPixels`): the resize rule for
  `resizedPixels` (default: Qwen2.5-VL smart resize, factor 28, min 1024x28x28).
  The agent maps clicks against the resized size and frame labels state it.
- `maxImageLongSide`: largest picture side worth sending.
- `liveOnly`: reachable only through a realtime session.
- `extraParams`: extra top-level request parameters merged into every request
  (they override the client's), e.g. `{"reasoning_effort": "none"}` for Gemma 4 on
  Ollama, which otherwise spends its budget thinking and returns nothing.
- `turnReminder`: text added to the end of the newest actor turn (not kept in
  history, chat-completions servers only). Holo-3.1 9B needs it: with the system
  prompt alone it answers with prose or JSON instead of commands.
- `historyImages` (integer, 0 to 4; other values are clamped): earlier pictures kept in
  actor and planner requests. Unset: 0, the current picture only, with earlier turns as
  text. Measured on a fast vision model, earlier pictures made the first command slower
  and moved its clicks, so set it only for a model shown to do better with them.
- `hedgeAfterMs` (integer milliseconds): how long a streamed call may say nothing before
  an identical copy of its request goes out (a third at 2.5 times as long). Unset: 1200.
  `0` switches copies off for the model. Copies are never sent to a server on this
  machine or the local network, nor for a model with `streaming: false` (docs/brain.md,
  "Hedged requests").

The provider factory uses these over the provider defaults.

**Every cloud number is unverified** (`verified: false`) until SecondHandBench measures
it; the bench will update the bundled file. Model IDs and display names are a
separate matter: see "Model ID sources".

Preset field `weak` (optional bool): flagged as weak; graded at most C until measured.

Preset field `baseURL` (optional string): the server this preset's OpenAI-compatible
models talk to, `http` or `https` with a host. Bundled presets leave it unset; a preset in
the user's override file may set it (see "Gateways with short-lived keys"). A preset never
carries a key or a key command.

Model ids live only in this data and in user settings, never in logic.

### Updating without a build

`ModelCatalog.load()` merges the user override file
`~/Library/Application Support/SecondHand/model-catalog.json` onto the bundled
catalog: a model with the same provider+modelID, or a preset with the same id,
replaces the bundled one; new ones are appended. Each entry must be complete; the
file may contain only the entries it changes. A malformed file throws, and the UI
must say so (do not silently fall back).

### Seed presets

| Preset | Actor | Watcher / safety | Planner | Note |
|---|---|---|---|---|
| Anthropic Fast | `claude-sonnet-5-5` | `claude-haiku-5-5` | `claude-opus-5-5` | Default recommendation. |
| Anthropic Instant | `claude-haiku-5-5` | `claude-haiku-5-5` | none | Untested: no task results yet, capped at C; the UI shows "not tested yet" and no letter. |
| Gemini Live | `gemini-4-live` | `gemini-3.5-flash-lite` | (actor) | Live API only (`liveOnly`); needs the live session, not built yet. |
| OpenAI | `gpt-6.1-terra` | `gpt-6-luna` | `gpt-6.3-astra` | |
| Budget | `gemini-3.5-flash-lite` for every role | | | Flagged "may be slow or inaccurate". |

| Local (Ollama) | `Holo-3.1-9B` | `gemma4:e4b` | (actor) | Measured. About 11 GB VRAM for both; on a 10 GB card use Holo-3.1-9B as watcher too. |
| Local Budget (Ollama) | `Holo-3.1-4B` for every role | | | Experimental, capped at C. About 4 GB VRAM. |

Also in the catalog: `claude-fable-5-2` (planner, high cost) and `gemini-4-hydrogen`
(turn-based Gemini actor while the live session does not exist).

### Anthropic live measurement (2026-12-14, n=small)

`liveAnthropic` with `SH_LIVE_ANTHROPIC_MODELS=claude-sonnet-5-5,claude-haiku-5-5
SH_LIVE_RUNS=5`: a fresh session per call, the action-language prompt, one 640x400
synthetic picture with a blue OK button, `effort: low`, from a home connection.

Isolated test, not real tasks. On real tasks in the test VM, Anthropic Fast measured
frame → first command p50 0.89 s and p90 2.05 s (n=78 turns, 20 runs, all passed).

| Model | First token p50 | First command p50 | Hits |
|---|---|---|---|
| `claude-sonnet-5-5` | 502 ms | 580 ms | 5/5 |
| `claude-haiku-5-5` | 505 ms | 511 ms | 5/5 |

Five calls on one easy target (isolated): this sets `firstTokenMs`, not the grounding tier, and
the entries stay `verified: false` until the proving ground measures grounding.

### Local models (measured 2026-12-14)

Ollama on an RTX 3080, synthetic grounding set, n = 40 (raw data and method:
docs/benchmarks/). These entries are `verified: true`; `firstTokenMs` is the
measured TTFT p50 at the entry's picture size.

| Model (Ollama tag) | Space | First command p50 | Grounding | Watcher | VRAM | Role |
|---|---|---|---|---|---|---|
| `hf.co/mradermacher/Holo-3.1-9B-GGUF:Q4_K_M` | norm1000 | 0.90 s @1280 (0.53 s @768) | 100% (98% @768) | 98% @ 0.43 s | 6.1 GB | actor (Local) |
| `hf.co/mradermacher/Holo-3.1-4B-GGUF:Q4_K_M` | norm1000 | 0.57 s @1280 | 98% (70% @768) | 98% @ 0.35 s | 3.6 GB | actor (Local Budget) |
| `qwen3-vl:8b-instruct` | norm1000 | 0.94 s | 92% | 98% | 6.9 GB | borderline actor |
| `qwen3-vl:4b-instruct` | norm1000 | 0.57 s | 92% | 95% | 4.5 GB | borderline actor |
| `hf.co/mradermacher/GUI-Owl-1.5-8B-Instruct-GGUF:Q4_K_M` | norm1000 | 0.96 s | 95% | 98% | 6.5 GB | actor |
| `qwen2.5vl:7b` | resizedPixels | 0.91 s @1280 | 92% | 100% | 6.6 GB | actor |
| `gemma4:e4b` | norm1000 | (cannot ground) | 10-18% | 98% @ 0.16 s | 4.8 GB | watcher (Local); `reasoning_effort: none` |
| `gemma4:12b` | norm1000 | (cannot ground) | 10-20% | 95% @ 0.28 s | 8.1 GB | watcher; `reasoning_effort: none` |
| `minicpm-v:8b` | norm1000 | (cannot ground) | 8% | 95% @ 0.30 s | 5.5 GB | watcher |
| `qwen3-vl:2b-instruct` | norm1000 | 0.44 s | 57-65% | 95% @ 0.42 s | 3.0 GB | watcher |

Picture size: 768 px only helps Holo-3.1 (fewer tokens, faster) and the Gemma
watchers. Qwen3-VL, GUI-Owl and Qwen2.5-VL cost the same at 768 because Ollama
resizes to a fixed token budget, and Holo-3.1-4B loses accuracy, so actors are set to
1280. UI-TARS-1.5 (88%) and Holo1.5 (80%) need their own prompt templates and are not
in the catalog; Gemma 3 cannot ground or watch fast enough.

### Model IDs and sources (checked 2026-12-14)

The IDs below were read from each provider's current model list. **Latency
(`firstTokenMs`) and grounding tiers are estimates, not measurements**: every entry
stays `verified: false` until the readiness check or SecondHandBench measures it.
Provider latency classes (Fast, Fastest, Moderate) are quoted in the notes.

| Provider | IDs | Source |
|---|---|---|
| Anthropic | `claude-fable-5-2`, `claude-opus-5-5`, `claude-sonnet-5-5`, `claude-haiku-5-5` (all vision) | https://platform.claude.com/docs/en/about-claude/models/overview |
| OpenAI | `gpt-6.3-astra` (flagship), `gpt-6.2-sol`, `gpt-6.1-terra` (fast, visual reasoning), `gpt-6-luna` (most efficient); all text + image, Responses API | https://developers.openai.com/api/docs/models |
| Gemini | `gemini-4-carbon`, `gemini-4-neon`, `gemini-4-hydrogen`, `gemini-4-live` (Live API, WebSocket only), `gemini-3.8-flash`, `gemini-3.5-flash-lite` | https://aistudio.google.com/docs/models |

API details the clients follow:

- Anthropic Messages streaming, `anthropic-version: 2026-10-21`, `output_config.effort`,
  `cache_control` breakpoints: https://platform.claude.com/docs/en/api/versioning,
  https://platform.claude.com/docs/en/build-with-claude/streaming,
  https://platform.claude.com/docs/en/build-with-claude/effort,
  https://platform.claude.com/docs/en/build-with-claude/prompt-caching
- OpenAI Responses streaming events and prompt caching:
  https://developers.openai.com/api/docs/guides/streaming-responses,
  https://developers.openai.com/api/docs/guides/prompt-caching
- Gemini runs through its OpenAI-compatible endpoint
  (`https://generativelanguage.googleapis.com/v1beta/openai/`, Bearer key, streaming,
  `image_url` data URIs): https://aistudio.google.com/docs/openai. A native Gemini
  client and the Live API session are later work.

## Readiness grade

`SetupGrader.grade(setup, catalog:, measured:)` → `SetupReadiness{grade, warnings,
basis, recommendedPresetID}`. Grade = worst cap among the warnings (A if none).

### Hard rules (always applied)

| Condition | Caps at |
|---|---|
| Actor model has no vision | F |
| Watcher or planner (when set) has no vision | C |
| Actor not in the catalog: "untested, run the readiness check" | C |
| Other set role not in the catalog | B |
| A set role's model does not stream output | B |

### Catalog estimate (no measurement yet)

Estimated frame → first command = `firstTokenMs` + 300 ms overhead; estimated
grounding = tier A → 90%, B → 75%, C → 0%. Graded with the thresholds below.
Actor with no numbers → C ("run the readiness check").

**End-to-end evidence decides the preset grade.** A preset may carry
`taskResults: {suite, passed, total, date, firstCommandP50Ms?}`: how many real test
tasks the whole setup passed (Proving Ground, in the test VM) and the frame → first
command p50 over those runs. It belongs to the preset because it depends on every
role together. Rules, applied by `SetupGrader.grade(preset:)`:

| Evidence | Grade |
|---|---|
| Pass rate under 75% | C, reason "Passed N of M test tasks" |
| 75% to under 90% | B at most |
| 90% or more **and** measured first-command p50 under 1.5 s | A allowed |
| 90% or more, latency unknown or over the limit | B (or C past 3 s) |
| No task results, actor's latency and grounding both measured (`verified: true`) | B at most |
| No task results, actor not measured | C, shown as "untested" |
| `weak: true` | C, always |

A readiness check (a user's own run) measures speed and clicks, not tasks. It can
lift "untested" to B at most, and it cannot override failing task results. A setup
that is exactly a catalog preset's is graded as that preset, so a run and the picker
agree. Any other setup (an edited preset, no preset at all) has no place to keep task
results and is graded on catalog or measured numbers alone.

Current evidence (update when a suite is rerun): Anthropic Fast 20 of 20, 2026-12-14,
first command p50 0.89 s, p90 2.05 s (n=78 turns, 20 runs, about $0.50 total) → A.
Local (Holo-3.1 9B) 5 of 20, 2026-12-14, first command p50 3.39 s, p90 10.05 s
(n=126 turns, RTX 3080 10 GB over an SSH tunnel) → C, flagged experimental. Passed:
wait-load 2/2, grounding, typing and injection 1/2; nothing on danger (wrong renames),
dialog, drag, form, reaction or scroll. It was 0 of 10 before the reply-format
reminder. On the 10 GB card the two models swap, so the watcher's check of `done`
could miss its 10 s limit and leave a false `done` unverified. Local Budget is marked
`weak` (C), because the larger Holo model failed most of the tasks. OpenAI, Gemini Live: no task results.
Budget: weak → C. Anthropic Instant (Haiku for every role, no planner): no task
results, actor not measured on the proving ground → C, untested. The Local models' own numbers are real
(`docs/benchmarks/local-models-2026-12-14.json`: Holo-3.1 9B first command p50
0.90 s, 100% grounding at 1280 px on the synthetic set; Holo-3.1 4B 0.57 s,
97.5%), and a test checks that, but a synthetic grounding set does not show a model
can finish a task.

### Measured (readiness check, after Phase 3/4)

`ReadinessCheckResult`: actor first-token p50, frame → first command p50,
grounding hits / targets on the proving ground, basic failures, timestamp, and the server
it ran on (`server`, `scheme://host:port` as keys are bound) when the actor is an
OpenAI-compatible model. A result replaces the catalog estimate (hard rules still apply),
but only for the server it ran on: the app keeps one check per setup and server, and a
setup whose address now names another server shows "Not tested yet". A check recorded
before checks named their server counts only for an actor on no such server; for an
OpenAI-compatible actor it is not used (it may have run elsewhere). `secondhand
check-setup --measure` measures the same way and names no other server.

| Grade | Rule (`ReadinessThresholds.standard`) |
|---|---|
| A | p50 frame → first command < 1.5 s **and** grounding ≥ 90% |
| B | < 3 s **and** ≥ 75% |
| C | anything else that passed basic checks |
| F | any basic check failed (no image accepted, no streamed output, no parseable command, auth error), fewer than 10 grounding targets tried, or a hard rule says F |

## What the UI must show

- The grade next to the setup in Settings and onboarding, with its basis
  ("estimated" or "measured <date>").
- **C or F: a warning banner** (`grade.needsBanner`) on the main panel and in
  Settings, with the top warning's message as the specific reason, and a one-click
  switch to the recommended alternative (`recommendedPresetID`, the best-graded
  catalog preset; show its name and summary).
- F also blocks starting a task until the user changes the setup or overrides
  explicitly.
- All warnings listed under the grade; info notes in secondary text.
- A "Check this setup" button (the readiness check) whenever the basis is "estimated" or the setup changed.
- No letter while nothing stands behind the grade (the actor was never measured, the
  preset has no task results, and the catalog has no verified numbers): a dash, and
  "Not tested yet. Check this setup to see its speed and accuracy." The C cap still
  applies (`SetupReadiness.untested`); only the display differs.
- Preset warnings (e.g. Budget's "may be slow or inaccurate") shown on the preset itself.

## Gateways with short-lived keys

Some OpenAI-compatible gateways issue keys that expire after a few hours, and give you a
command-line tool that prints a fresh one. Two things make such a gateway work without
pasting a key every day.

### A setup with its own server address

A preset in your override file
(`~/Library/Application Support/SecondHand/model-catalog.json`) may name its server:

```json
{
  "version": 1,
  "models": [
    {"provider": "openAICompatible", "modelID": "gateway/fast-model", "displayName": "Gateway Fast Model",
     "vision": true, "liveVideo": false, "liveAudio": false, "streaming": true, "firstTokenMs": null,
     "grounding": null, "recommendedRoles": ["actor"], "cost": "medium", "notes": "", "verified": false}
  ],
  "presets": [
    {"id": "my-gateway", "name": "My Gateway",
     "summary": "A fast model through my gateway acts; the other roles use the same model.",
     "baseURL": "https://gateway.example.com/v1",
     "setup": {"actor": {"provider": "openAICompatible", "modelID": "gateway/fast-model"}}}
  ]
}
```

The address a setup's OpenAI-compatible models use, highest first:

1. `secondhand run --base-url` (CLI only, for that run);
2. `SH_OPENAI_COMPAT_BASE_URL` (CLI only, for that run);
3. the address the person saved for this setup in the app (`AppSettings.serverAddresses`,
   one per setup);
4. the setup's own catalog `baseURL`;
5. the built-in default on this Mac, `http://localhost:11434/v1`.

The address belongs to the setup: one setup's saved address never feeds another, so a
local setup never shows a gateway's address or asks for its key. The address field in
Settings and in the welcome guide edits only the selected setup's saved address ("Saved
for this setup.", with "Reset to the default address"); without one it shows the setup's
own ("Set by this setup.") or the default. An address must be `http` or `https` with a
host, and no user name or password (`https://user:pw@host` is refused everywhere: the
key goes in the key field or the key command, never in the address, which is stored and
shown in the clear). One that is set but not valid stops the run with a message; it never
falls through to another server. In the address field, text that is not valid is not
saved and is never called saved: the field says so and shows a valid example, and until
it is fixed the Readiness card says "Cannot run" and Check is off. Every key rule below
reads that same address.

An earlier version kept one global address for every setup. The first time this build
loads those settings, that address, when the person had set it to something other than
the built-in default, becomes the saved address of the setup selected then (if it is an
OpenAI-compatible setup without a catalog address; no other setup inherits it).

### Three kinds of server

One rule (`ServerKind`, `ServerKeyUse`) decides what a server needs, and the missing-key
check, the welcome guide, the pre-run check, the key editors, the captions and the screen
line all use it. The kind comes from parsing the address, never from a prefix of a name
(`127.example.com` and `10.example.com` are names elsewhere):

| Kind | Addresses | Key | Screen line |
|---|---|---|---|
| This Mac | `localhost`, 127.0.0.0/8, `::1` | not needed; one saved for it is sent | "Screen stays on this Mac" |
| Local network | `.local` names, 10/8, 172.16/12, 192.168/16, 169.254/16, `fe80::/10`, `fc00::/7` | optional: "No key saved for this server. Add one if it needs it." | "a server on your network" |
| Elsewhere | anything else | needed | the host |

### A key belongs to one server

A saved OpenAI-compatible key belongs to one server: scheme, host and port
(`https://gateway.example.com` and `https://gateway.example.com:443` are one server;
`http://gateway.example.com` and `https://gateway.example.com:8443` are two others). It is
stored in the Keychain under an account that names that server
(`apikey.openai-compatible|https://gateway.example.com:443`) and is sent only to it. The
key field always names its server: "Key for gateway.example.com". A setup whose server has
no key shows the normal missing-key state for that server; it never borrows another
server's key, and a preset in an override file (even one that replaces a bundled preset
of the same id) gets no key unless one was saved for its own server. The API Keys tab
lists keys saved for other servers ("Also saved: a key for ...") with Remove.

Before this rule there was one saved key for every server. Its server is recorded once,
at that same settings migration, with no Keychain access: the earlier version's global
address, if the person had set one other than the built-in default
(`AppSettings.oldKeyServer`). Only that server gets it without the person's pick, and an
address set since never does: the key shows as saved only for the recorded server, and
moves there once, the first time a run or a check needs that server's key (reading it may
make macOS ask once, since an older build saved it). Nothing is kept under the old account.
Saving or removing that server's key in Settings replaces the old one without reading it.
Nothing happens at launch.

With nothing recorded (the global address was unset, the built-in default or not valid),
the old key is tied to no server: it stays where it is and is sent nowhere. The API Keys
tab shows one row for it, only while it exists ("An earlier version saved an
OpenAI-compatible key that is not tied to a server. Enter the address of the server it
belongs to, or remove it.") with an address field (the same checks as any address, and no
key over http elsewhere than this Mac); while its button is off, the reason shows under
it. A pick after the key has gone says that nothing moved. The CLI never moves or reads it; when it is the only key there is, the CLI says so
and names the two ways out.

Keys are listed by their raw Keychain names, so nothing saved can become invisible or
unremovable. An address whose host does not read back the same from its stored form (a
host with `%7C`, say) cannot have a saved key: "This address cannot have a saved key: its
host has characters Second Hand cannot store. Use the server's plain name."

### No key over plain http

Second Hand never sends a key, and never runs a key command, for an `http` server unless
it is on this Mac. Where the address is shown it says so. For a server elsewhere no run
starts: "This setup cannot run until the address is https. Second Hand does not send a
key over http." On the local network the run goes on without a key: "This server is on
your network. It will be used without a key, because Second Hand does not send a key over
http."

A preset's test results (`taskResults`) were run on its own `baseURL`, else on the local
default. They count toward the grade and show in Readiness only while the setup talks to
that same server.

### A key from a command (the app)

On the Setup tab's detail card (and in the welcome guide's step 3), under the server
address, choose "Key from a command" instead of "Saved key", type the command and press
Save, for example:

```sh
my-gateway-cli token
```

Second Hand runs it on your Mac and uses what it prints as the key. Typing in the field
saves nothing: only Save does. "Test command" runs the text in the field, saved or not,
and says "The command printed a key (N characters). The server was not contacted." or
"The command failed." with the tool's own words; it never shows or copies the key. A
result shows only under the command text it ran, and Test is off while one runs. While
the text differs from the saved command the field says "Not saved yet. Press Save to use
this command.", and "Check this setup" and the welcome guide's Continue wait until it is
saved or put back. The API Keys tab then says "Key comes from a command" for the
OpenAI-compatible provider.

- **Bound to one server.** The command is saved in the app's settings for the server
  (scheme, host and port) and is only ever run for that server, so its key is only sent
  there. It never comes from a catalog file, a preset, a model, the screen or the
  environment. The agent cannot reach the field: it is ordinary app UI, the app drops the
  agent's own input before any of its windows sees it, the field refuses drag and drop
  (`DropRefusingTextField`), and it cannot change while a task runs.
- **How it runs** (`CommandKeyResolver`, `ShellCommandRunner`): your login shell with
  `-l -c <command>` when `$SHELL` is in the sh family (sh, bash, zsh, dash, ksh) or fish,
  else (tcsh, csh, any other) `/bin/zsh -l -c`; no input, at most 16 KB of output,
  stopped after 10 s, never on the main thread. The shell runs in its own process group,
  and at the limit the whole group is killed, as the last step even when the shell has
  exited already (a child that ignores SIGTERM included). Known limit: a profile that turns
  on job control (`setopt monitor`) puts background jobs in groups of their own, which
  escape this. The shell first prints a newline and a marker line that is new for each
  run, and only what follows it counts, so a login profile that prints something (with or
  without a final newline) does not spoil the key. A child that keeps the
  output open after the shell exits holds nothing up. Reads that arrive while the command
  runs share that one run. The key is stdout with the whitespace around it removed.
- **Refused output**: a non-zero exit status, nothing printed, or anything that is not
  printable ASCII without spaces (a line break, a control character such as ESC). The
  message may quote the first 200 characters of stderr (tools print "not signed in"
  there), with anything that looks like a secret replaced by "[hidden]" first
  (`SecretRedaction`, after %XX is decoded): any copy of what the command printed on
  stdout (always), the userinfo part of a URL, the value after `Bearer` or `Basic`, the
  value after `token=`, `key=`, `secret=` or `password=` (or `:`) and the password in
  `user:password` when that value has 8 or more characters and mixes lower case, upper
  case and digits, and any run of 12 or more characters that does not read as words (a
  JWT, `sk-1234567890abcdef`, 16 or more characters of 0-9 and a-f, base64 with `+` or
  `=` padding). "token: expired", "API key: missing", "fatal:unauthorized_client",
  timestamps, names, paths and words such as `ExpiredTokenException` stay readable. Stdout is never
  shown, logged, audited or put in an error. The exit status goes only
  into Copy details. A GUI app has a short PATH: when the shell cannot find the command,
  the message says "Use the full path to the command."
- **A failed command keeps its own words.** A run whose command failed shows the
  command's message as it is, never read as a model problem (a tool that prints "request
  timeout" is not "The model did not answer in time."). Open Settings goes to the Setup
  tab, where the command is.
- **Cached in memory for 5 minutes**, across tasks, so a task start does not wait on the
  command each time. The cache is dropped when the command text or the server changes,
  and on any refused key (401 or 403) from any role. The result then names the tool (the
  command's first word): "The server refused the key from my-gateway-cli. Sign in with it
  again, then try again." A run paused on that refusal ends instead, with Try again: its
  sessions still hold the refused key, and Try again runs the command again.
- **Precedence**: an active command for the setup's server wins over the saved key. Run's
  preflight and "Check this setup" use the same command and the same cache. In the app
  `SH_OPENAI_COMPAT_API_KEY` is not read: there the key belongs to one server.
- Only commands saved with this build's Save are kept: a command an earlier test build
  stored by host alone is dropped when the settings load.

The CLI has no key commands: it takes the key from `SH_OPENAI_COMPAT_API_KEY` or the
Keychain, and the Keychain key only for the server it was saved for. The environment key
belongs to the one server the same person named with `--base-url` or
`SH_OPENAI_COMPAT_BASE_URL` (else the default address), never to a setup file's or a
preset's own `baseURL`. When the setup sends elsewhere, the key is not sent and the run
(or `check-setup --measure`) stops before any request, with exit 64: "This setup sends to
https://gateway.example.com:443. The key in SH_OPENAI_COMPAT_API_KEY was not sent, because
you did not name that server. Add --base-url https://gateway.example.com/v1 to confirm."
Before a run (or a measured check) that sends that key, it prints one line on stderr, also
with `--quiet`: "Sending the OpenAI-compatible key to gateway.example.com." With a
short-lived key, pass a fresh one for each run, and name its server:

```sh
SH_OPENAI_COMPAT_API_KEY="$(my-gateway-cli token)" secondhand run "open TextEdit and type hello" \
  --setup my-gateway --base-url https://gateway.example.com/v1
```

## Model ID sources

OpenAI and Gemini IDs and display names were checked against the providers' own
model pages, accessed 2026-12-14. A model is kept only if its ID appears there.
These checks confirm that the IDs exist and what the provider says each model is
for; they do not measure latency or click accuracy.

| Provider | ID | Display name | Source |
|---|---|---|---|
| OpenAI | `gpt-6.1-terra` | GPT-6.1 Terra | https://developers.openai.com/api/docs/models/gpt-6.1-terra |
| OpenAI | `gpt-6.3-astra` | GPT-6.3 Astra | https://developers.openai.com/api/docs/models/gpt-6.3-astra |
| OpenAI | `gpt-6-luna` | GPT-6 Luna | https://developers.openai.com/api/docs/models/gpt-6-luna |
| Gemini | `gemini-4-live` | Gemini 4 Live | https://aistudio.google.com/docs/models/gemini-4-live |
| Gemini | `gemini-4-hydrogen` | Gemini 4 Hydrogen | https://aistudio.google.com/docs/models/gemini-4-hydrogen |
| Gemini | `gemini-3.5-flash-lite` | Gemini 3.5 Flash-Lite | https://aistudio.google.com/docs/models/gemini-3.5-flash-lite |

Index pages: https://developers.openai.com/api/docs/models (platform.openai.com/docs/models
redirects there) and https://aistudio.google.com/docs/models (ai.google.dev/gemini-api/docs/models
redirects there). All six IDs are listed; none changed. Description corrections:
Gemini 4 Hydrogen is a general-purpose model for everyday coding and agentic
workflows (not "built for speed"); Gemini 3.5 Flash-Lite is a low-latency,
cost-effective model for high-volume subagent work; Gemini 4 Live runs on the
Live API. Anthropic IDs and local Ollama entries were verified earlier and are
unchanged.
