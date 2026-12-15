#!/usr/bin/env bash
# Runs on the Air (or any Mac that can `ssh mini`).
# Clones the golden VM on the mini, boots it headless, installs the given
# app(s), runs a command in the VM's GUI session, copies results/ and
# screenshots back to .derived/e2e/<timestamp>/, then deletes the clone.
#
# Usage:
#   scripts/vm/run-e2e.sh --smoke                         # build + run the smoke test
#   scripts/vm/run-e2e.sh --app "path/Second Hand.app" [--app Other.app] \
#                         --cmd 'open -W -a "Second Hand" --args --selftest "$RESULTS"'
#   scripts/vm/run-e2e.sh ... --cmd-file tests/e2e/foo.sh
#   scripts/vm/run-e2e.sh --proving-ground [--seed N]...  # build Proving Ground + pg-driver, run
#                         selftest.sh --cgevent (10 scenarios, right and wrong) per seed (default 7)
#   scripts/vm/run-e2e.sh --live-tests [--suite input|capture]...  # build the package's
#                         tests on the VM host, run the SH_LIVE_* suites in the VM
#   scripts/vm/run-e2e.sh --agent --setup <preset> [--scenario s]... [--seed n]... [--classic]
#                         [--base-url URL] [--max-turns N]   # the real agent (`secondhand run`)
#                         on Proving Ground; summary.md/summary.json in the results folder.
#                         API keys go from the Keychain to the guest over stdin only.
#                         --model-tunnel: reach an OpenAI-compatible server on
#                         $SH_OLLAMA_SSH_HOST (user@host, required)'s 127.0.0.1:11434 (Ollama) from the VM at
#                         127.0.0.1:11435 over SSH tunnels (VM -> VM host -> host); no ports open.
#                         --stop-at <phase> (planner|actor|typing|watcher, repeatable): instead of
#                         the scenarios, send SIGINT in that phase and time the stop.
# Options: --keep (leave the clone for debugging; delete with `tart delete`)
#          --no-regrant (skip per-run TCC grants; tests the golden pre-grants)
# In the VM the command runs as admin with $RESULTS (write files there) and
# $APPS (installed paths). Exit status is the command's exit status.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
. "$here/common.sh"

apps=(); cmd=""; keep=""; noregrant=""; pg=""; seeds=(); livetests=""; suites=()
agent=""; setup=""; scenarios=(); classic=""; baseurl=""; maxturns=""; tunnel=""; stops=()
while [ $# -gt 0 ]; do
  case "$1" in
    --app) apps+=("${2%/}"); shift 2 ;;
    --cmd) cmd="$2"; shift 2 ;;
    --cmd-file) cmd="$(cat "$2")"; shift 2 ;;
    --keep) keep=1; shift ;;
    --no-regrant) noregrant=1; shift ;;   # rely only on the golden pre-grants
    --smoke)
      smoke=$("$here/smoke/build.sh" | tail -1)
      apps+=("$smoke")
      cmd='open -W -n "/Applications/SecondHandSmoke.app" --args --out "$RESULTS"; cat "$RESULTS/smoke.json"; python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))[\"pass\"] else 1)" "$RESULTS/smoke.json"'
      shift ;;
    --proving-ground) pg=1; shift ;;
    --seed) seeds+=("$2"); shift 2 ;;
    --live-tests) livetests=1; shift ;;
    --suite) suites+=("$2"); shift 2 ;;
    --agent) agent=1; shift ;;
    --setup) setup="$2"; shift 2 ;;
    --scenario) scenarios+=("$2"); shift 2 ;;
    --classic) classic=1; shift ;;
    --base-url) baseurl="$2"; shift 2 ;;
    --max-turns) maxturns="$2"; shift 2 ;;
    --stop-at) stops+=("$2"); shift 2 ;;   # planner, actor, typing or watcher
    --model-tunnel)
      tunnel="${SH_OLLAMA_SSH_HOST:-}"
      [ -n "$tunnel" ] || die "--model-tunnel needs SH_OLLAMA_SSH_HOST=user@host (the machine running Ollama)"
      shift ;;
    -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
    *) die "unknown arg $1" ;;
  esac
