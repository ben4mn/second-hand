# Hands (SecondHandInput)

Synthetic input, the overlay, and user-input-wins arbitration. Implements the
Core contracts `ActionExecutor` (`InputExecutor`), `OverlayRenderer`
(`ScreenOverlay`), `ActionContextProvider` (`AXContextProvider`) and
`ElementSource` (`AXElementSource`, the element list).

```
agent loop ──execute(cmd, mapper)──► InputExecutor ──CGEvent──► EventSink ──► HID stream
                                         ▲    │                     (SystemEventSink / RecordingEventSink)
                       generation/latch  │    └─ noteAgentPointer
                                         │
HID stream ──► InputMonitor (listen-only CGEventTap) ──TapEvent──► InputArbiter ──► UserInterrupt stream
```

## Event tag

Every event Hands posts carries `EventTag.value` in `kCGEventSourceUserData`:

```
0x0032_4E44_4841_4E44   = ASCII "2NDHAND", packed big-endian into an Int64
```

It is set twice: as the private `CGEventSource`'s `userData`, and stamped
explicitly on each event. The tap treats tagged events as ours and everything
else as the user.

## Event source

One `CGEventSource(stateID: .privateState)`: our posts do not change the
system's idea of what the hardware holds. Local-event suppression is turned off
(`localEventsSuppressionInterval = 0`, local mouse and keyboard events
permitted during suppression), so the user's real input is never muted after we
post. Events go to `kCGHIDEventTap` and therefore pass through session taps,
including ours.

## Commands

| Command | Events |
|---|---|
| `move` | Glide (below) of `mouseMoved`, or `*MouseDragged` while a button is held. |
| `click` | Approach glide (default speed), settle, then per click: down/up with `clickState` = 1, 2, 3... (count clamped 1...10). Right = `rightMouse*`, middle = `otherMouse*` button 2. Held modifiers go on the flags (`hold cmd` + `click` = cmd-click). |
| `click eN` | `failed: unsupported: the agent loop clicks a listed element at the point it finds`, nothing posted (it has no point, so it is never a click where the pointer is). The agent loop resolves an element click to `click x,y` at the element's center before it reaches Hands. |
| `drag` | Approach, left down, `dragHold` pause, timed `leftMouseDragged` steps (at least `minSteps`), left up at the target. |
| `scroll` | Approach if `at`, then one event per notch. Default pixel mode: 40 pt per notch, continuous; `.lines` uses line units. Language `+dy` (reveal below) becomes a negative wheel delta. Capped at 200 notches. |
| `type`, `typeDelta` | As a person types (`TypingPlanner`): each character the current keyboard layout makes with one key press, with or without Shift or Option, is that key's down and up (its real key code, Shift and Option as `flagsChanged` around the keys that need them, the character also set as the event's text, the numeric-pad flag on keypad keys), held `pressDuration` (12 ms) with `typingKeyInterval` (8 ms) to the next key, a key every 20 ms, so apps that read key codes (Calculator) see every press. The typing layout is the current layout only, with no dead keys and the main block before the keypad (`SystemKeyboardLayout.typing`). Everything else goes as Unicode-only events (`CGEventKeyboardSetUnicodeString`, consecutive characters joined): characters the layout cannot make with one press (an accented letter that needs a dead key, emoji, other scripts), letters while Caps Lock is on (so their case is as written), all text while an input method is the current input source, and all text while Hands itself holds a modifier (`hold shift`). Text is cut into chunks of 20 UTF-16 units, split only between grapheme clusters (a longer single cluster splits between scalars, never inside a surrogate pair). `\n`/`\r\n`/`\r` press Return, `\t` presses Tab. Never the clipboard. `type` with `textAlreadyStreamed` types nothing and returns `ok`. |
| `key` | Per chord: modifier downs as `flagsChanged` (canonical order cmd, ctrl, opt, shift, fn), key down, key up, modifier ups in reverse. Modifiers already held are not re-pressed. Arrows carry numeric-pad + fn flags, the navigation block and F-keys carry fn, as hardware does. Character keys use the current layout (`TISCopyCurrentKeyboardLayoutInputSource` + `UCKeyTranslate`, then the ASCII-capable layout, then US ANSI); shift/option are added if the layout needs them (`cmd++` = cmd+shift+=). A modifier-free character with no key is typed as text; with modifiers it fails `unmappable`. |
| `hold`, `release` | Down or up, recorded in `HeldState`. `release all` = `releaseAll()`. Releasing something not held is a no-op. Pressing a held key lets it up first. |
| `ask`, `confirm` | `needsUser`. |
| `wait`, `wait-change` | `failed: unsupported` (the agent loop owns timing). |
| `say`, `done`, `frame`, overlay | `failed: unsupported`. |

