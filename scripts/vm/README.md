# Test VM

A disposable macOS 15 VM on the Mac mini where Second Hand (and later the
Proving Ground test app) runs with Screen Recording, Accessibility, Input
Monitoring, Post Event and Microphone already granted. Every test run clones a
golden image, boots it headless, runs one command over SSH, copies the results
back to the Air and deletes the clone. Nothing touches a real desktop.

## Files

| File | Runs on | What |
|---|---|---|
| `setup-host.sh` | mini | Install Tart, pull the base image into `/Volumes/Dev/tart`, make the VM SSH key. Idempotent. |
| `make-golden.sh` | mini | Build `sh-golden`: base clone, SSH key, TCC pre-grants, quiet desktop. About 70 s, no manual steps. |
| `run-e2e.sh` | Air | One test run: sync, clone, boot, install apps, grant, run, collect, delete. |
| `host-run.sh` | mini | The mini-side half of `run-e2e.sh`. |
| `vmssh.sh` | mini | `ssh` into a running VM by name with the dedicated key. |
| `guest/grant-tcc.sh` | VM (root) | Writes TCC.db rows for an app bundle, bundle id or binary path. |
| `smoke/` | Air | Smoke app: SCK frame to PNG, synthetic click and typing into TextEdit, AX and file readback. |
| `common.sh` | both | Defaults (host alias, paths, VM size). Override with env vars. |

## One-time setup

```sh
# from the Air
rsync -a scripts/vm/ mini:/Volumes/Dev/tart/second-hand/scripts/
ssh mini /Volumes/Dev/tart/second-hand/scripts/setup-host.sh     # ~20 min, mostly the 25 GB pull
ssh mini /Volumes/Dev/tart/second-hand/scripts/make-golden.sh    # ~70 s; --force to rebuild
```

## Daily use

```sh
scripts/vm/run-e2e.sh --smoke                     # build and run the smoke test (~55 s)
scripts/vm/run-e2e.sh --app ".derived/Build/Products/Debug/Second Hand.app" \
  --cmd 'open -W -a "Second Hand" --args --selftest "$RESULTS"'
scripts/vm/run-e2e.sh --app A.app --app ProvingGround.app --cmd-file tests/e2e/x.sh
scripts/vm/run-e2e.sh --proving-ground --seed 7 --seed 42   # Proving Ground, real CGEvents (~4 min)
```

`--proving-ground` builds Proving Ground and `pg-driver` on the Air, installs the
app in `/Applications` and the driver plus `selftest.sh` in `~/tools`, grants
`pg-driver` and `/usr/libexec/sshd-keygen-wrapper` by path (a CLI started over
SSH is attributed to sshd-keygen-wrapper by TCC), then per seed runs
`selftest.sh --cgevent` (10 scenarios, right and wrong) plus a 10-trial
`reaction` run for latency. `e2e/pg-summary.py` prints pass/fail per scenario,
the synthetic-event fields and reaction p50/p90. Generic hooks in `host-run.sh`:
`<run-dir>/tools/` goes to `~/tools`, `<run-dir>/grant-paths.txt` lists binaries
to grant by path.

### Live test suites

```sh
scripts/vm/run-e2e.sh --live-tests                  # both suites (~70 s from the Air)
scripts/vm/run-e2e.sh --live-tests --suite input    # SH_LIVE_INPUT=1, --filter LiveInput
scripts/vm/run-e2e.sh --live-tests --suite capture  # SH_LIVE_CAPTURE=1, --filter LiveCaptureTests
```

The package is synced to `$SH_DIR/live/pkg` on the mini and built there
(`swift build --build-tests`, same arch and macOS family as the guest). The host's
Xcode is shared into the VM read-only (`SHARE_XCODE=1` in `host-run.sh`) and
symlinked at the same absolute path, so the bundle's rpaths resolve. The guest
copies the package to the same path and runs the bundle with SwiftPM's
`swiftpm-testing-helper` (plus the `DYLD_*` paths `swift test` would set): `swift
test` itself would call `xcrun`, which refuses to run until the Xcode license is
accepted inside the guest. TCC attributes a process started over SSH to
`/usr/libexec/sshd-keygen-wrapper`, so that path gets all four grants
(`grant-paths.txt`). Logs come back as `live-input.log` / `live-capture.log` next
to `cmd.out` and a screenshot after each suite.

