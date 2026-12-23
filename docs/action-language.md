# Action language, v1.0

The text language a model writes to drive the Mac. One command per line. Each
line runs as soon as its newline arrives, while the model keeps writing.

Implementation: AST in `SecondHandCore` (`Command`, `ParsedCommand`), parser and
serializer in `SecondHandProtocol` (`ActionStreamParser`, `Command.line`),
model-facing prompt in `Sources/SecondHandProtocol/Resources/action-language-prompt.md`.

## Design goals

1. **Short.** Few tokens per action: `click 412,88` not JSON.
2. **Easy for any model.** Plain words, one shape per command, no nesting.
3. **Streamable.** Line = unit of execution. No command needs a later line.
4. **Tolerant.** Never throws. Bad lines become `ParseIssue`s and are skipped.
5. **Grounded.** Every command is bound to the frame it was written against.

## Lines

- A line ends at `\n`. A trailing `\r` is dropped (CRLF is fine).
- Leading spaces/tabs are ignored. Keywords are case-insensitive (`Click` = `click`).
- One leading list marker is ignored: `- `, `* `, `+ `, `> `, `1. `, `1) `.
- Blank lines, lines starting with `#`, and code-fence lines (```` ``` ````, `~~~`, with
  any info string) are ignored silently. Commands inside fences parse normally.
- A trailing comment ` # ...` is allowed after any command except `key` (where `#`
  is a key).
- Any other line whose first word is not a keyword is prose: it yields a
  `ParseIssue(kind: .notACommand)` and nothing runs. So models may think aloud, but
  a prose line must not start with a command word.
- A keyword with arguments that do not parse yields `.invalidArguments` and nothing
  runs. The parser never guesses text arguments: `type hello` (no quotes) is rejected.
- Lines over `maxLineBytes` (64 KiB) are dropped with `.lineTooLong`, except `type`
  lines, which are never dropped.
- A `frame <id>` line may go on with one more command: `frame 3 click 5,5` means the
  same as the two lines `frame 3` and `click 5,5`, with the same sequence numbers and
  bindings (source lines `frame 3` and `click 5,5`; a list marker stays with the frame
  part). The command cannot be another `frame`. If it has bad arguments, the frame still
  binds and the command is an `.invalidArguments` issue, as on two lines. Text after the
  id that is not a command is an error and binds nothing, as before.

## Values

| Value | Syntax | Notes |
|---|---|---|
| point | `x,y` | Integers. Spaces after the comma are fine, `(x,y)` is fine. A missing comma (`x y`) and decimals are accepted with a `.repaired` issue (decimals round). |
| string | `"..."` | JSON escapes: `\" \\ \/ \b \f \n \r \t \uXXXX` (surrogate pairs combine). Unknown escapes such as `\U` are kept literally (`C:\Users` survives). An unterminated string runs to end of line (`.repaired`). |
| duration | `500`, `500ms`, `1.5s` | Milliseconds unless suffixed `s`. |
| frame id | `12` or `f12` | Unsigned integer, as shown to the model. |
| element id | `e7` | `e` and an integer of 1 or more (any case), as listed in the turn's element list. `e0`, `e-3`, `ex` are rejected. |
| element label | `"Save"` | A string as above, naming a listed element by its label. Unterminated or blank labels are rejected (a click must name exactly what it means). |

### Coordinates

Default space `pixels`: integer pixels of **the picture the model was sent**
(`EncodedFrame.pixelSize`), origin top-left. A session may use `norm1000` instead:
0...1000 on both axes regardless of picture size. The parser keeps numbers raw and
does not know the space. `CoordinateMapper` (Core) turns them into global screen
points using the frame's `DisplayGeometry` (display origin across displays, size in
points, backing scale) and the picture size:

```
screen.x = display.minX + x * display.width  / extent.width
screen.y = display.minY + y * display.height / extent.height
extent   = pictureSize (pixels) | 1000x1000 (norm1000)
```

The result is clamped onto the display (the far edge maps to its last physical
pixel). Lengths (circle radius, box size) scale the same way.

### Element clicks

A turn may come with an element list for its picture: the controls of the front window
that can be clicked, read from Accessibility (docs/hands.md, "The element list"). The
model clicks one by its label instead of aiming at pixels:

```
Elements in Calculator (click by label, e.g. click "All Clear"):
button "All Clear" 477,472
button "4" 477,551
e9 button "" 640,472
e31 link "Edit" 400,300
e35 link "Edit" 400,340
button "Delete" 640,551 disabled
More elements exist; use coordinates for them.
```

