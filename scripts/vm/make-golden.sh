#!/usr/bin/env bash
# Runs ON the VM host (Mac mini). Builds the golden image $GOLDEN_VM from
# $BASE_IMAGE, end to end, with no manual steps on the Cirrus Sequoia image:
#   1. clone base -> sh-golden-build, set CPU/RAM/display
#   2. boot headless, install our SSH key (via tart exec, the image's guest agent)
#   3. check SIP is disabled (the Cirrus base image ships with SIP off)
#   4. copy guest helpers to ~/sh-vm and pre-grant TCC to our bundle ids
#   5. quiet the desktop (no sleep, screensaver, updates, window restore)
#   6. shut down cleanly and rename to $GOLDEN_VM
# Usage (from the Air): rsync scripts/vm to the mini, then
#   ssh mini /Volumes/Dev/tart/second-hand/scripts/make-golden.sh [--force]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
. "$here/common.sh"

# Bundle ids granted up front, and the signing certificate they are signed
# with. Apple Development DRs are stable across builds (they pin the cert's
# CN, not a hash), so a fresh build from the Air matches these rows.
: "${GRANT_IDS:=com.ben4mn.secondhand com.ben4mn.secondhand.smoke com.ben4mn.secondhand.provingground}"
: "${CERT_CN:=Apple Development: Ben Foreman (777V4K8GHG)}"

build=sh-golden-build
if vm_exists "$GOLDEN_VM"; then
  [ "${1:-}" = --force ] || { log "$GOLDEN_VM exists; pass --force to rebuild"; exit 0; }
fi
vm_exists "$BASE_IMAGE" || die "base image missing; run setup-host.sh"
[ -f "$SH_DIR/ssh/id_ed25519" ] || die "no VM ssh key; run setup-host.sh"

tart stop "$build" >/dev/null 2>&1 || true
tart delete "$build" >/dev/null 2>&1 || true
tart clone "$BASE_IMAGE" "$build"
tart set "$build" --cpu "$VM_CPU" --memory "$VM_MEM" --display "$VM_DISPLAY"
trap 'tart stop "$build" >/dev/null 2>&1 || true' EXIT

t0=$(date +%s)
nohup tart run --no-graphics "$build" > "$SH_DIR/$build.log" 2>&1 &
tart ip "$build" --wait 180 >/dev/null || die "VM got no IP"
pub=$(cat "$SH_DIR/ssh/id_ed25519.pub")
for _ in $(seq 1 60); do tart exec "$build" true 2>/dev/null && break; sleep 2; done
if tart exec "$build" true 2>/dev/null; then
  tart exec "$build" sh -c "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '$pub' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
else
  log "guest agent not answering; using the image password over ssh"
  VM_PASSWORD="${VM_PASSWORD:-admin}" "$here/vmssh.sh" "$build" \
    "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '$pub' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
fi
VS() { "$here/vmssh.sh" "$build" "$@"; }
VS true || die "key ssh failed"
log "booted and reachable in $(( $(date +%s) - t0 ))s"

if ! VS csrutil status | grep -q disabled; then
  cat >&2 <<'MSG'
MANUAL STEP (only if a future base image ships with SIP on): TCC.db is
read-only while SIP is enabled. On the mini's screen (needs its GUI):
  tart stop sh-golden-build; tart run sh-golden-build --recovery
  recoveryOS: Options > Continue > admin/admin > Utilities > Terminal
    csrutil disable     (y, then admin/admin)
    shutdown -h now
Then update BASE_IMAGE to that VM (tart clone sh-golden-build sh-base-sipoff;
BASE_IMAGE=sh-base-sipoff) and rerun make-golden.sh --force.
MSG
  die "SIP enabled"
fi

# Guest helpers.
tar -C "$here/guest" -cf - . | ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  -i "$SH_DIR/ssh/id_ed25519" "$VM_USER@$(tart ip "$build")" 'mkdir -p ~/sh-vm && tar -C ~/sh-vm -xf - && chmod +x ~/sh-vm/*.sh'

# Pre-grants keyed to bundle id + Apple Development DR.
args=()
for id in $GRANT_IDS; do
  args+=(--id "$id" --req "identifier \"$id\" and anchor apple generic and certificate leaf[subject.CN] = \"$CERT_CN\" and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */")
done
q=$(printf '%q ' "${args[@]}")
VS "sudo ~/sh-vm/grant-tcc.sh $q"

# A calm, deterministic desktop.
VS 'set -e
sudo pmset -a sleep 0 displaysleep 0 disksleep 0 >/dev/null
defaults -currentHost write com.apple.screensaver idleTime -int 0
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
defaults write -g NSQuitAlwaysKeepsWindows -bool false
defaults write com.apple.TextEdit NSShowAppCentricOpenPanelInsteadOfUntitledFile -bool false
defaults write com.apple.loginwindow TALLogoutSavesState -bool false
mkdir -p ~/results'

VS 'sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "select service, client from access where client like \"com.ben4mn%\""'
log "shutting down"
VS 'sudo shutdown -h now' || true
for _ in $(seq 1 60); do [ "$(vm_state "$build")" = stopped ] && break; sleep 2; done
tart stop "$build" >/dev/null 2>&1 || true
trap - EXIT

tart delete "$GOLDEN_VM" >/dev/null 2>&1 || true
tart rename "$build" "$GOLDEN_VM"
log "golden image ready: $GOLDEN_VM ($(( $(date +%s) - t0 ))s)"
tart list