`releaseAll()` releases buttons, then keys, then modifiers (reverse press order),
ignores arbitration and post failures, and always leaves `HeldState` empty. Every
press (including the transient ones inside a click or chord) goes through
`HeldState`, so an abort at any point leaves nothing stuck (property-tested over
1000 random sequences with random interrupts).

## Motion

`MotionProfile`: fast 5200 pt/s, smooth 2600 pt/s, calibrated at 600 pt:

```
duration(d) = (600 / speed) * ln(1 + d/100) / ln(1 + 600/100)
              clamped to [16 ms, 2.5 * 600/speed]
steps       = max(6, ceil(duration * 120 Hz)), cubic ease-in-out, last step exactly on target
```

600 pt takes 115 ms fast, 231 ms smooth. `instant` is one event. Coordinates are
mapped with the command's `CoordinateMapper` (Core), so Retina, downscaled
pictures, `norm1000`, several displays and negative origins all work; points are
clamped onto the frame's display.

## User input always wins

`InputMonitor` runs a listen-only `CGEventTap` (session tap, head insert) on its
own thread. It never modifies or drops events, so a single Esc reaches the app.
If the system disables the tap (`tapDisabledByTimeout` / `ByUserInput`) it is
re-enabled at once. `InputArbiter` classifies each event:

- tagged: ours, ignored;
- untagged pointer move within 1 pt of the last point Hands set: jitter, ignored;
- anything else untagged (moves, clicks, scrolls, key downs, modifier changes): the user.

While the agent is engaged (from the first `execute` until `abortAll`), the first
user event emits a `UserInterrupt` (`mouse` or `keyboard`) and **latches**: the
in-flight command stops at its next step (steps are at most ~8 ms apart),
`releaseAll()` runs, queued `execute` calls return `interrupted`, and every
command returns `interrupted` until the agent calls `abortAll` (or `resume()`).
Then each command first waits out the quiet period: pointer 600 ms, click
1200 ms, keyboard 800 ms after the last user input of that kind
(`ArbiterConfiguration`), and never runs while the user holds a key or button.
If quiet does not come within `maxQuietWait` (3 s) the command returns
`interrupted`. Key and button ups count for quiet but never emit.

Around a prompt the arbiter records every key and button event with its own stamp
(`EventStamp`: nanoseconds or mach ticks, whichever is the one plausible reading near
now, else the callback time) and decides what the person did around the answer
(`beginPrompt`, `answered`, `openWindow`, `beginCommand`, `closePrompt`; docs/agent-loop.md,
"Answers and the user's input"). Before an answer given in the app is judged,
`InputExecutor.syncWithTap()` posts a **tap-sync marker**: a pointer move to where the
pointer already is, whose user data is `EventTag.marker(n)` (`pack("2NDMK") << 24 | n`)
instead of the tag. The tap delivers in order, so once it reports the marker
(`InputArbiter.lastMarkerSeen`) every earlier event has been classified; if it does not
within `tapSyncTimeout` (200 ms), the answer counts as the person having acted. Markers
are never input, never interrupt and do not count as Hands' own input (`lastPostedAt`).
`refuseAnswer(at:)` (after a sync) excuses the press that gave an answer the agent refused
as too soon, so it never counts against a later answer.

**Focus guard.** `armFocusGuard(_:)` gives the next keyboard command a check (the agent's
expected focus against a fresh reading). Hands runs it after its own context lookup and
quiet wait, in its locked start, right before each chunk of typed text, and, for text typed
as keys, right before every key after a chunk's first (chunks are at
most 20 UTF-16 units, 2 ms apart). False stops the command with `failed: Focus moved, so I
looked again.` and releases everything, so at most the Unicode chunk or the key in flight
goes out after the focus moved. That reason is Hands' own; the agent loop tells the model the command was held
back (`not run: ...` or `not run in full: ...`, docs/agent-loop.md, rule A), not that it failed.
A `CGEvent`'s user data can be set only once (a later set is ignored), so the marker is
built directly with its own value, never stamped with the tag first.