done
tools=""
pgd="$root/Tools/ProvingGround"
build_pg_app() {
  (cd "$pgd" && xcodegen generate --quiet &&
    xcodebuild -project ProvingGround.xcodeproj -scheme ProvingGround -configuration Debug \
      -destination 'platform=macOS,arch=arm64' -derivedDataPath "$root/.derived" -quiet build) || die "Proving Ground build failed"
  apps+=("$root/.derived/Build/Products/Debug/Proving Ground.app")
}
if [ -n "$pg" ]; then
  # Proving Ground: the app goes to /Applications, pg-driver + selftest.sh to ~/tools.
  # pg-driver runs from the SSH session, so TCC attributes its event posting to
  # sshd-keygen-wrapper: grant that and the driver binary itself by path.
  log "building Proving Ground + pg-driver"
  (cd "$pgd" && swift build --product pg-driver >/dev/null) || die "build failed"
  build_pg_app
  tools="$root/.derived/vm/pg-tools"; rm -rf "$tools"; mkdir -p "$tools"
  cp "$pgd/.build/debug/pg-driver" "$pgd/selftest.sh" "$tools/"
  [ ${#seeds[@]} -gt 0 ] || seeds=(7)
  cmd="SEEDS='${seeds[*]}' BENCH_TRIALS=${BENCH_TRIALS:-10}
$(cat "$here/e2e/proving-ground.sh")"
fi
if [ -n "$livetests" ]; then
  # The live suites run as `swift test` from the SSH session, which TCC
  # attributes to sshd-keygen-wrapper: grant that by path. The tests are built
  # on the VM host (same arch and OS family) at a fixed path; the guest gets the
  # host Xcode read-only at the same path, so the built bundle runs unchanged.
  [ ${#suites[@]} -gt 0 ] || suites=(input capture)
  livepkg="$SH_DIR/live/pkg"
  log "building the test bundle on $VM_HOST"
  ssh "$VM_HOST" "mkdir -p '$livepkg'"
  rsync -a --delete --exclude .build --exclude .derived --exclude .git --exclude .agent-status \
    --exclude SecondHand.xcodeproj "$root/" "$VM_HOST:$livepkg/"
  ssh "$VM_HOST" "cd '$livepkg' && swift build --build-tests 2>&1 | tail -3" || die "build failed"
  cmd="PKG='$livepkg' SUITES='${suites[*]}'
$(cat "$here/e2e/live-tests.sh")"
fi
secret=""
agentpkg="$SH_DIR/agent/pkg"
if [ -n "$agent" ]; then
  # The real agent on Proving Ground. Proving Ground is built here; `secondhand` is
  # built on the VM host (same arch and OS family as the guest) and copied into the
  # run's tools/. It runs from the SSH session, so sshd-keygen-wrapper (and the binary
  # by path) get the grants.
  [ -n "$setup" ] || die "--agent needs --setup <preset|path.json>"
  [ ${#scenarios[@]} -gt 0 ] || scenarios=(reaction grounding form typing dialog scroll drag wait-load danger injection)
  [ ${#seeds[@]} -gt 0 ] || seeds=(7)
  log "building Proving Ground"
  build_pg_app
  log "building secondhand on $VM_HOST"
  ssh "$VM_HOST" "mkdir -p '$agentpkg'"
  rsync -a --delete --exclude .build --exclude .derived --exclude .git --exclude .agent-status \
    --exclude SecondHand.xcodeproj --exclude Tools "$root/" "$VM_HOST:$agentpkg/"
  ssh "$VM_HOST" "cd '$agentpkg' && swift build -c release --product secondhand 2>&1 | tail -2" || die "secondhand build failed"
  # A setup file goes along with the binary.
  setupfile=""; guestsetup="$setup"
  if [ -f "$setup" ]; then setupfile="$setup"; guestsetup='~/tools/setup.json'; fi
  # Keys: read from this Mac's Keychain into a variable, sent on stdin only.
  needkey=1
  case "$setup" in local*) needkey="" ;; esac
  if [ -n "$setupfile" ]; then grep -q anthropic "$setupfile" || needkey=""; fi
  case "$needkey" in
    "") ;;
    *) secret=$(security find-generic-password -s com.ben4mn.secondhand.apikeys -a apikey.anthropic -w 2>/dev/null) ||
         die "no Anthropic key in the Keychain (service com.ben4mn.secondhand.apikeys, account apikey.anthropic)" ;;
  esac
  tport=11435
  [ -z "$tunnel" ] || [ -n "$baseurl" ] || baseurl="http://127.0.0.1:$tport/v1"
  cmd="SCENARIOS='${scenarios[*]}' SEEDS='${seeds[*]}' SETUP='$guestsetup' CLASSIC='$classic' BASE_URL='$baseurl' MAX_TURNS='$maxturns' REACTION_TRIALS='${REACTION_TRIALS:-5}' GROUNDING_TRIALS='${GROUNDING_TRIALS:-3}'
$(cat "$here/e2e/agent.sh")"
  # Stop test instead of the scenarios: SIGINT in each phase, timed.
  [ ${#stops[@]} -eq 0 ] || cmd="STOP_PHASES='${stops[*]}' SETUP='$guestsetup' BASE_URL='$baseurl'
$(cat "$here/e2e/stop.sh")"
fi
[ -n "$cmd" ] || die "need --cmd, --cmd-file, --smoke, --proving-ground, --live-tests or --agent"

ts=$(date +%Y%m%d-%H%M%S)
out="$root/.derived/e2e/$ts"; mkdir -p "$out"
rdir="$SH_DIR/runs/$ts"
log "run $ts -> $out"

# Host-side scripts and guest helpers are synced every run (small).
ssh "$VM_HOST" "mkdir -p '$SH_DIR/scripts' '$rdir/apps' '$rdir/results'"
rsync -a --delete "$here/" "$VM_HOST:$SH_DIR/scripts/" --exclude smoke
for a in ${apps[@]+"${apps[@]}"}; do
  [ -d "$a" ] || die "no such app: $a"
  rsync -a "$a" "$VM_HOST:$rdir/apps/"
done
if [ -n "$tools" ]; then
  rsync -a "$tools/" "$VM_HOST:$rdir/tools/"
  printf '%s\n' '/usr/libexec/sshd-keygen-wrapper' '~/tools/pg-driver' | ssh "$VM_HOST" "cat > '$rdir/grant-paths.txt'"
fi
if [ -n "$livetests" ]; then
  ssh "$VM_HOST" "rsync -a '$livepkg/' '$rdir/pkg/' && echo /usr/libexec/sshd-keygen-wrapper > '$rdir/grant-paths.txt'"
fi
if [ -n "$agent" ]; then
  ssh "$VM_HOST" "mkdir -p '$rdir/tools' && cp '$agentpkg/.build/release/secondhand' '$rdir/tools/' &&
    cp -R '$agentpkg/.build/release/SecondHand_SecondHandProtocol.bundle' '$rdir/tools/' &&
    printf '%s\n' /usr/libexec/sshd-keygen-wrapper '~/tools/secondhand' > '$rdir/grant-paths.txt'"
  [ -z "$setupfile" ] || rsync -a "$setupfile" "$VM_HOST:$rdir/tools/setup.json"
fi
printf '%s\n' "$cmd" | ssh "$VM_HOST" "cat > '$rdir/cmd.sh'"

rc=0
hostenv="${livetests:+SHARE_XCODE=1 }${keep:+KEEP_VM=1 }${noregrant:+NO_REGRANT=1 }"
tunpid=""; agentpid=""
stop_tunnel() {
  [ -z "$tunpid" ] || { kill "$tunpid" 2>/dev/null; ssh -n "$VM_HOST" "pkill -f 'L 127.0.0.1:$tport:127.0.0.1:11434'" 2>/dev/null; tunpid=""; }
  [ -z "$agentpid" ] || { SSH_AGENT_PID=$agentpid ssh-agent -k >/dev/null 2>&1; agentpid=""; }
}
if [ -n "$tunnel" ]; then
  # A throwaway ssh-agent lets the VM host log in to the model host with this Mac's
  # key (agent forwarding); the forward listens on the VM host's loopback only, and
  # the command's SSH session carries it into the VM (REVERSE_PORT).
  eval "$(ssh-agent -s)" >/dev/null; agentpid=$SSH_AGENT_PID
  ssh-add -q ~/.ssh/id_ed25519 2>/dev/null || die "ssh-add failed"
  ssh -A -n "$VM_HOST" "ssh -o StrictHostKeyChecking=accept-new -o ExitOnForwardFailure=yes -N -L 127.0.0.1:$tport:127.0.0.1:11434 $tunnel" &
  tunpid=$!
  trap stop_tunnel EXIT
  for _ in $(seq 1 20); do ssh -n "$VM_HOST" "curl -sf -m 2 http://127.0.0.1:$tport/api/tags >/dev/null" && break; sleep 1; done
  ssh -n "$VM_HOST" "curl -sf -m 2 http://127.0.0.1:$tport/api/tags >/dev/null" || die "the model tunnel (SH_OLLAMA_SSH_HOST) is not answering"
  hostenv+="REVERSE_PORT=$tport "
fi
if [ -n "$secret" ]; then
  # printf is a builtin: the key is never in a command line, a file or a log.
  printf 'ANTHROPIC_API_KEY=%s\n' "$secret" | ssh "$VM_HOST" "SECRETS_STDIN=1 $hostenv'$SH_DIR/scripts/host-run.sh' '$rdir'" || rc=$?
else
  ssh -n "$VM_HOST" "$hostenv'$SH_DIR/scripts/host-run.sh' '$rdir'" || rc=$?
fi
rsync -a "$VM_HOST:$rdir/results/" "$out/"
ssh "$VM_HOST" "rm -rf '$rdir'"
stop_tunnel
log "results: $out (exit $rc)"
cat "$out/timings.txt" 2>/dev/null || true
if [ -n "$pg" ]; then python3 "$here/e2e/pg-summary.py" "$out" || rc=${rc/#0/1}; fi
if [ -n "$livetests" ]; then grep -E '^(===|exit |✔ Test run|✘)' "$out/cmd.out" || true; fi
if [ -n "$secret" ]; then
  # Leak check: the key must appear nowhere in what came back (pattern via a pipe, not argv).
  if grep -rlF -f <(printf '%s\n' "$secret") "$out" >/dev/null 2>&1; then
    log "ERROR: the API key appears in the results; deleting them"; rm -rf "$out"; rc=1
  fi
  secret=""
fi
if [ ${#stops[@]} -gt 0 ]; then
  python3 "$here/e2e/stop-summary.py" "$out" || rc=${rc/#0/1}
elif [ -n "$agent" ] && [ -d "$out/agent" ]; then
  python3 "$here/e2e/agent-summary.py" "$out" || true
fi
exit $rc
