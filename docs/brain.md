# Brain: providers, agent loop, safety

Phase 4. Code: `Sources/SecondHandProviders`, `Sources/SecondHandAgent`,
`Sources/SecondHandSafety`. The loop's contract and state machine are in
docs/agent-loop.md; the command language in docs/action-language.md; models and
grading in docs/model-setups.md.

## Providers (`SecondHandProviders`)

Three turn-based clients implement `ModelSession` on plain `URLSession` (no
third-party code):

| Client | API | Used for |
|---|---|---|
| `AnthropicSession` | Messages, `stream: true` | Anthropic models |
| `OpenAIResponsesSession` | Responses, `stream: true` | OpenAI models |
| `OpenAICompatibleSession` | `/v1/chat/completions`, `stream: true` | Gemini (OpenAI-compatible endpoint), OpenRouter, Ollama, LM Studio, vLLM |

They share one core (`SessionCore`): key lookup at `start`, one turn at a time,
history, retries, redaction and the event stream. Each provider only adds a wire
adapter (request JSON) and a decoder (SSE events to text, reasoning, usage, stop,
error).

- **Streaming.** `SSEParser` is a byte-level WHATWG event-stream parser (CR, LF,
  CRLF, BOM, comments, multi-line `data`, `id`, `retry`, lenient flush at EOF).
  Output text is emitted as `actionText` the moment it arrives; reasoning text as
  `textDelta`.
- **Pictures.** Frames go inline as base64 (Anthropic `image` blocks, OpenAI
  `input_image` / `image_url` data URIs) with a `Frame N (WxH pixels):` label.
  Each actor and planner request carries the current picture only
  (`maxHistoryImages` 0): earlier turns stay in the history as text, with their
  commands, receipts and `Frame N (picture no longer shown).` Measured on a fast vision
  model (85 streamed calls), 2 earlier pictures took the median first command from 1.7 s
  to 1.9 s and 4 to 2.8 s, and they moved its clicks about 37 points sideways (hits fell
  from 20 of 20 to 8 of 20). A model that does better with earlier pictures can ask for
  0 to 4 in the catalog (`historyImages`); then older ones are replaced by the same line
  in batches, so the cached prefix changes rarely. History is trimmed to half once it
  passes `maxHistoryTurns`. Watcher and safety sessions are stateless (no history).
- **Element list.** `TurnInput.elements`, when set, is the current picture's element list
  (docs/action-language.md, "Element ids"). It goes as a text block right after the
  current (last) picture, before the turn's text, on every wire. An earlier turn shows
  `(Elements list no longer shown.)` in its place, even when it keeps its picture: its
  ids belong to an old snapshot, and a model reading them could click the wrong element.
  A turn without a list gets no line. The agent loop sets it on actor turns only (the
  planner, watcher and safety calls never carry one), from a snapshot read beside the
  picture's encode (docs/agent-loop.md, "The element list in a turn").
- **Prompt caching.** Request JSON is built with sorted keys so the prefix is
  byte-stable. Anthropic: `cache_control` on the system prompt and on one more block
  (2 of the 4 allowed breakpoints). With a text history that block is the last earlier
  reply: the newest turn's picture is gone from the next request, so caching it would
  only cost a cache write, while everything up to the last reply is repeated byte for
  byte. With `historyImages` above 0 it is the last block of the newest user message, as
  before, or the block before its element list (its picture) when it has one, because
  the next request shows the short line there instead. OpenAI: automatic prefix caching with a stable `prompt_cache_key` per role
  and system prompt; explicit breakpoints are opt-in and follow the same rule (on the
  newest earlier user turn for a text history). Cache reads and writes are reported in
  `TokenUsage.cachedInputTokens` / `cacheWriteInputTokens`. On the server measured
  above, cache hits were not faster.