Two user Escape downs within 1.0 s (inclusive, autorepeat ignored) emit
`doubleEscape` (= stop), engaged or not. While engaged, the first Esc is also a
`keyboard` interrupt (pause), the second the stop.

`abortAll(reason:)` drops in-flight and queued commands (`failed: aborted`),
releases everything, clears the latch and disengages.

## Permissions

`InputExecutor.live()` checks Accessibility (`AXIsProcessTrusted` and
`CGPreflightPostEventAccess`) and Input Monitoring (`CGPreflightListenEventAccess`)
and throws `HandsError.accessibilityNotGranted` / `.inputMonitoringNotGranted`
with a message naming the System Settings pane, or `.eventTapUnavailable` if the
tap still cannot be created. It never degrades silently: without the tap nothing
could notice the user, so there is no executor without it.

## Safety

Hands has no policy of its own. The agent may pass an `InputGate`
(`(ParsedCommand, ActionContext) -> allow | confirm | block`), normally a wrapper
around its `SafetyPolicy` (Input cannot import SecondHandSafety). With a gate,
the executor looks up the context at the mapped anchor with its
`ActionContextProvider`; `block` returns `blocked`, `confirm` returns `needsUser`.

## ActionContextProvider

**The app in front** is read live (`FrontAppReader`, SecondHandInput): the Accessibility
focused application (`kAXFocusedApplicationAttribute` on the system-wide element, where
keyboard input goes), and only when that cannot be read the workspace's frontmost app. The
workspace's value is updated by notifications on the main run loop, so in the command-line
tool it lagged after `open-app` and every later command of the turn was held back (22 Dec).
Second Hand's own process is not reported as the app in front while the workspace names
another app: a non-activating panel (the command bar, the HUD, or another app's Spotlight-style
panel) can hold key focus while another app is in front, and the safety policy must see that
app. In the app the workspace's value is current there (its main run loop runs). Only when
both readings name Second Hand is it the app in front. Every reader of the app in front uses it: `SystemAXBackend.frontmostBundleID` (the safety
policy's protected-app, System Settings and system-prompt rules, check A's app comparison and
the audit), `SystemAXBackend.target` (`frontmostPID`: the working-app rule and through it the
near-miss guard), `AXElementSource` (which app's window is listed) and `AppOpener.isInFront`.

`AXContextProvider` returns the frontmost app's bundle id and, at a point, the
element from `AXUIElementCopyElementAtPosition`: role, title, description and
value (whitespace collapsed, capped at 160 characters), and
`targetIsSecureTextField` (`AXSecureTextField` role or subrole). Values of secure
fields are never read. AX calls use a 250 ms messaging timeout.

`ActionContext` gained three fields for this (`targetAXDescription`,
`targetAXValue`, `targetIsSecureTextField`); the change is additive with
defaults, so existing callers compile unchanged. With no point the element is the one
with keyboard focus.

`AXTargetLookup` reads the same element by identity for the agent's checks (`AXTarget`):
the element itself and its window (`AXRef`, compared with `CFEqual`), its app's process id
and bundle id, the frontmost app, whether it is Second Hand's own (`isOwnProcess`), its AX
role and frame, its parent element, whether it takes text (`takesText`: a text field, text
area, search field or combo box, or an element with a settable value and a selected-text
range), and for the model's focus line and the send rule its app name, role description,
title, placeholder and window title (never its value). When Accessibility
names no element (or no window), the window comes from the window list
(`CGWindowListCopyWindowInfo`, normal layer): the window under the point, or the app's
front window (`windowNumber`). `related(_:_:)` says whether one element is the other or an
ancestor of it (`AXParent` up to the app; nil if the chain breaks). The runtime adapts it to
the agent's `TargetIdentifying` (`LiveContext`; an Accessibility window and a window-list
number never compare equal). The agent uses it for the last-moment check of approved
commands and for the keyboard-focus rules: keys and typing run only where the one expected
focus is (docs/agent-loop.md, "See before you type").

