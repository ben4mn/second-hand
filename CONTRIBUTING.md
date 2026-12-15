# Contributing

Thanks for your interest. Second Hand is pre-alpha, so expect churn.

## Workflow

1. Open an issue first for anything larger than a small fix.
2. Branch from `main` as `phase-N/<topic>` (for example `phase-2/overlay`).
3. Keep changes inside one module where you can. See [AGENTS.md](AGENTS.md) for module boundaries.
4. Run `scripts/test.sh` and `scripts/build.sh` before opening a pull request.
5. Open a PR against `main`. CI must pass.

## Style

- Swift 6 language mode, strict concurrency.
- `.editorconfig` defines whitespace. Four-space indents.
- Log with `os.Logger` via `SecondHandCore.Log`. Never log API keys, screen contents or audio.
- New logic in the SwiftPM modules gets a test (Swift Testing).

## Rules

- Never commit secrets, API keys, or captured screenshots or audio of real sessions.
- This is an independent project. Contribute only code you wrote or that is under a compatible license, and do not copy from other agents' proprietary code or reverse-engineered binaries.

By contributing you agree that your contributions are licensed under Apache-2.0.