Each line is a one-word role (`button`, `link`, `field`, `search` for a search field,
`checkbox`, `radio`, `tab`, `popup`, `menu`, `item`, `slider`, `row`), the label in quotes
and the center in the session's coordinates. A line starts with its id only where the label
cannot name the element: the label is empty, longer than 40 characters, or shared with
another listed element. The header's example is the first line without an id (`click by id,
e.g. click e1` when every line has one). A disabled element ends with `disabled`. The last
line appears only when the list was cut short; a cut keeps the focused element, places to type
and the window's controls first, and drops rows and long lists' content first
(docs/hands.md, "When the list is cut"). Elements whose center is off the picture are
not listed and share no label. Ids are stable inside one list only: an earlier turn's
list is replaced by `(Elements list no longer shown.)`. Live, fast models often wrote the
wrong id for the label they meant (e16, "2", for "6"); with labels the loop does the lookup.

`click "Label"`, `double-click "Label"`, `right-click "Label"` (and the other click
aliases) click the center of the listed element with that label; `click eN` clicks
element N, and `click eN "Label"` names both. The target takes the place of the point;
button and count options follow as usual (`click "Save" right`, `click e3 x2`). `at` is
not accepted with a target. The parser yields `Command.clickElement(target, button:,
count:)` with an `ElementTarget` (`.id`, `.label`, `.idAndLabel`), a `.pointer` command with
no `anchor`.

The agent loop picks the element from the list sent with the frame the command is bound
to (`ElementListText.pick`; the newest list unless a `frame` line names an older picture,
whose list counts only while the loop keeps it, the newest 4), finds it again right before
it clicks (`ElementSource.locate`), turns the command into a `click x,y` at its center
(`Command.resolved(at:)`), and reviews and runs that (docs/agent-loop.md, "The element list
in a turn"). Labels compare trimmed, with runs of whitespace as one space, without case,
and with `…` and `...` the same (`ElementLabel.key`, the one rule for the list's "shared"
and for the pick); no prefix or fuzzy matching. Only listed elements count.

- A label one listed element has: that element (a "label-checked" click).
- A label no listed element has: not run, `not run: no element is labelled "6"; you now see
  the newest screen. Pick it from the new list.`
- A label several listed elements have: not run, `not run: "Edit" is the label of e31, e35;
  click one by id from the new list.`
- An id with a label: that element when its label matches (label-checked); otherwise the
  one element with that label, and the receipt says so (`#3 ok: clicked "6" (e13, not
  e16)`); otherwise not run, as for the label alone.
- A bare id: only if its line showed its id; otherwise `not run: e5 is not an id in the
  newest list; click by label.` An id the list does not hold: `not run: e9 is not in the
  element list; ...`. A click by a bare id is not label-checked.

When the picked element is gone, disabled, covered or off screen, nothing is clicked and
the receipt names it by label or id (`not run: "4" is gone; you now see the newest screen.
Pick it from the new list.`). Whenever a click on a listed element is not run, the rest of
the turn is held back, like after a stale click. Hands never posts an element click
itself: one that reaches it as written is refused (`unsupported: the agent loop clicks a
listed element at the point it finds`), since it has no point.

## Commands

`[...]` optional, `a|b` alternatives. Canonical form is what the serializer writes.

| Command | Meaning |
|---|---|
| `frame <id> [command]` | Bind following commands to frame `id`. Before any `frame` line, commands bind to the parser's `initialFrame` (the agent sets it to the frame sent with the turn). One command may follow on the same line (Lines, above). |
| `move x,y [instant\|fast\|smooth]` | Move the pointer. No speed: executor default. |
| `click [x,y \| "Label" \| eN \| eN "Label"] [left\|right\|middle] [xN]` | Click; `xN` = click count 1...10 (`x2` double). No point: click where the pointer is. `"Label"`, `eN`: the center of that element of the turn's element list (Element clicks, above). Options in any order; `at x,y` also accepted. Aliases: `double-click`, `triple-click`, `right-click` (also `doubleclick`, `dclick`, `rightclick`, `rclick`). |
| `drag x,y -> x,y` | Left-button drag. `->`, `→` or `to`, or nothing between points. |
| `scroll dy[,dx] [at x,y]` | Wheel notches. Positive `dy` scrolls down (reveals content below), positive `dx` right. Also `scroll up\|down\|left\|right [n]` (default 3). No `at`: under the pointer. |
| `type "text"` | Type the text. Streams (below). Trailing text after the closing quote is ignored (`.repaired`), never rejected, so streaming and whole-line parsing always agree. |
| `key chord [chord...]` | Press chords in order. Alias `press`. |
| `hold <key>` / `hold mouse [button]` | Press and keep down. |
| `release <key>` / `release mouse [button]` / `release all` | Let go. |
| `wait <ms>` | Fixed pause. Prefer `wait-change`. Agent caps it (default 10 s). |
| `wait-change [timeout]` | Wait until the screen changes and then settles, or the timeout (agent default 3 s). Aliases `waitchange`, `wait_change`. |
| `say "text"` | Message to the user (shown and/or spoken). |
| `ask "question"` | Pause until the user answers; the answer comes back next turn. |
| `confirm "reason" [x,y]` | The user must approve with a real keypress before the next command runs. Optional point shows what is being approved. |
| `done ["summary"]` | Task finished. No summary = empty. |
| `point x,y ["label"]` | Overlay: pointer marker. |
| `circle x,y,r` | Overlay: circle, radius in coordinate units. |
| `arrow x,y -> x,y` | Overlay: arrow. |
| `box x,y,w,h` | Overlay: rectangle. Alias `rect`. |
| `label x,y "text"` | Overlay: text callout. |
| `clear` | Overlay: remove all drawings. |
| `open-app "Name"` | Start the named app, or bring it to the front if it runs (below). |

Overlay commands never click.

`open-app "Name"` starts the named app, or brings it to the front if it runs. It uses no
pointer and no keyboard.

- Name is an installed app's display name or bundle name, matched exactly ignoring case,
  or its bundle id. Paths, URLs and documents are not accepted. Anything after the
  closing quote is an error.
- `open-app` brings a running app to the front wherever it is, but starts an app only from
  an Applications folder, and never one that was downloaded and not yet opened by the
  person.
- It waits until the app is in front with a window, up to 5 seconds. Afterwards, in the
  same turn, shortcuts run, typing runs only into an element that takes it, and Return,
  Enter, Space and Escape wait for the next frame (nobody has seen that focus yet).
- Protected apps and Second Hand itself are refused.
- To open or switch to an app, use `open-app`, not the panel shortcut or the Dock. When
  opening the app is the whole request, the model writes `done` in the same reply (the
  prompt says so): the agent checks that the app came to the front.
- A request that is only opening an app, pressing a key or scrolling ("open Slack", "press
  command k", "scroll down", or a short chain of them) is not sent to the model at all: the
  agent writes these same commands itself and runs them the same way (docs/agent-loop.md,
  "Quick requests").

Rules the agent applies to keys and typing (the language itself is unchanged):

- Typing and key presses go to the element with keyboard focus. Each turn names it
  (`Keyboard focus: …`). A `type` or `key` runs only where the focus is the one the agent
  expects: the one at the turn's frame, where its own click or Tab put it, or where a
  Return, a shortcut or `open-app` of the same turn left it (below), in the app in front;
  otherwise it does not run (`Focus moved, so I looked again.`) and the next turn starts
  from a fresh frame.
- After Return, Enter, Space or Escape the turn goes on while the focus stays in the same
  app and window (a sheet or dialog that appeared is another window).
- After a shortcut with Command (Command-N, -L, -T, -F and so on) the turn goes on in the
  same app, in a new window, tab or sheet too, once the focus has settled: typing only into
  an element that takes it, and Return, Enter, Space or Escape only after text was typed or
  pasted there, or in a text field or text area. Shortcuts the system or another app
  handles (Command-Space, Command-Tab, Quit, Hide, Minimize, the screenshot tools) end the
  keyboard part of the turn, as do function keys and shortcuts with Control or Option but
  not Command.
- Command or Option arrows, Delete, Forward Delete, Home, End, Page Up, Page Down, Space
  and the edit shortcuts run in place only in a field that takes text; elsewhere they act,
  and then the rules above apply (Delete and the others without Command end the keyboard
  part of the turn).
- In `type`, `\n`, `\r`, `\r\n`, U+000B, U+000C, U+0085, U+2028, U+2029 and U+0003 are
  Return, and `\t` is Tab.
- `type` never types other control characters (below U+0020 except Tab, and U+007F); such
  a command is refused.
- A `done` is taken only when the model has seen a picture taken after the last input that
  ran. A `done` in the same reply as any input that ran (keys, typing, clicks of any kind,
  drags, scrolls, moves, held or released buttons, `open-app`) does not run (`not run: you
  have not seen the result of your actions yet; look at the new picture and write done if it
  shows the task is complete, or correct it.`), so the next turn, with the picture after it,
  may say `done`. Live, with `done` taken at once, 2 of 7 keyboard-only runs and 3 of 6
  element-click runs reported done with a wrong result. A `done` with no input in its turn
  is taken at once, and so is one whose turn's only input was `open-app` that came to the
  front (the agent saw the app in front: no extra turn just to say `done`); after an
  `open-app` that failed, or with any other input in the turn, it waits. `doneUnseen`
  (`--done-unseen`, for measurement) restores the earlier
  rule: taken at once unless input by coordinates ran in the turn; faster by one model
  call, but a wrong result can be reported as done. With the watcher's check turned on
  (`--verify-done always|unseen`), a `done` in the same turn as any input is checked
  against the screen before it is accepted.
- A line that looks like a command but does not parse (`invalidArguments`, `lineTooLong`)
  stops the rest of the turn: nothing after it runs, a `done` after it is not taken, and
  what ran before it stands (docs/agent-loop.md, "A line that does not parse"). Commands are
  written in lower case: a line whose keyword is not all lower case (`Click "=" to see the
  total.`, `Wait for the page to load.`) and does not parse is prose (`notACommand`) and
  never stops a turn; one that parses in full (`Click e12`) is a command, as before.
- In a messaging or mail app, and in a browser's message box, Return asks the user first.

### Keys

A chord is `mod+mod+key`. Modifiers (canonical order `cmd+ctrl+opt+shift+fn`):
`cmd` (`command`, `meta`, `super`, `⌘`), `ctrl` (`control`, `ctl`, `⌃`),
`opt` (`option`, `alt`, `⌥`), `shift` (`⇧`), `fn`.

Named keys: `return` (`enter`), `tab`, `space`, `delete` (`backspace`, `del`),
`forwarddelete`, `escape` (`esc`), `left` `right` `up` `down`, `home`, `end`,
`pageup` (`pgup`), `pagedown` (`pgdn`), `capslock`, `f1`...`f20`, and the
modifiers themselves (`key shift` taps shift, `hold cmd` holds it).

Any other single character is a character key, lowercased (`cmd+T` = `cmd+t`;
use `shift` explicitly). Spelled names: `plus` (`+`), `minus`, `hash`, `comma`.
`cmd++` and a bare `+` also mean the plus key.

## Streaming

`ActionStreamParser.feed(_:) -> [ParsedCommand]` takes any chunking of the text,
including chunks that split a multi-byte character or a CRLF. `finish()` flushes
the last line if it has no newline. Guarantee (property-tested): the commands and
issues are identical for every chunking.

**Instant typing** (default on): once a partial line reads `type "`, the parser
emits `.typeDelta(fragment)` commands with every fully decoded character as it
arrives (an escape split across chunks is held back until complete, as is a
trailing `\r`). When the line closes, any remainder comes as one more
`.typeDelta`, then the final `.type(fullText)` with `textAlreadyStreamed == true`.
Executors type deltas and skip such a final `.type`. The fragments and the final
command share one sequence number. Off: one `.type` when the line closes. After a frame
prefix (`frame 3 type "...`) the line streams the same way; its `.frame` command goes out
first, as soon as the `type "` is seen.