`TargetIdentifying.appFacts(pid:)` gives the agent three facts about one app (`AppFacts`)
for the near-miss check of a click (docs/agent-loop.md, "A click just outside the working
window"): its name, whether it is a regular app (a Dock icon: its activation policy is
regular; the Dock, the menu bar, Control Centre and other system UI processes are not), and
the frame of its focused window in screen points (the app's `AXFocusedWindow`, its position
and size, in the space of `AXTarget.frame`). Each may be nil when it cannot be read. The
protocol's default answers nil for all of them, and then every click runs as before. The
runtime's `LiveContext` answers it from `AXTargetLookup.app(pid:)`, which asks the backend
(`AXBackend.app(pid:)`, `AXAppFacts`). `SystemAXBackend` reads the name and the activation
policy from the workspace's running app (`NSRunningApplication`; no app with that pid: nil),
and only for a regular app the focused window (`AXFocusedWindow` of
`AXUIElementCreateApplication(pid)`, then its position and size, each call under the 250 ms
messaging timeout). Tests fake the backend.

### Context handoff

The agent looks up the element under each input command for its safety review, and
the gate looks again right before Hands posts. `ContextHandoff` (`Sources/SecondHandInput/ContextHandoff.swift`)
saves the second Accessibility call when nothing can have changed the target. The
runtime builds one per task and wires both sides to it:

```swift
let lookups = ContextHandoff(provider: AXContextProvider())
InputExecutor.live(gate: ..., contextProvider: lookups.provider, contextHandoff: lookups)
// the agent loop gets lookups.agentProvider as its ActionContextProvider
```

Every lookup through `agentProvider` is a real one, and it is offered to the next gate
check. The gate takes it instead of looking up again only when all of these hold:

- it was for the same screen point;
- it started at most `maxAgeMs` (50 ms) before the gate check;
- no real user input arrived since it started (`InputArbiter.lastUserInputAt`);
- Hands posted nothing of its own from `agentQuietMs` (1 s) before it started until the
  gate check (`InputExecutor.lastPostedAt`). The agent's own Tab can move focus to a
  password field a moment later, so a lookup right after the agent's input is never
  reused;
- no gate check used it yet: each lookup serves one check.

Otherwise the gate looks up afresh, as it always does without a handoff (the script
runner, tests). In practice the first command of a turn reuses the agent's lookup (the
screen settled while the model wrote), and commands chained right after other input
look up again. What neither lookup covers is a change the app makes on its own within
those 50 ms. Tests: `Tests/SecondHandInputTests/ContextHandoffTests.swift`.

## The element list

The model may click a listed element by its label (`click "Save"`, or `click e7` where a line
shows an id; docs/action-language.md, "Element clicks") instead of aiming at pixels. The labels
and ids come from a list of the clickable elements of the front window, read from
Accessibility. The contract is `ElementSource` in Core
(`Sources/SecondHandCore/Elements.swift`); `AXElementSource` reads the live tree and
`FakeElementSource` (SecondHandTesting) stands in for it in tests.

```swift
let source: any ElementSource = AXElementSource()
let snap = await source.snapshot(budgetMs: 80, maxElements: 150)  // or snapshot()
let text = snap.flatMap { ElementListText.render($0, mapper: mapper) }  // TurnInput.elements
let place = await source.locate(ElementID(7), in: snap!)   // .success(frame) or .failure(.covered)
```

**What a snapshot holds.** `ElementSnapshot`: a serial number, the app's pid and name, the
window title, the elements in reading order, `truncated`, how long the read took
(`elapsedMs`), and `dropped`: the elements the walk found that the cut left out (`seen` is
the listed ones plus the dropped ones). Each `ScreenElement` has an id (1-based, `e1`...), a
one-word role, a label of at most 40 characters on one line, its frame in screen points, and
`enabled`. Ids mean something only inside their own snapshot.

**What is read.** The frontmost app's focused window (its main window when none has
focus). When that window has a sheet, only the sheet: the window behind it takes no
clicks. Also the app's open dialogs and popovers. When a context menu of the app is open,
or a menu from its menu bar, only that menu, since a click anywhere else just closes it.
Nothing at all when the front app is Second Hand itself, when it has no window, or
when Accessibility is not granted.

