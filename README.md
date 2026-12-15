# Second Hand

A live computer-use agent for macOS, written in Swift.

Second Hand watches the screen continuously, listens to the microphone, and drives the Mac with synthetic input while you watch. You bring your own API key (Anthropic, OpenAI, Gemini, or any OpenAI-compatible endpoint such as OpenRouter).

The name means a clock's second hand (it watches live) and a second pair of hands.

Its speed comes from client plumbing rather than a special model:

- streams actions line by line as the model writes them
- waits for the screen to settle instead of sleeping
- ties each command to the captured frame it was issued against
- sends small frames
- your own mouse and keyboard always win

## Status

**Pre-alpha. Not usable yet.** Phase 0 is a scaffold: a menu bar app with a permissions window and an API key settings pane. See [docs/ROADMAP.md](docs/ROADMAP.md).

## Privacy

Second Hand sends screen frames, and audio when voice is on, to the model provider **you** pick, using **your** key. Nothing goes anywhere else. Your provider's data policy applies to what you send them. API keys are stored in the macOS Keychain.

## Build

Requirements: macOS 15+, Xcode 16+ (Swift 6), [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
scripts/test.sh        # swift test for the core modules
scripts/bootstrap.sh   # generate SecondHand.xcodeproj from project.yml
scripts/build.sh       # build the app into .derived/
open ".derived/Build/Products/Debug/Second Hand.app"
```

Signing uses a local "Apple Development" identity so macOS privacy grants survive rebuilds. To build with your own identity, change `DEVELOPMENT_TEAM` in `project.yml`, or build unsigned with `scripts/build.sh Debug CODE_SIGNING_ALLOWED=NO`.

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