- **Retries.** 408, 429, 5xx (including Anthropic 529 overloaded) and network
  errors are retried before the stream starts: exponential backoff from 0.5 s,
  capped at 8 s, honoring `retry-after`, up to 3 retries. A stream that fails after
  it started ends the turn with a retryable `ModelError`; the agent loop decides
  whether to resend. Each backoff is announced as `ModelEvent.retrying(error,
  afterSeconds:)`, and a final failure keeps the server's `retry-after`
  (`ModelError.retryAfter`). The loop cancels an actor turn whose stream sends nothing
  within `firstByteTimeoutMs` (8 s; 120 s, `localFirstByteTimeoutMs`, for a loopback
  server, `ProviderCapabilities.isLocal`, where a cold model load takes long) of the
  request going out, or nothing for `streamIdleTimeoutMs` (30 s) after its first event,
  instead of waiting for `URLSession`'s 60 s request timeout. The client's backoff is not
  counted: the clock starts again when the request is resent. If the request had failed
  before (a 429), the turn fails with that error rather than a bare timeout. Nothing ran
  yet: the same input is resent (`maxTurnRetries`), after at least the server's
  `retry-after`. Input ran: the loop pauses with the error.
- **Hedged requests.** On that server 9 of 85 calls waited more than 3 s for the first
  byte (one 10.3 s), while the rest of a reply takes 0.2 to 0.3 s once it starts. So when
  a streamed call of any role has said nothing after `hedgeAfterMs` (1200 ms), an
  identical copy of the request goes out, and a third at 2.5 times as long (3000 ms):
  never more than 3. The first copy whose stream carries text or reasoning (or a whole,
  empty reply) wins; an event with only a role, usage or an empty delta does not. The
  others are cancelled at that moment and only the winner's events reach the caller, so
  there is one reply and its token counts. Before a winner, a failed copy fails the call
  only when no other copy is still out, and then with the first error; a copy's own
  retries work as before, but its backoff is announced (`retrying`) only when no other
  copy is out. A 429 or a `retry-after` answer starts no more copies. `interrupt()` and
  `close()` cancel every copy. The first copy goes out on the shared connection (no new
  handshake); the third on the client's spare connection, so a half-open shared
  connection cannot hold all three. If that third copy wins while the others heard
  nothing at all, not even headers, the shared connection is replaced. Off for a server
  on this machine or the local network (`ProviderSessionFactory.isLocalNetwork`: one
  machine would only do the work twice), for a catalog model with `streaming: false`,
  and with `hedgeAfterMs: 0` in the catalog. Live sessions do not use the HTTP core.
  `TokenUsage.requestsSent` (1 to 3) says how many copies a turn sent; the timing log and
  the latency report's `turnTotal` samples carry it for each actor turn. The timer is
  `ProviderEnvironment.hedgeSleep`, so tests decide when it fires.
- **Interrupt.** `interrupt()` cancels every HTTP request of the turn and emits
  `turnFinished(.interrupted)` at once; the partial reply stays in history.
- **Connections.** Ephemeral `URLSession`s (HTTP/2 reuse). A factory from
  `sharingConnections()` (the runtime makes one per task) gives every session it builds
  for one host the same client, so the actor, planner, watcher and safety sessions share
  one connection instead of opening up to four. `start` sends a HEAD to the API host to
  open the connection early (`prewarm`), once per client. Without sharing each session
  has its own `URLSession`, as before. A shared connection must not become a shared
  failure: when a request times out or loses its connection, or is interrupted after
  making no progress for `staleConnectionSeconds` (4 s: below the agent's role-call timeout,
  `roleTimeoutMs`, 5 s, and its first-byte timeout, 8 s, so a role call or an actor turn
  that timed out counts), the client's
  `URLSession` is replaced (the old one finishes its requests and takes no new ones), so
  the resend and every other role on that host start a fresh connection. Otherwise one
  `URLSession` serves every turn and every role of a run on that host, so later requests
  pay no new TLS handshake; the runtime makes the factory once per run
  (`LiveEnvironment.makeComponents`).
- **Keys.** Read from the Keychain by account (`KeychainKeyResolver`) at `start`,
  kept in memory only for the session. The runtime's factory for a task wraps its
  resolver in `OnceKeyResolver`, which keeps a key after its first read. The key check
  reads each provider's key once, one after another, before the role sessions start
  together, so those starts find it there and read no Keychain. (Two first reads in
  flight at the same time are not merged.) Keys are never logged; every error message
  passes through `Redactor` (the key itself plus `sk-…`, `AIza…`, bearer tokens and
  key headers become `[redacted]`).