**How.** On its own queue, off the main thread. A walk from each root, one batched read per
element (`AXUIElementCopyMultipleAttributeValues`: role, subrole, title, description, help,
placeholder, enabled, position, size), and the children only of containers. Tables and
outlines give their visible rows, at most 400 children are read from any element, a
container whose frame lies outside what is visible is not opened, and a container more
than 60 levels down is not opened either. Every element gets a messaging timeout of at most
0.15 s, so one slow app cannot hold up the walk for long. It makes no call once the time
budget (default 80 ms) is spent, so it never blocks longer than the budget plus one call.

**The walk's order.** Breadth first (by depth, then in document order), except inside long
lists. A long list is a list, table, outline, grid or column browser, or any other container
with more than 50 children below the root (`ElementRules.isLongList`; a web area never
counts by its size). What lies inside a long list waits until the rest of the window has been
read, and a long list inside one waits again (up to three levels). So the window's own
controls (a top bar with its search field, a toolbar, a composer under a conversation) are
reached first, even when they sit deeper than hundreds of rows or messages, and the time
budget runs out in the long lists, not before the chrome. The walk also stops once it has
found twice the cap (300 by default).

**The element with keyboard focus.** The app's focused element is read in the same call as
its windows (`AXFocusedUIElement`). The walk reads it once more before it starts, so it is
listed even when the walk does not get to it in time; when the walk meets it, it is listed
once, from there. It is exempt from the row cap. When the walk read the whole window and did
not meet it, it lies elsewhere and is not listed.

**When the list is cut.** At most 150 elements (the cap) and at most 30 rows are kept. When
more are found the cut keeps them in this order, in document order inside each class
(`ElementRules.rank`):

1. the element with keyboard focus;
2. places to type: text fields and areas, search fields, combo boxes, password fields;
3. controls outside long lists: buttons, menu and pop-up buttons, tabs, toolbar items,
   links, check boxes, radio buttons, switches, sliders, menu items;
4. rows, and every element inside a long list (a conversation's links and buttons, a feed's).

Visible rows over the row cap are dropped as they are found (they are not read further). The
kept elements are then listed in reading order as before, so a list that is not cut is the
same as it always was. `truncated` is true when the cut dropped any (`dropped` above 0) or the
walk stopped before it read everything it could reach (the budget, the depth limit, twice the
cap). Static text, cells and plain list items are never listed: only their rows are.

**What is kept.** Buttons and disclosure triangles, links, text fields and areas, search
fields (role word `search`: a text field or combo box with the subrole `AXSearchField`),
combo boxes, password fields, check boxes, radio buttons, tabs (radio buttons of a tab
group), pop-up and menu buttons, menu items of an open menu, sliders and rows of lists and
tables. An element is kept only when it is visible: at least 6 points each way
inside its window (and inside any scroll area or web page viewport around it) with its
center inside the window and on a screen. Controls are not opened: what is inside a
button is not read. Web content is walked the same way (links, buttons, fields).

