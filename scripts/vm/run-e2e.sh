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
# Options: --keep (leave the clone for debugging; delete with `tart delete`)
#          --no-regrant (skip per-run TCC grants; tests the golden pre-grants)
# In the VM the command runs as admin with $RESULTS (write files there) and
# $APPS (installed paths). Exit status is the command's exit status.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
. "$here/common.sh"

apps=(); cmd=""; keep=""; noregrant=""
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
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) die "unknown arg $1" ;;
  esac
done
[ -n "$cmd" ] || die "need --cmd, --cmd-file or --smoke"

ts=$(date +%Y%m%d-%H%M%S)
out="$root/.derived/e2e/$ts"; mkdir -p "$out"
rdir="$SH_DIR/runs/$ts"
log "run $ts -> $out"

# Host-side scripts and guest helpers are synced every run (small).
ssh "$VM_HOST" "mkdir -p '$SH_DIR/scripts' '$rdir/apps' '$rdir/results'"
rsync -a --delete "$here/" "$VM_HOST:$SH_DIR/scripts/" --exclude smoke
for a in "${apps[@]}"; do
  [ -d "$a" ] || die "no such app: $a"
  rsync -a "$a" "$VM_HOST:$rdir/apps/"
done
printf '%s\n' "$cmd" | ssh "$VM_HOST" "cat > '$rdir/cmd.sh'"

rc=0
ssh "$VM_HOST" "${keep:+KEEP_VM=1 }${noregrant:+NO_REGRANT=1 }'$SH_DIR/scripts/host-run.sh' '$rdir'" || rc=$?
rsync -a "$VM_HOST:$rdir/results/" "$out/"
ssh "$VM_HOST" "rm -rf '$rdir'"
log "results: $out (exit $rc)"
cat "$out/timings.txt" 2>/dev/null || true
exit $rc