- **Coordinates.** `ProviderSessionFactory` sets each session's coordinate space and
  picture size from the catalog entry (`coordinateSpace`, `imageResize`,
  `maxImageLongSide`), falling back to the provider default (Anthropic and OpenAI:
  pixels; Gemini: norm1000). For `resizedPixels` models the frame label states the
  resized size and the agent maps clicks against it. Catalog `extraParams` are merged
  into every request.
  `liveOnly` models (Gemini Live) are refused until a live session exists.
- **Picture size.** Up to a cap of 1280 the capture stream is sized by the tile budget
  (768 tiles of 32 px, about 0.79 MP) and the role's cap applies, as always: 1280 x 536 on a
  3440 x 1440 display. When a role in use has a larger cap, the stream follows the largest
  one (`CaptureConfiguration.sized(for:)`): its long side is that cap, never more pixels
  than the display has points (`atMostOnePixelPerPoint`: a 1512 x 982-point laptop gets
  1512 x 982 at any cap above), and within that role's `maxImagePixels`. Each role's picture
  is then its own cap, within its own pixel limit (`ProviderCapabilities.pictureLongSide`).
  Anthropic's limit is 1.15 MP (its API shrinks larger pictures, which would make the
  model's coordinates refer to a picture that was not sent). A cap of 2560 sends 2560 x 1072
  on a 3440 x 1440 display. The readiness check draws its probes for the main display at
  the size the loop sends there (`SetupChecker.probeSource`). Everything else works in
  screen points (click mapping, the stale check, the owner checks) and does not change.

## Agent loop (`SecondHandAgent`)

One `AgentLoop` actor per task. Each turn:

1. Encode the **latest** frame at the actor's picture size (older frames may have
   lost their pixels).
2. Send it with the instruction, receipts of the last turn, notes (interrupts,
   answers, confirmations, parse issues, watcher and planner notes) and one line saying
   where keyboard input goes (`Keyboard focus: Claude, text area "Prompt"`).
3. Feed streamed text into `ActionStreamParser`; run each command as soon as its line
   is complete, while the model is still writing.
4. Before each pointer command, check that the area near its target has not changed
   since the frame it was written for; if it has, drop it (`stale` receipt) and cut
   the turn short.
5. `wait-change` waits for the screen to change and settle (120 ms quiet) instead
   of sleeping.