## ParsedCommand

`seq` (monotonic from 1, per parser), `frame` (bound `FrameID?`), `sourceLine`
(empty for fragments), `command`, `textAlreadyStreamed`.

`ParseIssue`: line number, line text, kind (`notACommand`, `invalidArguments`,
`repaired`, `lineTooLong`), message, and the `seq` for `repaired`. Read them with
`takeIssues()`; the agent sends `invalidArguments` and `lineTooLong` issues back to the
model. `feedItems(_:)` and `finishItems()` give the commands and the issues together in
stream order (`ParserItem`): an issue comes after the commands of the lines before it and
before those after it, however the text is chunked. The agent loop uses them to stop a
turn at a line that does not parse (`ParseIssue.Kind.dropsALine`).

## Serializer

`Command.line` writes the canonical form. For every command in canonical form
(lowercase character keys, click count 1...10, element ids 1 or more, element labels not
blank, non-negative sizes), `parse(cmd.line) == cmd` (property-tested). `typeDelta(s)`
serializes as `type "s"`, `clickElement` as `click "Label" [button] [xN]`, `click e7 ...`
or `click e7 "Label" ...`. The serializer never writes a
frame prefix: a `frame` command is its own line.

## Receipts back to the model

Each command produces a `Receipt`; the next turn lists them as `#<seq> <outcome>`:
`ok`, `stale` (screen changed near the target first), `blocked: reason`,
`interrupted`, `failed: reason`, `needs-user`, and `not run: reason`. A receipt's `note`
follows its outcome: `#3 ok: clicked "6" (e13, not e16)`.

