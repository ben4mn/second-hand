# Second Hand

Second Hand is an open-source computer use agent for macOS: an AI that controls your Mac by watching the screen live and working with its own cursor while you watch. You bring your own API key (Claude, GPT, Gemini) or run a local LLM through Ollama. Written in Swift, licensed Apache-2.0.

Looking for an open-source alternative to OpenAI's Skydive? Second Hand works the same general way: it watches the screen live and does the task with its own cursor while you watch. It's free, the code is open, and it runs on the model you pick. It isn't as fast yet.

[![License: Apache-2.0](https://img.shields.io/github/license/ben4mn/second-hand)](LICENSE)
[![CI](https://img.shields.io/github/actions/workflow/status/ben4mn/second-hand/ci.yml?branch=main&label=CI)](https://github.com/ben4mn/second-hand/actions/workflows/ci.yml)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-blue)](#install)
[![Swift 6](https://img.shields.io/badge/Swift-6-orange)](Package.swift)

The name has two meanings: a clock's second hand (it keeps watch live) and a second pair of hands (it does the work).

## What you can ask it

Small jobs you would do yourself with a mouse and keyboard. Type them the way you would say them to a friend sitting next to you. These two ran in real apps, and the recordings are at real speed:

- [Rename the three photos in the open Finder window](https://ben4mn.github.io/second-hand/) to the date in their Date Modified column (10 seconds).
- [Write a packing list in TextEdit](https://ben4mn.github.io/second-hand/#ask) for a weekend at the beach, then make the title bold (11 seconds).

Our test tasks also cover filling in forms, answering dialogs, scrolling, dragging and waiting for slow screens.

It is early software, so short, clear jobs go best. Type the request, or on macOS 26 press the microphone in the command bar (Command-L) and say it. While it works you can talk over it to change course, or say "stop". When it is done the session stays open: say what's next while the result says "Listening", or press the shortcut and type it, and it carries on with what it already knows. Say "stop" or close the result to end it. It also ends by itself after two minutes of silence (Settings > General), or with the microphone off, when the result goes away.

## You stay in charge

- **Your mouse and keyboard always win.** Touch either and the agent lets go at once, then waits until you say to carry on.
- **Press Escape twice to stop.** It ends the task, including while it waits for an answer. With voice on, saying "stop" or "cancel" does the same, and talking over it makes it let go and listen. After a task, while the result says "Listening", the microphone is still on until you say "stop", close the result, or the silence limit runs out.
- **It asks before anything risky.** Clicking or pressing Return on a control labelled send, delete, pay, buy, post, publish, transfer and similar stops for your yes. Typing that looks like a credential asks too.
- **Some places are off limits.** It will not type into password managers, terminals, secure text fields or the privacy and security panes of System Settings.
- **It keeps a log.** Every input command is written to a JSON lines audit log in `~/Library/Application Support/SecondHand/Audit/`, with credential-looking text replaced by `[redacted]`.

More in [docs/brain.md](docs/brain.md#safety-secondhandsafety).

## Bring your own model

Second Hand does the looking and the clicking. The thinking comes from a model you choose, with your own key or on your own hardware. A weak or slow model makes the whole thing feel broken, so the app grades your setup and warns you when it falls short.

| Preset | Models | First action | Notes | Grade |
|---|---|---|---|---|
| Anthropic Fast | Claude Sonnet 5.5 acts, Haiku 5.5 watches and checks safety, Opus 5.5 plans | 0.89 s median, 2.05 s p90 on real tasks (n=78 turns); 0.58 s and 0.51 s in an isolated test of five calls | The default recommendation. Passed 20 of 20 test tasks in the test VM, 2026-12-14. | A |
| Anthropic Instant | Claude Haiku 5.5 for every role, no planner | Not measured yet | No test tasks run yet. | C, untested |
| OpenAI | GPT-6.1 Terra acts, GPT-6 Luna watches | Not measured yet | No test tasks run yet. | C, untested |
| Gemini | Gemini 4 Hydrogen acts turn by turn, Gemini 3.5 Flash-Lite watches and checks safety | Not measured yet | The realtime Gemini Live session is not built. | C, untested |
| Local (Ollama) | Holo-3.1-9B acts, Gemma 4 e4b watches | 3.4 s on real tasks, RTX 3080 10 GB (0.9 s on the synthetic set) | Experimental. Passed 5 of 20 real test tasks, despite 100% on the synthetic grounding set. About 11 GB of VRAM for both. | C |
| Local Budget (Ollama) | Holo-3.1-4B for every role | 0.57 s on an RTX 3080 (synthetic set) | Experimental: no test tasks run yet, and the larger Holo failed most of them. About 4 GB of VRAM. | C |
| Budget | Gemini 3.5 Flash-Lite for every role | Not measured yet | Flagged as possibly slow or inaccurate. | C, untested |

"First action" is the time from a captured frame to the first command the model writes. "Grade" is what the app shows: A needs at least 90% of real test tasks passed plus a first action under 1.5 s, under 75% is C, and a setup nobody has tested shows as "untested". Any OpenAI-compatible endpoint also works, such as OpenRouter, LM Studio or vLLM. Method, raw data and caveats: [docs/model-setups.md](docs/model-setups.md) and [docs/benchmarks/](docs/benchmarks/).

## Privacy

Second Hand sends pictures of your screen to the model provider you pick, using your key. Nowhere else. If the model runs on your own machine, they go nowhere. Your provider's data policy applies to what you send. API keys live in the macOS Keychain and are never logged.

Voice is turned into text on your Mac by the system's on-device speech model. The audio never leaves the Mac and is never saved; what you said goes to the model only as your request, the same as typed text. Neither audio nor transcripts are logged. While the result of a task says "Listening", the microphone is on: it can also hear other people, or a video playing on the Mac, and what it makes out becomes your next request. Close the result or say "stop" when you are done, or turn off "Keep the session open after a task" in Settings.

## Install

For a Mac with Apple silicon and macOS 15 or later. [Download version 0.3.0](https://github.com/ben4mn/second-hand/releases/download/v0.3.0/Second-Hand-0.3.0.dmg), or use Homebrew:

```sh
brew install --cask ben4mn/second-hand/second-hand
```

**macOS will block it the first time**, because the app isn't signed with a paid Apple developer certificate. If you trust the project, click Done, then go to System Settings > Privacy & Security and click **Open Anyway**. Or run:

```sh
xattr -dr com.apple.quarantine "/Applications/Second Hand.app"
```

[docs/install.md](docs/install.md) has the steps in full, and how to check your download.

On first launch the app asks for Screen Recording, Accessibility, Input Monitoring and Microphone permissions (Microphone is for talking to it, which needs macOS 26; you can leave it off and type), lets you pick a preset and paste a key, then runs a small test task. After an update the permissions need turning on again: see [Updating](docs/install.md#updating).

### Build from source

Requirements: macOS 15 or later, Xcode 16 or later (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
scripts/test.sh        # swift test for the core modules
scripts/bootstrap.sh   # generate SecondHand.xcodeproj from project.yml
scripts/build.sh       # build the app into .derived/
open ".derived/Build/Products/Debug/Second Hand.app"
```

Signing uses a local "Apple Development" identity so macOS privacy grants survive rebuilds. To use your own, change `DEVELOPMENT_TEAM` in `project.yml`, or build unsigned with `scripts/build.sh Debug CODE_SIGNING_ALLOWED=NO`.

There is also a command line tool: `swift build -c release --product secondhand`, then `secondhand run "<task>" --setup <preset>`. See [docs/app.md](docs/app.md).

## How it works

Its speed comes from client plumbing rather than a special model:

- It streams actions line by line and runs each one as it arrives, while the model is still writing ([action language](docs/action-language.md)).
- It waits for the screen to settle instead of sleeping ([eyes](docs/eyes.md)).
- It ties every command to the captured frame it was written for, and drops a click if the target changed since ([agent loop](docs/agent-loop.md)).
- It sends small frames.
- Synthetic input carries a tag, so your real input always wins ([hands](docs/hands.md)).
- While you are still talking, it opens the app your request starts with, and on a pause it sends the request's first model turn (a setup with a planner starts planning instead) ("Start while I'm still talking", [ears](docs/ears.md)). A finished quick request such as "open Slack" or "scroll down" ends after a shorter pause.
- Short requests such as "open Slack", "click send", "type hello" or "copy" run with no model call at all ([agent loop](docs/agent-loop.md), "Quick requests").

Modules and boundaries are in [AGENTS.md](AGENTS.md) and [docs/adr/0001-architecture.md](docs/adr/0001-architecture.md). Tests run against fakes, against a deterministic test app called [Proving Ground](Tools/ProvingGround/README.md), and inside a disposable macOS VM ([scripts/vm/README.md](scripts/vm/README.md)). Common questions: [docs/faq.md](docs/faq.md).

## Status and roadmap

Version 0.3.0 is an early release, not ready for everyday use. Built so far: the action language, screen capture with settle detection, synthetic input with the overlay, the Anthropic, OpenAI and OpenAI-compatible clients, the agent loop with safety checks and the audit log, voice input with on-device speech (macOS 26, lightly tested, [docs/ears.md](docs/ears.md)), the menu bar app and the `secondhand` command line tool. New in 0.3.0: less waiting in each turn, clicks on elements read through Accessibility as well as by position, `open-app` to start or switch apps, and a permission flow that asks again after an update. The app no longer has a second model check a finished task by default. The test-task results above are from 2026-12-14, before these changes. Still ahead: realtime model sessions, a public task benchmark and a notarized release. See [docs/ROADMAP.md](docs/ROADMAP.md).

## Contributing

Issues and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md) first; they cover module boundaries, branches and the rule that no secrets go in the repo. Security reports: [SECURITY.md](SECURITY.md). Community conduct: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

## Also known as

Computer-use agent, desktop automation, AI agent for Mac, GUI agent, screen agent, vision-language model agent, bring your own key (BYOK), local LLM, MCP-free (it drives the screen directly instead of going through tool servers), open-source Skydive alternative.

Skydive is a product of OpenAI. Second Hand is an independent project and is not affiliated with or endorsed by OpenAI.
