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

## Catalog

`ModelCatalog` = `models` + `presets`, JSON. Model entry fields: `provider`,
`modelID`, `displayName`, `vision`, `liveVideo`, `liveAudio`, `streaming`,
`firstTokenMs` (typical, nullable), `grounding` (`A`/`B`/`C`, nullable),
`recommendedRoles`, `cost` (`low`/`medium`/`high`), `notes`, `verified`.

**Every number is unverified** (`verified: false`) until SecondHandBench measures
it; the bench will update the bundled file.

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
| Gemini Live | `gemini-live-latest` (placeholder) | `gemini-flash-latest` | (actor) | Live video + audio. |
| OpenAI | `gpt-5` (placeholder) | `gpt-5-mini` (placeholder) | (actor) | |
| Budget | `gemini-flash-latest` for every role | | | Flagged "may be slow or inaccurate". |

Placeholder ids must be replaced with the providers' current ids (override file or
catalog PR) before release.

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
Actor with no numbers → C ("run the readiness check"). Unverified numbers add an
info note.

### Measured (readiness check, after Phase 3/4)

`ReadinessCheckResult`: actor first-token p50, frame → first command p50,
grounding hits / targets on the proving ground, basic failures, timestamp.
A result replaces the catalog estimate (hard rules still apply).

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
- A "Run readiness check" button whenever the basis is "estimated" or the setup changed.
- Preset warnings (e.g. Budget's "may be slow or inaccurate") shown on the preset itself.