`not run` is not a failure. The command was held back, most often because the
keyboard focus after an earlier command of the same turn (`open-app`, Return,
Escape, Tab or a shortcut) was not where it could go, or because the keyboard
focus moved. The reason says why and what
to do, which is usually to send the command again now that the new screen is
visible. The turn text also sums it up in one line, for example: `#1 ran; #2 and
#3 were not run because open-app ended this turn. Send them again if they still
apply.`

## After `done`, in a session that stays open

By default `done` ends the run. With `AgentSettings.staysOpenAfterDone` (docs/agent-loop.md,
"A session that stays open") the session stays open for the user's next request, and the
actor's prompt says so: the template's `{{AFTER_DONE}}` placeholder, at the end of its last
line, becomes a short section "After done" (`ActionLanguagePrompt.render(...,
staysOpen: true)`). Without the option it renders to nothing, so the prompt is byte for byte
the one it was before the option existed, and with it only the end changes, so the cached
prefix stays the same. The section says:

- the session stays open after `done`, and the user may give another request, which arrives
  as a new `User:` line with a new picture;
- earlier requests are finished unless the user says otherwise, and what was learned doing
  them still holds;
- requests are often spoken, and the microphone can also hear other people or a video: if
  the newest text asks for nothing that can be done on this Mac, the model writes
  `done "Nothing to do."` and nothing else;