### The real agent on Proving Ground

```sh
scripts/vm/run-e2e.sh --agent --setup anthropic-fast --seed 7 --seed 42        # all 10 scenarios
scripts/vm/run-e2e.sh --agent --setup scripts/vm/e2e/setups/haiku-dev.json --scenario form
scripts/vm/run-e2e.sh --agent --setup anthropic-fast --classic --scenario form  # classic loop
SH_OLLAMA_SSH_HOST=user@host scripts/vm/run-e2e.sh --agent --setup local --model-tunnel  # Ollama on another machine
python3 scripts/vm/e2e/agent-summary.py .derived/e2e/<a> .derived/e2e/<b> --out <dir>  # merge runs
```

`--agent` builds Proving Ground here and `secondhand` (release) on the VM host,
installs both, grants `sshd-keygen-wrapper` and `~/tools/secondhand` by path, then
per scenario and seed (`e2e/agent.sh`): starts Proving Ground, reads
`task.json`'s instruction, runs `secondhand run "<instruction>" --setup ...
--latency-json --audit --auto-deny-confirms --timeout <scenario timeout>`, and
waits for whichever ends first. When Proving Ground grades the run it exits, and
the agent is stopped (Ctrl-C); when the agent ends first, Proving Ground gets a
moment to grade and is then quit (graded like a timeout). Pass is Proving
Ground's own grade. Per run, `agent/<scenario>-s<seed>[-classic]/` holds
`pg/{task,state,result}.json`, `latency.json`, `audit.jsonl`, `secondhand.log`,
`final.png` and `run.json`; `e2e/agent-summary.py` writes `summary.md` and
`summary.json` (pass per scenario, frame→first command and turn p50/p90, task
time, turns, tokens and cost per role, prompts). Reaction runs 5 trials and
grounding 3 rounds (`REACTION_TRIALS`, `GROUNDING_TRIALS`).

**Keys.** The Anthropic key is read from this Mac's Keychain into a shell variable
and sent as `NAME=value` on stdin: `run-e2e.sh` → `host-run.sh` (`SECRETS_STDIN=1`)
→ the VM command's SSH session (`VMSSH_STDIN=1`) → `agent.sh`, which exports it.
It is never an argument, a file or a log line, and `run-e2e.sh` greps the returned
results for it (fails and deletes them if found). The clone is deleted after the run.

**Stopping.** `--stop-at planner|actor|typing|watcher` (repeatable) sends SIGINT to a
real run in that phase and reports the time to exit, plus any input Proving Ground
received after the signal. It fails at 5 s or if input arrives after the exit.

**Local models.** `--model-tunnel` needs `SH_OLLAMA_SSH_HOST=user@host`, the SSH
login of the machine running Ollama (set it in your shell; there is no default, and
it does not belong in the repo). It starts a throwaway ssh-agent with this
Mac's key, forwards it to the VM host, which opens `127.0.0.1:11435 → host's
127.0.0.1:11434` on its loopback; the VM command's SSH session carries it into the
VM (`REVERSE_PORT`), and `--base-url` defaults to `http://127.0.0.1:11435/v1`. No
port is opened on any interface.

- The command runs in the VM as `admin`, inside the auto-login GUI session, so
  `open` works. `$RESULTS` is the folder to write into. `$APPS` lists the
  installed paths.
- Results land in `.derived/e2e/<timestamp>/`: everything in `$RESULTS`, plus
  `screenshot-final.png`, `timings.txt`, `cmd.out`, `grant.log`, `vm.log`.
- The exit status is the command's exit status.
- `--keep` leaves the clone running for debugging. Then
  `ssh mini '/Volumes/Dev/tart/second-hand/scripts/vmssh.sh sh-e2e-<ts>'`,
  and `tart stop` / `tart delete` it after.
- `--no-regrant` skips the per-run grant and relies only on the golden rows.

Measured on the M1 mini (8 GB, VM at 4 CPU / 4 GB): clone 0-1 s (APFS
copy-on-write), boot to SSH plus GUI session 14-25 s, whole smoke run about
45-55 s from the Air. Disk: about 33 GB on `/Volumes/Dev` for the base image.
The golden image and each clone share its blocks.

## Why these choices