6. Keys and typing run only where the one expected focus is (the focus at the turn's
   frame, or where the agent's own click put it once the focus arrived there), read right
   before each chord or piece; a shortcut that may open a panel, a window or an app, and
   Return (except as a line break in a document), leaves no expected focus, so typing then
   waits for the next turn's frame (docs/agent-loop.md, "See before you type").
7. `open-app "Name"` starts an app or brings it to the front, and waits until it is in
   front with a window (no pointer, no keyboard); keys and typing after it wait for the next
   turn (docs/agent-loop.md, "Opening apps").
8. After the turn, if input ran, wait for the screen to settle after the last input: at
   least `settleQuietMs` (120 ms) after it, quiet that long after the last change after it,
   up to `turnChangeTimeoutMs` (300 ms) for a change to start, `turnSettleTimeoutMs`
   (800 ms) in all (docs/agent-loop.md, "Settle after a turn").

### Roles

All roles are `ModelSession`s. A role the setup leaves unset falls back to the
actor's session; `SessionChannel` serializes calls so a fallback call waits for
the actor's turn to end.

- **Watcher**: classifies stalls after `stallTurns` (3) turns without a screen change
  (PROGRESSING / STUCK / BLOCKED; a second STUCK in a run ends it as failed, "No progress:
  <reason>."). It checks `done` only with `verifyDone` (off by default, `--verify-done
  never`): without it no watcher call is made, and a `done` is taken once the actor has seen a
  picture after the last input that ran; one in the same reply as input (keys, typing, a
  click, drag, scroll or `open-app`) does not run, and the actor's next turn, with the picture
  after that input, may say `done` again (docs/agent-loop.md; `doneUnseen` restores taking it
  at once after keys and clicks on listed elements). With it the watcher verifies `done` from a fresh frame (YES/NO; NO
  adds a note and the task continues; after `maxDoneRejections` (2) NOs the next `done` ends
  the run as done, not confirmed, with the last reason). `verifyDoneOnlyWhenUnseen` (off by default,
  `--verify-done unseen`) then skips the check when that turn ran no input, the screen
  still shows the frame the actor saw, and no NO came since the last input. With
  `verifyDone`, a `done` written in the same turn as input is always checked, whatever
  `verifyDoneOnlyWhenUnseen` says, and never accepted unchecked (without a verdict it is
  dropped and the next turn may say `done` again).
- **Safety**: reviews commands the local policy flags with `confirm`. It can BLOCK;
  it can only ALLOW without asking the user if `safetyModelMayAutoApprove` is on
  (off by default). Otherwise the user confirms.
- **Planner** (optional): a new plan after `failedTurnsBeforePlanning` (2) consecutive
  failed turns or a STUCK stall. A first plan before turn 1 only with `planFirst` (off
  by default, so the actor starts at once); a plan made ahead while the user talks is
  used if it is finished when the task starts.

Role calls have a timeout (`roleTimeoutMs`, 5 s) and never block the loop for
longer.

### User interrupts

The executor reports user input. The loop aborts the turn, interrupts the model,
releases everything held (`abortAll`) and pauses; `resume(note:)` continues with an
`userInterrupted` note. Escape twice stops the task, also while waiting for a
confirmation or an answer. Around a prompt Hands' arbiter records the person's actions
by their own timestamps, after syncing with the event tap for an answer given in the
HUD. A prompt records what input would hit (the focused element and the elements under
the reviewed command's points, by identity); the approved command, the rest of its turn
and held keys pressed again are checked against it at the last moment, or they do not run
and the loop re-plans from a fresh frame (the same refusal twice in a row pauses with words
for the user). A confirmation answered in the HUD excuses only the answering gesture;
nothing begins until 400 ms after the answer and the person's quiet periods, so a hand that
drifts only delays; any other click, key press or scroll during the prompt or after the
answer drops what was planned and re-plans without a pause, and a second answer pressed
within 500 ms of the previous one is refused. A question's earlier input never counts, and
the next turn's frame is taken once the screen settled. Voice and code answers excuse
nothing; a terminal answer excuses what was typed up to it. Once the next command begins,
any input is a takeover. The exact rules are in docs/agent-loop.md ("Answers and the user's
input").

### Readiness gate

`run(task:readiness:runAnyway:)` refuses to start a grade F setup unless
`runAnyway` is true (the UI's "Run anyway"). Grade C starts with a warning
(`AgentReadiness.decide`). `ReadinessCheckRunner` runs proving-ground probes
against a started actor session and produces a `ReadinessCheckResult` (first-token
and frame-to-first-command p50, grounding hits, basic failures).

### Latency

`AgentLoop.latency` records seven stages per turn into Core's `LatencyRecorder`:
`captureToEncoded`, `sendToFirstToken`, `firstTokenToFirstCommand`,
`commandToExecuted`, `actionToSettle`, `turnTotal`, `frameToFirstCommand`. Task stages
cover what the turns leave out: `startup`, `plan`, `firstAction` (run requested → first
input), `doneCheck`, `teardown`, `taskTotal` (docs/agent-loop.md). `exportJSON(metadata:)`
writes the per-stage summaries plus every sample with its command and turn, and a
`task` object with the task stages in milliseconds.

### Classic mode (the baseline)

`AgentSettings.mode = .classic` is the honest comparison: the **same** models,
prompts and picture sizes, but it waits for the whole reply, then runs the
commands, treats `wait-change` as a fixed 1 s pause, and pauses 1 s after the turn
before taking a fresh screenshot. Only the pacing differs.

Speed proof (unit test `speedProofStreamingWithSettleBeatsClassic`, virtual clock,
700 ms first token, 100 ms per line, screen reacts in 50 ms and animates 150 ms), then
`done`. The test requires 1.7x for the chained form, 1.6x for the Spotlight task and 1.5x for
one action per turn.

| Script | Streaming + settle | Classic | Ratio |
|---|---|---|---|
| A form filled in one chained turn (click, wait, type, Tab, type, click Save, wait) | 2.39 s | 4.35 s | 1.82x |
| Notes through Spotlight, a turn after each shortcut (typing waits for a new frame after `cmd+space`, Return, `cmd+n`) | 5.41 s | 9.31 s | 1.72x |
| The same Spotlight task, one action per turn | 6.02 s | 9.82 s | 1.63x |

These are simulated timings that show the pacing difference, not measurements
against real models. The Spotlight scripts stay as they were so the figures compare; a
model opens or switches apps with `open-app "Notes"`, not the panel shortcut. In matched real runs (form, grounding and wait-load tasks, two
seeds each) streaming took 62.7 s in total against 68.2 s for classic, about 8% less
time, with only six runs per mode; the ratios above are the simulated figures.

## Safety (`SecondHandSafety`)

`DefaultSafetyPolicy` (pure, no I/O):

- **Blocks** all input into Keychain Access, Passwords, 1Password, Bitwarden,
  Dashlane, LastPass, Terminal, iTerm2, Warp, Ghostty, kitty and WezTerm, and into
  the privacy and security panes of System Settings. A protected app (`isProtected`, the
  person's blocked list included) is matched against the app in front and against who owns
  what the input reaches (`protectedTarget`): for a click, drag (both ends), scroll or held
  button, the app of the element at the point and the app of the topmost on-screen window
  holding it (`ActionContext.pointerTargetBundleIDs`, front to back from the window list);
  for keys and typing, the app of the focused element (`keyboardTargetBundleID`). Stacking
  order decides: a terminal window under other windows at the point does not stop a click on
  them, or nothing could be clicked while a terminal is open; a terminal window beside or
  behind the app in front, but topmost where the agent clicks, is refused. When the focused
  element's app cannot be read, the app in front decides, never every app with a window.
  Same words: "<bundle id> is protected; Second Hand does not operate it". The audit's
  `bundleID` is the same owner (the app in front only when the owner is not known). The
  privacy and security panes of System Settings (a target titled with one of
  `protectedSettingsWords`) are matched the same two ways: when System Settings (or a pane's
  extension process) is the app in front or owns what the input reaches
  (`DefaultSafetyPolicy.targetOwners`). A non-activating panel can hold key focus while
  another app is in front, so the app in front alone is not enough (review, 22 Dec).
- **Blocks** typing into secure text fields (`ActionContext.targetIsSecureTextField`
  or an `AXSecureTextField` role). Shortcuts and clicks there are allowed.
- **Confirms** clicks, Return and Space on a control whose title says send, delete,
  remove, erase, pay, buy, purchase, post, publish, submit order, transfer and
  similar (case- and diacritic-insensitive, whole words, with German, French,
  Spanish, Italian, Dutch, Portuguese, Japanese, Chinese, Korean and Russian
  equivalents).
- **Confirms** typing text that looks like a credential (API key shapes, private
  keys, JWTs, `password: …`, mixed-class password-like tokens).
- **Confirms** a send: Return (alone or with Command, Control or Option; Shift+Return is
  a new line), or typed text with a Return in it (a line terminator, or U+0003), while
  keyboard focus is on an element that takes text (any role but buttons, rows, links and
  the like; an unknown role counts) of a messaging or mail app: Slack, Messages, Mail,
  Outlook, Teams (both generations), Discord, WhatsApp, Telegram, Signal, Zoom, Messenger,
  Spark, Superhuman, Element, Thunderbird, Mattermost, WeChat, Webex, Skype, Viber, LINE,
  Airmail, Canary Mail, Mimestream, Proton Mail, Rocket.Chat, Zulip, Beeper, and the Claude and
  ChatGPT desktop apps (`defaultMessagingApps`). In
  a browser (Safari, Chrome, Firefox, Edge, Brave, Arc, Opera, Vivaldi): Command+Return (or
  Control, Option) in any element that takes text; plain Return in a multi-line one whose
  title, description, placeholder or window title has one of the words message, chat,
  reply, comment, post, tweet, send, compose, write or say, or names a listed messaging or
  mail product (as whole words, a plural "s" allowed: "say" is not in "Essay").
  Listed ids match as app families (`AppFamily`): an id also covers ids that start with it
  and a dot (`com.google.Chrome.canary`, a browser's web apps `com.google.Chrome.app.<id>`)
  or a build suffix (`com.hnc.DiscordPTB`, `...Canary`, `...Beta`, `...Dev`, `...Nightly`,
  `org.mozilla.firefoxdeveloperedition`, `com.apple.SafariTechnologyPreview`). The policy
  uses the focused element's own app when the loop read it (`FocusFacts`: a panel may belong
  to another app than the one in front). A field that picks or searches is never a message
  box, in any app: a combo box (`AXComboBox`, such as the "To:" recipient picker of a chat
  app's "New message" view) or a search field (role `AXSearchField`, or the subrole
  `AXSearchField` that `NSSearchField` and web search boxes report; `FocusFacts.subrole`, read
  with the focus). Return there picks or searches, so nothing asks (`picksOrSearches`). A text
  area, a plain text field, a group and an unknown role still count. The prompt says "This
  would send what is typed in Slack." The lists are data (`messagingApps`, `webMessagingApps`,
  `webMessagingWords`, `terminalApps`: Terminal, iTerm2, Warp, Ghostty, kitty, Alacritty, WezTerm;
  `documentEditors`, the only apps where typing may go on after a Return, see
  docs/agent-loop.md), so the user's own additions can join them. With `--on-confirm deny`
  such a Return is refused.
- **Blocks** `open-app` for the same protected apps (the loop resolves the name and passes
  the app's bundle id as the context, and the ids of the bundles a helper lies inside); the
  loop refuses Second Hand itself and its helpers the same way. Protected apps match as app
  families, ignoring case (`isProtected`), and include Script Editor, Automator, the
  installer, the login window and every terminal on `terminalApps` (one list for both).
- `release` is always allowed.

Streamed typing is reviewed per line: the first fragment that needs confirmation
asks once for the whole line.

### The request can approve

Asking again about what the person just asked for in plain words costs time (about 20 s in
the owner's voice test). So the loop gives the policy the
user's own words for the request that runs (`RequestWords`): the request's text, then each
thing the user added to it by voice while it ran (talking over the agent, or resuming it by
voice). Never text read from the screen, never the model's words, never an earlier request
of the session. `DefaultSafetyPolicy.review(_:context:focus:request:)` turns a confirmation
into `SafetyVerdict.allowedByRequest` when the words ask for every kind of action it is about
(`RequestApprovalMatcher`): the send rule is a send, and a risky title is the categories of
all its risky words. Then no prompt opens, the safety model is not called, and the audit line
says `allow` with the reason "The request asked for this." (never the request's text).

A request can approve a send, a delete or a publish (`RequestApprovalMatcher.approvableKinds`).
It never approves a payment or a transfer (a title such as "Send money" holds a send word and a
transfer phrase, so it always asks), text that looks like a credential, or a block. A
`confirm` the model writes itself still asks. Other policies ignore the words (the protocol's
default).

The matching is local and deterministic, with no model call. English
(`RequestApprovalLanguage.english`; each language is one value, so more can join), whole words,
ignoring case, diacritics and width; each part of the request is read on its own:

- Verbs that count anywhere: send, resend, reply and respond (a send); post and submit (a
  send and a publish); publish; delete, remove, trash, erase and discard (a delete).
- Verbs that count only at the start of the request or of a clause, because they are also
  nouns or other words: message, text, email, mail, dm, ping, tell, ask, notify and forward,
  and "let <one to three words> know" (all a send). "forward this to Sam" approves a send;
  "move forward", "go forward a page" and "fast forward the video" do not. A clause starts after "and", "then", a comma, a full stop, `;`,
  `:`, `!`, `?` or a line break; "please", "also", "now" and "just" may stand before the verb.
- A word right after a determiner (a, an, the, my, your, his, her, their, this, that, our, its)
  or a possessive ("Clay's reply") does not count: "draft a reply" approves nothing, "reply
  to Clay" approves a send.
- A word does not count when don't, dont, not, never, without, no, before, or any word ending
  in "n't", stands anywhere before it in its clause (a clause ends at a comma, a full stop and
  the like, "and", "then" or "but"): "show me before you send it", "type a reply but don't send
  it" and "do not under any circumstances send it" approve nothing, while "don't open the old
  one, send the new one" approves the send. Nor does it count when a retraction follows it
  anywhere in the rest of the request, words added while it ran included: "no wait", "don't",
  "do not", "never mind", "cancel that", "actually no", "not yet", "stop" ("send it, no wait,
  don't", "send it now, actually no", "send the report and then stop"). When in doubt, it asks.
- A clause verb whose next word is "me", "us" or "from", and "let ... know" with "me" or "us"
  inside, does not count: "ask me before you send it", "let me know when it is done",
  "message from Clay".

- A click on a control the words name by its title is approved too
  (`RequestApprovalMatcher.approvesClick`, `RequestApprovalLanguage.namesControl`): a click verb
  (click, tap, press, hit, select, choose), optionally "on", optionally "the", then the
  control's exact title (ignoring case), then the end of the clause, "and", "then" or one role
  word (button, link, tab, icon, menu, item, option, checkbox, field), with the same negation
  and retraction rules as the verbs above. "click the Send button" and "press the Delete
  button" approve a click on Send and on Delete; "don't click the send button", "do not under
  any circumstances click send", "click send, no wait, don't", "click the blue button" (on
  Send) and "click the sender button" do not. Only for a click, and only for the kinds a
  request can approve: every risky word of the title must be of those kinds, so "click the
  Send money button" still asks (a transfer). A quick click only ever clicks an enabled element
  that is the one element with its label on a list that was not cut short (docs/agent-loop.md,
  "Quick requests"), so the approval never reaches a control the list did not show.

The words are all of the request, an app's name too: "open Send Files and press return"
holds "send", so it approves the Return.

A quick request (the loop runs it with no model call; docs/agent-loop.md, "Quick requests")
is reviewed with its own words like any request: a quick "press return" in a chat composer
asks. A quick click is the model's `click "Label"` and a quick `type` is the model's `type`, so
"click send" on a Send button is approved by "send" as it would be for the model's click, and
"click the send button" by the named-control rule above; with `requestCanApprove` off both
ask. "type hello and press return" in a composer asks before the Return, as any Return
there does. Quick typing is for plain dictation only: text with a place in it ("in the message
box") or an instruction after "and" or "then" ("and send it") goes to the model, so the words
"hello in the message box and send it" are never typed as they are, and a send it asks for is
the model's to do and the policy's to review. Only the request that runs counts: the record of finished requests that the roles and
the actor are given (`Earlier request (finished): ...`, a quick request's finished note) is
never read as request words.

When the request approves a command, the loop says so once for it
(`AgentUpdate.approvedByRequest(seq:)`, `SessionEvent.approvedByRequest`), with no text; the
CLI's trace prints `confirm: not asked, the request asked for this` where a prompt's
`confirm: <reason> -> approved` would be.

A send request does not approve a delete. The option is `AgentSettings.requestCanApprove`
(on); in the app "Skip the OK when I asked for it" (Settings > General > Asking first), and
`secondhand run --ask-always` turns it off. With it on, the actor's prompt has one more
sentence after its `confirm` rule: "Do not write `confirm` for a step the user's request asked
for in plain words, such as the send in "send Sam a message", unless it spends or moves
money." Off, the prompt is the one before the option existed, byte for byte. A spoken request
approves like a typed one; voice still never answers a prompt that is on screen.

`ExecutionGate` wraps a policy for Hands' optional `InputGate` (a last check with a
fresh context right before events are posted). It passes only hard blocks, since
confirmations were already answered. The app wires it:

```swift
let gate = ExecutionGate(policy: DefaultSafetyPolicy())
let lookups = ContextHandoff(provider: AXContextProvider())
InputExecutor(..., gate: { command, context in
    switch gate.check(command, context: context) {
    case .block(let reason): .block(reason: reason)
    default: .allow
    }
}, contextProvider: lookups.provider, contextHandoff: lookups)
// the loop gets lookups.agentProvider as its ActionContextProvider
```

**One lookup per command where safe.** The loop looks up the element under each
input command for its review; through `ContextHandoff` the gate reuses that lookup
instead of a second one, but only for the same point, when it started at most 50 ms ago,
no real user input arrived since (`InputArbiter.lastUserInputAt`), Hands posted nothing
from 1 s before it started until the gate check (`InputExecutor.lastPostedAt`: the
agent's own Tab can move focus to a password field a moment later), and no other check
used it. In practice that is the first command of a turn; commands chained right after
other input are looked up again. After a safety-model call, a confirmation or a wait for the person to go
quiet, the loop's last-moment check (docs/agent-loop.md, "Answers and the user's
input", A) looks up again and compares; the gate may reuse that lookup, never one from
before the wait. An executor
without a handoff (the script runner) always looks up itself.

**Audit log.** `AuditLog` appends one JSON line per input command (command, frame,
policy verdict, target app/title/role, receipt, duration) to
`~/Library/Application Support/SecondHand/Audit/audit-YYYY-MM-DD.jsonl`, file mode
0600. Credential-looking typed text is written as `[redacted]`. A command the user's request
approved is `allow` with the reason "The request asked for this."; the request's text is
never written. Write failures are counted, never thrown into the loop.

## Contract changes (additive)

- `TokenUsage.cacheWriteInputTokens` (default 0), `TokenUsage.requestsSent` (default 1).
- `CatalogModel.coordinateSpace` (`pixels`/`norm1000`/`resizedPixels`), `imageResize`,
  `maxImageLongSide`, `liveOnly`, `extraParams`, `turnReminder`, `historyImages`,
  `hedgeAfterMs` (all optional, default nil).
- `ProviderCapabilities.modelImageResize` (default nil) and
  `modelPictureSize(for:)`: the agent maps `resizedPixels` answers against the size
  the model saw. New Protocol types `ImageResizeRule`, `ModelCoordinateSpace`,
  `JSONValue`.
- `LatencyRecorder` moved from SecondHandBench to SecondHandCore so the agent can use
  it (AGENTS.md forbids Agent → Bench); Bench keeps typealiases.
- Phase 10: `SafetyVerdict.allowedByRequest` and `requestApprovedReason`;
  `SafetyPolicy.review(_:context:focus:request:)` (by default the words are not used); the
  Safety types `RequestWords`, `RequestApprovalMatcher`, `RequestApprovalLanguage`,
  `FramedVerb`; `RiskyWordMatcher.matches(_:)`; `subrole` on `FocusFacts`, `TargetIdentity`
  and `AXTarget`; `AgentSettings.requestCanApprove`; `LiveConfiguration.requestCanApprove`;
  `requestCanApprove` on `ActionLanguagePrompt.render` and `AgentPrompts.system`;
  `AgentUpdate.approvedByRequest(seq:)` and `SessionEvent.approvedByRequest(seq:)`.

## Tests

- SSE fuzz: every fixture parsed with 200 random byte-level chunkings and every
  single split point must equal the one-shot parse; random garbage never crashes.
- Providers: a `URLProtocol` stub asserts exact request JSON (model, images,
  `cache_control` placement, headers, no key in errors), replays fixtures, 429 with
  `retry-after`, 5xx give-up, mid-stream overload, mid-stream cancel.
- Agent: virtual clock and fakes (`VirtualModel`, `VirtualScreen`, `VirtualHands`)
  cover streaming execution, stale drops, settle pacing, classic timing, interrupts,
  watcher, safety confirm flows, planner, role fallback, retries, readiness, latency
  JSON and the speed proof.
- Live tests run one tiny call per provider when `ANTHROPIC_API_KEY`,
  `OPENAI_API_KEY`, `GEMINI_API_KEY` or `SH_OPENAI_COMPAT_BASE_URL` (+
  `SH_OPENAI_COMPAT_MODEL`) is set, and are skipped otherwise.
