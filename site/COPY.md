# Second Hand website copy

Source of truth for the words on `index.html` and `how-it-works.html`.
Facts come only from the brief, README and docs. No dates, user counts or quotes.

---

## Hero

**H1:** A second pair of hands for your Mac.

**Subhead:** Tell it what you need done. Second Hand does it on your screen while you
watch, and lets go the moment you reach for the mouse.

**Status line:** Free and open source. Early days: version 0.1 is here.

**Clock caption (the name):** A clock's second hand keeps watch. A second pair of
hands does the work.

## Demo (illustration)

Label: Illustration. Not a recording.

Task typed: Rename these photos by the date they were taken.

Steps, one caption at a time:
1. You type the job and press Return.
2. It looks at your screen.
3. It reads the date on the first photo.
4. It renames it.
5. Then the next one.
6. You moved the mouse, so it paused and is waiting for you.

## What you can ask it

**H2:** What you can ask it

Anything you would do yourself with a mouse and keyboard, if you had the time.
Say it the way you'd say it to a friend sitting next to you.

- Rename these 40 photos by the date they were taken.
- Fill in this form with the details from that email.
- Find the cheapest flight in these three tabs.
- Copy the totals from these receipts into my budget spreadsheet.
- Make a folder for each student and move their essays into it.
- Change every slide in this deck to the same font.

For now you type the request. Talking to it comes later. It's early software, so
short, clear jobs go best.

## You stay in charge

**H2:** You stay in charge

It's your computer. Second Hand behaves like a careful guest.

- **Touch the mouse and it pauses.** Move the mouse or press a key and it lets go
  straight away. It waits until you tell it to carry on.
- **Press Esc twice and it stops.** Two quick taps of the Escape key end the task,
  whatever it's in the middle of.
- **It asks before anything risky.** Before it sends, deletes, pays, buys or posts
  anything, it stops and asks you. Nothing happens until you say yes.
- **Some places are off limits.** It won't type into password managers, the
  Terminal, or the privacy and security settings. It won't type into password
  boxes anywhere.
- **It writes down everything it does.** Every click and every keystroke goes into
  a log on your Mac, so you can look back at what happened.

## Bring your own brain

**H2:** Bring your own brain

Second Hand does the looking and the clicking. The thinking comes from an AI model
that you pick and pay for with your own key. Your choice changes how it feels.

- **The one we suggest:** Claude Sonnet does the work and Claude Haiku checks it, with
  a key from Anthropic. It usually takes about a second from seeing your screen to its
  first move. That's one tick of the second hand.
- **Built in, not yet tested:** Models from OpenAI and Google, with your own key. We
  haven't run our test tasks on them yet.
- **Private, but experimental:** you can run a model on your own computer with a gaming
  graphics card, and your screen stays on your own machines. It isn't reliable at whole
  tasks yet, so don't count on it for real work.

**Does it get the job done?** Sonnet and Haiku passed all 20 runs of our own test suite:
10 tasks, 2 layouts each, in a virtual machine. It's our own test, and real apps are
messier.

A fair warning: cheap models will feel slow and miss clicks. If Second Hand seems
clumsy, try a better model before you give up on it.

## Privacy

**H2:** Your screen is your business

To do the work, Second Hand sends pictures of your screen to the model you picked,
using your own key. That's the only place they go. If you run a model
yourself, they stay on your own machines.

Nothing comes to us. There's no account, no sign-up and no tracking, on this website
either. Your keys stay in your Mac's Keychain.

## Get it

**H2:** Get it

This is the first version, so expect rough edges. Open the download, then drag Second
Hand into Applications.

Button: Download for Mac

Or with Homebrew: `brew install --cask ben4mn/second-hand/second-hand`

**Your Mac will stop you the first time.** It will say Apple could not verify Second
Hand. That's true: this version isn't signed with an Apple developer certificate, so Apple
hasn't checked it. Go on only if you're happy to trust it. All the code is public.
1. Click Done, not Move to Trash.
2. Open System Settings, choose Privacy & Security, and scroll down.
3. Next to the line about Second Hand, click Open Anyway.