- **Tart.** It runs on Virtualization.framework, keeps VMs as plain directories
  under `TART_HOME`, clones by APFS copy-on-write (0 s), and its Cirrus images
  come ready for automation: auto-login as `admin`/`admin`, Remote Login on, a
  guest agent (`tart exec`), passwordless sudo. Installed only through
  Homebrew; `setup-host.sh` checks the Cirrus Labs Developer ID signature.
  Tart's formula now lives in the `openai/tools` tap (the `cirruslabs/cli` tap
  README says so). The formula depends on `softnet`, which only builds on
  macOS 26, so on the mini's macOS 15 it installs with
  `--ignore-dependencies`. We use the default NAT network, which does not
  need softnet.
- **Base image `ghcr.io/cirruslabs/macos-sequoia-base`.** The guest can't run a
  newer macOS than the host, and the mini runs 15.7. The image is 15.7.7.
- **TCC by writing TCC.db.** The Cirrus base image already ships with **SIP
  disabled**, so the system and user TCC.db are writable as root and no
  recovery-mode step is needed. This is what works on macOS 15 in a VM:
  - `kTCCServiceScreenCapture`, `kTCCServiceAccessibility`,
    `kTCCServiceListenEvent` and `kTCCServicePostEvent` rows go in
    `/Library/Application Support/com.apple.TCC/TCC.db`, and
    `kTCCServiceMicrophone` goes in the user's TCC.db. Each row has
    `auth_value=2` and the client's code requirement as the `csreq` blob
    (`csreq -r- -b`). Then `killall tccd`.
  - Grants survive shutdown, clone and boot. A negative control (rows deleted)
    makes every preflight return false and brings up the screen-recording
    prompt, so the rows really are what grants access.
  - The macOS 15 periodic screen-recording re-prompt didn't appear in testing.
    `grant-tcc.sh` also writes a far-future date to `ScreenCaptureApprovals.plist`
    for each app it grants by path, as a guard.
  - A PPPC profile was not needed. On macOS 15 one only applies through MDM,
    and it can't grant Screen Recording anyway. Clicking through System
    Settings over VNC was not needed either.
- **Signing and grants: two layers.**
  1. The golden image pre-grants `com.ben4mn.secondhand`, `.smoke` and
     `.provingground` with the **Apple Development** designated requirement
     (bundle id plus certificate CN, Apple anchor). That requirement stays the
     same across builds and across copies to another Mac, so any build signed on
     the Air with that identity matches without re-granting. The smoke test
     passes with `--no-regrant`, which proves it.
  2. Each run also re-grants from the installed bundle's **actual** signature.
     That covers ad-hoc builds (`CODE_SIGNING_ALLOWED=NO`, or "Sign to Run
     Locally"), whose requirement is a per-build cdhash, and any new bundle id.
     The current Debug build of Second Hand is ad-hoc signed, and in the VM it
     shows all four permissions as Granted this way.
  So either signing works. Apple Development is the robust choice for tests
  that must not depend on the per-run grant.
- **Copying apps in.** `rsync` Air to mini, then the run folder is shared into
  the VM (`tart run --dir`) and `ditto`'d into `/Applications`. Copying keeps
  the signature, so the requirement is unchanged. Results go back the same way.
- **Audio.** The VM has an "Apple Virtual Sound Device" with an input. The
  microphone is authorized, but there's no real sound source: the mini has no
  mic and runs headless. Tests that need speech should inject audio from a
  file (a test hook in the app that reads a WAV instead of the input device),
  not depend on the VM mic.

## If a future base image ships with SIP on

`make-golden.sh` stops and prints the steps. The recovery Terminal needs a GUI
on the mini's own screen:

```sh
tart run sh-golden-build --recovery
# Options > Continue > admin/admin > Utilities > Terminal
csrutil disable   # y, admin/admin
shutdown -h now
```

## Housekeeping

- Everything lives in `/Volumes/Dev/tart` (`TART_HOME`): images, VMs, the key
  in `second-hand/ssh`, and the scratch run folders in `second-hand/runs`,
  which `run-e2e.sh` deletes after each run.
- List the VMs: `ssh mini 'TART_HOME=/Volumes/Dev/tart /opt/homebrew/bin/tart list'`.
  Leftover `sh-e2e-*` clones are safe to delete.
- Free the space: `tart delete sh-golden`, then `tart prune --entries caches`.