**Labels.** The title, else the description, else the placeholder, else a short text value
(40 characters at most, such as a pop-up button's choice), else the help text. A text or
search field with no title, description or placeholder uses its help text, else `(empty)`
or the first 30 characters of its value (so a search field with no name at all reads
`search "(empty)"`). A row or a link with no label takes the first text inside it (its
cell's text). Elements with no label are left out, except text fields; an element listed
with an empty label is clicked by its id. Whitespace runs become one space and labels over
40 characters end in an ellipsis.

**What it never does.** It never reads the value of a password field (`AXSecureTextField`
as role or subrole); one with no name is labeled `password field`. It never sets
`AXEnhancedUserInterface` (which also changes how some apps animate and lay out their
windows), and it sets no other attribute on another app except the one request for web
content below.

**Web content.** Chromium-based apps (browsers, Electron apps) often build the accessibility
tree of their web content only when an assistive app asks for it, so their window can show a
web area with almost nothing in it. When a snapshot's walk reads a web area (`AXWebArea`) and
lists fewer than 3 elements inside it (`WebTreeRequests.fewWebElements`), the source sets the
attribute `AXManualAccessibility` to true on that app's application element
(`AXUIElementCreateApplication(pid)`, `ManualAccessibilityRequester`, under the 0.15 s
messaging timeout). It does so once per app per run (per `AXElementSource`; the runtime makes
one per run), on its own queue after the snapshot has been handed back, so no turn waits for
it; the next turn's snapshot reads the fuller tree. Apps that do not know the attribute ignore
it. It is logged once per app with the process id only (`Log.input`, "asked app 123 to build
its web accessibility tree"), never a window title. The setting is `askAppsForAccessibility`
(`AXElementSource(askAppsForAccessibility:)`, `LiveConfiguration`, a hidden app setting; all
on by default); off, the source only reads. `secondhand elements` always reads only. Tests:
`WebTreeRequestTests` (the rule, once per pid, off) through the `AccessibilityRequester` seam.

**Reading order.** For each root (the menu, a dialog or popover, then the window) top to
bottom, then left to right: the topmost element not yet placed starts a line, every
element whose vertical center lies within its height joins that line, and a line reads
left to right. Ids follow this order.

**Finding it again.** `locate(id, in:)` reads the element's role, enabled flag and frame
again (one call), then hit-tests its center (`AXUIElementCopyElementAtPosition` on the
system-wide element). It answers the frame when the element still exists, is enabled,
has its center on a screen and the hit test finds it, one of its descendants or one of
its ancestors in the same app. Otherwise it answers why not: `notListed` (the snapshot
has no such id), `gone`, `disabled`, `offScreen` or `covered`. It keeps the elements of
its 4 newest snapshots; an older snapshot's elements are `gone`.

**The text.** `ElementListText.render` (SecondHandProtocol) turns a snapshot into the
lines the model reads, with each center in the picture's coordinates
(docs/action-language.md, "Element ids"). Elements whose center is off the picture are
left out; their ids are skipped, not renumbered. The providers send the list right after
the current picture and keep only `(Elements list no longer shown.)` in the history
(docs/brain.md).

**In a turn.** The agent loop reads a snapshot at the start of every actor turn, beside the
picture's encode, sends its text with the picture, and picks and finds an element again when
the model writes `click "Label"` or `click eN` (docs/agent-loop.md, "The element list in a
turn"). `secondhand elements
[--budget-ms N] [--max N] [--list]` takes one snapshot of the front window and prints the app,
the count, how many elements the walk saw and the cut dropped, whether it was cut short and
the time the read took (with `--list` the text, centers in screen points), to measure real
apps (docs/app.md, CLI).

What only a live run can show: how long a walk takes in a large native window, a browser
and an Electron app; whether a web app's lists show as lists or as wide containers, and so
whether its chrome is reached first; whether a Chromium-based app shows an `AXWebArea` before
it is asked (if it shows none, the request above never fires for it) and how full its web tree
is on the turn after the request; and whether open menus are found in every app. Tests:
`Tests/SecondHandInputTests/ElementWalkTests.swift` (the rules and the walk on a fake tree,
the web-content rule; `ElementCutTests`: a chat app in a web view, the cut's order, a small
window as before, a shallow control after a long subtree, the focused element),
`Tests/SecondHandProtocolTests/ElementListTests.swift` (the text).

## Opening apps

`AppOpener` serves `open-app` (the runtime adapts it to the agent's `AppLauncher` in
`LiveContext`). `apps(named:)` finds installed apps by an exact display name or bundle name
(ignoring case) or an exact bundle id, in `folders` order (`/System/Applications`, its
Utilities, `/Applications`, its Utilities, `~/Applications`, `/System/Library/CoreServices`,
the app cryptex's `System/Applications` by both of its paths),
plus running apps and LaunchServices' apps for that bundle id; running ones first. Names with
a `/` or a `:` match nothing (no paths, no URLs). `open(_:)` uses
`NSWorkspace.openApplication(at:configuration:)` with `activates`. `isInFront(_:)` is true
while the app is the frontmost one and owns a normal-layer window on screen. It posts no
events. A running app may be brought to the front wherever it lives; one that does not run
may be started only from an Applications folder (`isInApplicationsFolder`: the system's own
application folders, `/Applications` and its subfolders, `~/Applications`,
`/System/Library/CoreServices`, and the system's app cryptex,
`/System/Cryptexes/App/System/Applications` or
`/System/Volumes/Preboot/Cryptexes/App/System/Applications`, where Safari lives and where
`/Applications/Safari.app` points; symbolic links resolved) and not while its quarantine
attribute lacks the user-approved flag (downloaded, never opened); other copies come back
with a `refusal`, and each app lists the bundle ids of the app bundles it lies inside, so a
helper of a protected app is protected too.

Reading the folders reads every bundle's Info.plist and quarantine attribute: about 50 ms a
lookup on a Mac with a few hundred apps (measured 22 Dec 2026: 45 to 58 ms warm, 200 to 400 ms
the first time in a process). Each opener keeps what it read (`InstalledAppCache`; the live
app makes one opener per session): the folders' apps, and each other bundle a lookup read (a
running app, LaunchServices' copy). The copy is read again once it is 60 s old, so an app
installed or removed meanwhile is found or dropped then. Whether an app runs is read on every
lookup, and so is the list of running apps, so an app started meanwhile is found at once.
With the copy a lookup takes 2 to 3 ms. `AppOpener(cache: nil)` keeps nothing.

## Overlay

`ScreenOverlay` → `OverlayController` → one `OverlayCanvas` (Core Animation layer
tree, top-left geometry) per display, each shown in an `NSPanel`:
borderless + non-activating, `ignoresMouseEvents`, `.screenSaver` level, on all
Spaces and over full-screen apps (`canJoinAllSpaces`, `fullScreenAuxiliary`,
`stationary`, `ignoresCycle`), no shadow, hidden from the AX tree. Marks go to
every display they touch. `point`, `circle`, `arrow`, `box`, `label`, `clear`;
`showIntent` moves a drawn agent cursor and pulses a ring at click and drag
points (fire-and-forget on the main actor, so it never delays input). Static
marks have no animations or timers and panels are ordered out when empty, so an
idle overlay costs no CPU. Display changes rebuild the canvases.

**Capture exclusion.** Eyes builds its `SCContentFilter` excluding Second Hand's
own app, which is what keeps the overlay out of the model's frames. The panels
also set `sharingType = .none`; on current macOS ScreenCaptureKit may not honor
that for every capture path, so it is a second layer (it does keep the overlay out
of legacy window capture and some screen sharing), not the mechanism we rely on.

## Testing

- All posting goes through `EventSink`; tests use `RecordingEventSink` (records
  `EventSnapshot`s, can fail posts, can react to each post) and a virtual clock.
- `swift test --filter SecondHandInputTests`: never posts, never opens a window,
  never creates a tap.
- Live tests post real input, open their own window, create the tap and verify
  through AX. They run only with the env var set, and only in the test VM:

  ```sh
  scripts/vm/run-e2e.sh --live-tests --suite input
  ```

  The test runner needs Accessibility and Input Monitoring there (granted to
  `sshd-keygen-wrapper`, see `scripts/vm/README.md`). What they prove in the VM:
  Unicode typing round-trips exactly (Latin-1, an emoji outside the BMP, a
  combining sequence, CJK, a flag); Cmd-A then typing replaces; AppKit sees
  `clickCount` 1, 2 (and 1, 2, 3) for multi-clicks and a button acts twice; a drag's
  every `mouseDragged` lies on the segment in order and ends exactly on target;
  `scroll` +3 delivers three precise events of `scrollingDeltaY` -40 and moves a
  flipped document down by exactly 120 pt (-1 moves it back 40); the tap counts
  all our events as `ours` and none as `user`; an untagged move from a separate
  `hidSystemState` source interrupts and two untagged Escapes give `doubleEscape`;
  the overlay is the frontmost on-screen window at screen-saver level over the
  target, clicks pass through it, and AX hit-testing under it returns the button.

  Running AppKit under the Swift Testing runner: its main thread is a plain
  `CFRunLoopRun` that calls `exit(0)` when it returns, and AppKit stops the main
  run loop for its own wake-ups, so the runner quit mid-test reporting nothing.
  The live tests run `NSApp.run()` from a run-loop block first (`runAppKit()`).