Prefer Terminal? This does the same for Second Hand alone:
`xattr -dr com.apple.quarantine "/Applications/Second Hand.app"`

You'll need:
- A Mac with Apple silicon (M1 or newer)
- macOS 15 or later
- A key from Anthropic, OpenAI or Google. Local models are experimental

## Questions

**Can it go rogue?**
It only acts while you've given it a job, and you can watch every move. Your mouse
and keyboard always win, Esc twice stops it, and it asks before sending, deleting or
paying for anything. It can still get things wrong, like clicking the wrong button,
so keep an eye on it.

**What does it cost?**
The app is free. You pay your AI provider for what you use, at their prices. Running
a model yourself costs only electricity, but that's still experimental.

**Does it work on Windows?**
Not yet. It's built for the Mac first.

**Is my data used for training?**
That depends on the provider you pick, not on us. Here are their policies:
Anthropic, OpenAI, Google. A model you run yourself keeps everything on your own machines.

**Why does it ask for so many permissions?**
It needs Screen Recording to see the screen, Accessibility to move the pointer and type,
and Input Monitoring so you can interrupt it. Microphone is for talking to it, which
isn't built yet, so leave that off. macOS asks you for each one, and you can take them back any time in System
Settings.

**Is it finished?**
No. Version 0.1 is the first one out, and it's early. You can follow along on GitHub.

## Footer

Second Hand is open source under the Apache 2.0 license. Source code on GitHub.
How it works.

---

## How it works (second page)

**H1:** How it works

For the curious. You don't need any of this to use it.

- **It watches all the time.** It keeps a live, small copy of your screen, rather
  than taking a screenshot only when asked.
- **It acts while the model is still thinking.** The model writes its plan one short
  line at a time. Each line becomes a click or a keystroke as soon as it arrives.
- **It waits for the screen to settle.** After a click it watches until the screen
  stops changing, instead of sleeping for a fixed time.
- **Every action knows which picture it came from.** If that part of the screen has
  changed since, the action is skipped rather than clicking blind.
- **Your input always wins.** It notices your own mouse and keyboard and lets go.

Speed: usually about a second from a picture of the screen to the first command, with
Claude Sonnet acting and Haiku checking (median 0.9 s, 90th percentile 2.0 s, n=78). A
typical test task took about 9 s.

Local models: experimental, not reliable at whole tasks yet.

Testing: passed all 20 runs of our own test suite (10 tasks, 2 layouts each) in a virtual
machine. We wrote the tests, and real apps are messier.

Built with: native Swift, macOS first. Apache 2.0.

---

## Line-by-line critique (pass 1, before the final copy above)

Earlier drafts and what changed:

| Draft line | Problem | Now |
|---|---|---|
| "Your new AI assistant that actually uses your computer." | "AI assistant" is the category everyone uses; "actually" is filler. | "A second pair of hands for your Mac." Uses the name, says what it is. |
| "...and stops the moment you touch the mouse." | Fine, but "stops" clashes with "Esc twice stops it". Touch only pauses. | "lets go the moment you reach for the mouse." |
| "Fast. Private. Yours." | Rule-of-three slogan. Banned. | Cut. |
| "Second Hand works with the apps you already use" | Marketing filler, and not something we've measured. | Cut. |
| "It's like a polite houseguest" | Close, but "polite" is vague. | "a careful guest": careful is the point. |
| "It keeps a diary." | Cute, but makes the log sound informal. | "It writes down everything it does." |
| "Lightning fast: 0.5 s." | Hype word, number without context. | "Usually about a second ... one tick of the second hand." Measured on whole tasks. |
| "Your data never leaves your Mac." | False for cloud models. | Says exactly where pictures go: the provider you chose, or nowhere. |
| "Download now" | Pushy. | "Download for Mac", followed by the truth about the macOS warning. |
| "We'll never train on your data." | Not ours to promise. | "That depends on the provider you pick," with links. |
| "Coming soon to Windows." | A promise. | "Not yet." |
| "AI agent", "computer-use agent" on the main page | Jargon for a parent or teacher. | Main page says "AI model" once, where you must choose one. Jargon lives on How it works. |