- the `done` summary is one short sentence.

The next request's turn carries the note `TurnNote.nextRequest` ("Your earlier request is
finished. The User line above is the user's next request."), not the talk-over note, and no
receipts from the finished request.

## `confirm` and what the request asked for

With `AgentSettings.requestCanApprove` (on by default; docs/brain.md, "The request can
approve") the user's own request may approve a send, a delete or a publish it asked for in
plain words, so Second Hand does not ask about it. The actor's prompt says so: the template's
`{{ASKED_FOR}}` placeholder, at the end of the `confirm` rule, becomes one sentence: "Do not
write `confirm` for a step the user's request asked for in plain words, such as the send in
"send Sam a message", unless it spends or moves money." (`ActionLanguagePrompt.render(...,
requestCanApprove:)`). Off, it renders to nothing and the prompt is byte for byte the one
before the option existed. A `confirm` the model writes still always asks the person.

## Decisions (and why)

1. **AST in Core, parser in Protocol.** AGENTS.md lets Input depend only on Core, and
   Input executes commands. Keeping only plain value types in Core keeps the rule.
2. **Prose is an issue, not an error.** Models wrap output in explanations; the cost
   of ignoring a prose line is zero, the cost of guessing is a wrong click.
3. **No unquoted text arguments.** `type the URL` in prose would otherwise type.
4. **Trailing junk rejects a command, except after `type`.** A confused line should
   not click; `type` must accept it because its text may already have been typed.
5. **Scroll in wheel notches**, not pixels: models reason in "a bit / a lot", and a
   notch is the same in both coordinate spaces.
6. **`frame` is itself a `ParsedCommand`** (category `.binding`) so the stream is
   lossless and logs show the binding.
7. **`done` summary optional**, so a bare `done` line still ends the task.
8. **`key` takes several chords** (`key cmd+a cmd+c`): fewer lines, same meaning.
9. **Integers only on the wire**; decimals round with a `.repaired` issue.
10. **Numbers above 10^9** are rejected (garbage protection).
11. **Element ids beside coordinates.** A fast vision model's aim on small targets was
    poor in a live check (3 of 8 first attempts hit every key of a six-click task), and a
    miss costs a turn. An id names the element instead, and the loop finds it again at
    click time, so a picture that is a moment old does not move the click. Coordinates
    stay for everything the list does not hold.
12. **A frame prefix on the line** is accepted because one model writes it that way in
    about 1 reply in 20; rejecting the whole line lost the click.
13. **Labels before ids.** Every click by id landed on its element, but the fast models
    often wrote the wrong id (Calculator, "46 times 19": wrong on the first attempt in 5 of
    6 runs). They know the label they want; the loop does the lookup from label to element,
    and shows an id only where a label cannot name the element.
14. **A line that does not parse stops the turn.** The model wrote the rest of the turn
    expecting that line to run: a `key return` whose `type` was lost sends whatever is in
    the box.
