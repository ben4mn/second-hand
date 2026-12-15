#!/usr/bin/env bash
# Runs ON the VM host (the Mac mini). Idempotent.
#  - installs Tart through Homebrew
#  - pulls the Cirrus macOS 15 base image into $TART_HOME (on /Volumes/Dev)
#  - makes a dedicated SSH key for talking to the VMs
# Usage (from the Air): rsync -a scripts/vm/ mini:/Volumes/Dev/tart/second-hand/scripts/
#   ssh mini /Volumes/Dev/tart/second-hand/scripts/setup-host.sh
set -euo pipefail
# shellcheck source=common.sh
if [ -f "$(dirname "$0")/common.sh" ]; then . "$(dirname "$0")/common.sh"; else
  # piped through ssh: inline defaults
  TART_HOME="${TART_HOME:-/Volumes/Dev/tart}"; SH_DIR="${SH_DIR:-$TART_HOME/second-hand}"
  BASE_IMAGE="${BASE_IMAGE:-ghcr.io/cirruslabs/macos-sequoia-base:latest}"
  export TART_HOME; PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
  log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }; die() { log "ERROR: $*"; exit 1; }
fi

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "needs an Apple silicon Mac"
command -v brew >/dev/null || die "Homebrew not found (expected /opt/homebrew/bin/brew)"
[ -d "$(dirname "$TART_HOME")" ] || die "$(dirname "$TART_HOME") is not mounted"
mkdir -p "$TART_HOME" "$SH_DIR/runs" "$SH_DIR/ssh"

# Tart moved from the cirruslabs/cli tap to openai/tools (tap README says so).
# Its formula depends on softnet, which only builds on macOS 26; we use the
# default NAT network, so skip that dependency on older hosts.
if ! command -v tart >/dev/null; then
  brew tap openai/tools
  brew trust --formula openai/tools/tart || true   # Homebrew 6 tap trust, this formula only
  if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ]; then
    brew trust --formula openai/tools/softnet || true
    brew install openai/tools/tart
  else
    brew install --ignore-dependencies openai/tools/tart
  fi
fi
sig=$(codesign -dv --verbose=2 "$(brew --prefix)/opt/tart/libexec/tart.app" 2>&1 || true)
case "$sig" in *"Developer ID Application: Cirrus Labs"*) ;; *) die "tart.app is not signed by Cirrus Labs" ;; esac
log "tart $(tart --version)"

if ! tart list | awk -v n="$BASE_IMAGE" '$2==n{f=1} END{exit !f}'; then
  log "pulling $BASE_IMAGE into $TART_HOME (~25 GB compressed, ~45 GB on disk)"
  tart pull "$BASE_IMAGE"
fi
log "base image present"

[ -f "$SH_DIR/ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -C second-hand-vm -f "$SH_DIR/ssh/id_ed25519"
log "VM ssh key: $SH_DIR/ssh/id_ed25519"
df -h "$TART_HOME" | tail -1