Read aloud: every sentence is under 25 words, has no em dashes and no exclamation
marks, and none of the banned words.

---

# v2 additions

## Hero demo narration (a person watching, in sync with the cursor)

1. It reads what you asked for.
2. It looks over the folder: eight photos, all called IMG-something.
3. It checks the date on the first one. 14 June.
4. It clicks the name and types the new one.
5. Done. Next photo, 15 June.
6. You reached for your mouse, so it let go at once. It's waiting for you.

## What you can ask it: before and after

The command bar types each request, then shows a small drawn before and after.

| Request | Before | After |
|---|---|---|
| Rename these 40 photos by the date they were taken. | IMG_4012.jpg … | 2026-06-14.jpg … |
| Fill in this form with the details from that email. | An email from Dana with an address | The form, filled in |
| Find the cheapest flight in these three tabs. | Three tabs: $412, $389, $455 | Tab 2, $389 |
| Copy the totals from these receipts into my budget spreadsheet. | Three receipts | Three rows and a total |
| Make a folder for each student and move their essays into it. | Loose essays | One folder each |
| Change every slide in this deck to the same font. | Three fonts | One font |

Labels: "Before", "After". Pick one: the list items are buttons.

## You stay in charge: the try-it scene

Task in the scene: Reply to Sam that Thursday works, then send it.

- Hint (mouse): Try it. Move your mouse onto the picture, or press Esc twice.
- Hint (touch): Try it. Tap the picture.
- Paused: Paused. You took over. Button: Carry on
- Stopped: Stopped. Esc twice ends the task. Button: Start again
- After one Esc: Once more to stop.
- Ask card: Send this email to Sam? Buttons: Don't send / Send
- After Send: Sent, because you said yes.
- After Don't send: Not sent. It'll ask what to do instead.
- Log lines: Clicked Reply. Typed the reply. Asked before sending. You said yes: sent. You said no: not sent. Paused: you moved the mouse. Stopped: Esc pressed twice.

Off-limits drawing labels: Password managers. Terminal. Privacy & Security settings.

## Bring your own brain: the race

Button: Run it again. Each dial is a stopwatch; its red hand goes round once a second.

- Claude Sonnet, with Haiku checking: 0.9 s. Measured.
- A slow model: 3 s. Made up, to show the feel.

Caption: Time from seeing the screen to the first move. Each red hand goes round once a
second. The top time is the middle one of 78 on our test tasks, and one in ten took 2
seconds or more. The bottom one isn't a real model.

## Privacy diagram

Toggle: Cloud model / Local model.
Labels: Your Mac. The provider you chose. Your own PC. Us.
Cloud caption: Pictures of your screen go to one place: the provider you picked, using your key.
Local caption: Pictures of your screen stay on your own machines. Local models are still experimental.
Us label: Nothing arrives here, either way.

## Section dial (scroll indicator)

Names: Top, What you can ask it, You stay in charge, Bring your own brain, Privacy, Get it, Questions.

## v2 copy critique

| Draft | Problem | Now |
|---|---|---|
| "It renames it." | Says nothing a viewer can't see; no person behind it. | "It clicks the name and types the new one." |
| "Paused — you took over" | Em dash; reads like a system string. | "Paused. You took over." |
| "Allow / Deny" | Permission-dialog jargon; doesn't say what happens. | "Send / Don't send": the button names the action. |
| "Watch the difference in speed" | Instruction to admire. | Cut. The race speaks. |
| "Your data is safe with us" | Puts us in the picture, which is the opposite of the point. | "Us: nothing arrives here, either way." |
| "Blazing-fast local inference" | Hype, and local models can't finish whole tasks yet. | "Private, but experimental". |
