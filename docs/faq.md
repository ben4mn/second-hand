# Frequently asked questions

Answers come from this repository's docs and code. Second Hand is an early release, so some things below are marked as planned or not measured yet.

## Can AI control my Mac?

Yes. Second Hand is a macOS app that does it. It captures your screen continuously with ScreenCaptureKit, sends small frames to the model you choose, and carries out the commands the model writes using synthetic mouse and keyboard events, with its own cursor shown on screen while you watch. You type a job such as "rename these 40 photos by the date they were taken" and it works through it. It needs macOS 15 or later and the Screen Recording, Accessibility and Input Monitoring permissions. See [README.md](../README.md) and [app.md](app.md).

## Is there an open-source computer use agent for macOS?

Second Hand is one. It is written entirely in Swift and licensed Apache-2.0. The source is the whole app: screen capture, the action language the model writes, synthetic input, the provider clients, the agent loop, safety checks and the menu bar app. You bring your own model, so there is no account and no service behind it. Build it from source with `scripts/build.sh`; there is no signed download yet.

## Can I use a local model for computer use?

Yes, through Ollama or any OpenAI-compatible server (LM Studio and vLLM also work). The app ships two local presets, measured on an RTX 3080 (10 GB). Treat both as experimental: speed and the synthetic grounding set look good, but real task results are thin.

- Local (Ollama): Holo-3.1-9B acts and Gemma 4 e4b watches. About 0.9 s from frame to first command and 100% on the synthetic grounding set, but on real test tasks on 2026-12-14 it took 3.4 s and passed 5 of 20 (grade C, experimental). About 11 GB of VRAM for both models.
- Local Budget (Ollama): Holo-3.1-4B for every role. About 0.57 s on the synthetic set, about 4 GB of VRAM, with less accuracy at small picture sizes. No real test tasks have been run with it yet (grade C at most).

The grounding set is synthetic, so treat the percentages as a ranking rather than a promise. With a local model your screen never leaves your machines. Method, raw data and every model tried: [model-setups.md](model-setups.md) and [benchmarks/](benchmarks/local-models-2026-12-14.md).

## Is it safe to let an AI use my computer?

It can still make mistakes, such as clicking the wrong button, so watch it while it works. The safeguards in the code:

- Your real mouse and keyboard always win. Touching either pauses the agent at once.
- Pressing Escape twice stops the task.
- Clicks and Return on controls labelled send, delete, pay, buy, post, publish, transfer and similar stop for your confirmation, as does typing that looks like a credential.
- Input into password managers, terminals, secure text fields and the privacy and security panes of System Settings is blocked.
- Every input command is written to an audit log on your Mac, with credential-looking text redacted.

Your screen frames go to the model provider you pick, using your key, and nowhere else. See [brain.md](brain.md#safety-secondhandsafety) and [SECURITY.md](../SECURITY.md).

## How fast is it?

On real tasks in the test VM, the Anthropic Fast preset took 0.89 s from frame to first command at the median and 2.05 s at p90 (78 turns across 20 runs, all 20 passed, about $0.50 in total). In a much smaller isolated test on 2026-12-14 (five calls per model, a fresh session each, one synthetic button, from a home connection), Claude Sonnet 5.5 took 0.58 s and Claude Haiku 5.5 took 0.51 s. Locally, Holo-3.1-9B took 0.9 s on an RTX 3080, on the synthetic set. OpenAI, Gemini and the Budget preset have not been measured yet.

Beyond the model, the speed comes from streaming commands line by line and running each as it arrives, waiting for the screen to settle instead of sleeping, and sending small frames. In a simulated test with a virtual clock, this filled a form in one chained turn in 2.39 s against 4.35 s for the classic screenshot, think, act loop with the same models (1.82x), a Spotlight task that needs a new frame after each shortcut in 5.41 s against 9.31 s (1.72x), and the same task with one action per turn in 6.02 s against 9.82 s (1.63x); the test requires at least 1.7x, 1.6x and 1.5x. That figure shows the pacing difference and is not a measurement against real models. In matched real runs (form, grounding and wait-load tasks, two seeds each), streaming took 62.7 s in total against 68.2 s for classic, about 8% less time, with only six runs per mode. See [model-setups.md](model-setups.md) and [brain.md](brain.md).

## Does it work on Windows?

No. Second Hand is macOS only (macOS 15 or later). It is built on ScreenCaptureKit, CGEvent input and the macOS Accessibility APIs, and the repo has no Windows or Linux port. The local-model benchmarks ran Ollama on a Windows PC, but that was only the machine hosting the model; the agent itself runs on the Mac.

## Which models and providers work?

Anthropic, OpenAI and Gemini with your own key, plus any OpenAI-compatible endpoint such as OpenRouter, Ollama, LM Studio or vLLM. The app grades your setup before a task and warns you when it is likely to be slow or miss clicks. See [model-setups.md](model-setups.md).

## Does it listen to the microphone or take voice commands?

Only when you turn the microphone on, and only on macOS 26 or later. Press the microphone in the command bar (or Command-L) and say the task; it runs when you stop talking. While it works you can talk over it to change course, or say "stop". When the task is done the microphone stays on and the result says "Listening": say what's next and the same session carries on. It turns off when you say "stop", close the result, or after the silence limit (two minutes unless you change it in Settings > General; turn off "Keep the session open after a task" to have it go off after every task). While "Listening" shows, it can also hear other people or a video playing on the Mac. Speech is turned into text on your Mac by the system's on-device model: the audio never leaves the Mac and is never saved or logged. On macOS 15 you type. Realtime model sessions that hear your voice directly are next on the [roadmap](ROADMAP.md). Details: [ears.md](ears.md).

## Where do my API keys go?

Into the macOS Keychain. They are read into memory when a session starts and are never logged; error messages pass through a redactor first.

## How do I report a bug?

Open an issue and choose the bug report form. It asks for your macOS version, model preset and an audit log excerpt with anything private removed.
