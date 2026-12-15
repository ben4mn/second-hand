#!/usr/bin/env bash
# Runs ON the VM host. ssh into a running VM with the dedicated key.
#   vmssh.sh <vm-name> [command...]
# First contact (before our key is installed) uses the image's default
# password through SSH_ASKPASS, so no sshpass is needed.
set -euo pipefail
. "$(dirname "$0")/common.sh"
vm="$1"; shift
ip=$(tart ip "$vm" --wait 120) || die "no IP for $vm"
opts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15)
if [ -n "${VM_PASSWORD:-}" ]; then
  askpass=$(mktemp); printf '#!/bin/sh\necho "%s"\n' "$VM_PASSWORD" > "$askpass"; chmod 700 "$askpass"
  trap 'rm -f "$askpass"' EXIT
  SSH_ASKPASS="$askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 \
    ssh "${opts[@]}" -o PubkeyAuthentication=no "$VM_USER@$ip" "$@" </dev/null
else
  # VMSSH_STDIN=1 passes stdin through (secrets for cmd.sh); otherwise -n.
  nflag=(-n); [ -n "${VMSSH_STDIN:-}" ] && nflag=()
  # VMSSH_REVERSE=port: the VM's 127.0.0.1:port reaches this host's 127.0.0.1:port.
  [ -n "${VMSSH_REVERSE:-}" ] && opts+=(-o ExitOnForwardFailure=yes -R "127.0.0.1:$VMSSH_REVERSE:127.0.0.1:$VMSSH_REVERSE")
  ssh ${nflag[@]+"${nflag[@]}"} "${opts[@]}" -o BatchMode=yes -i "$SH_DIR/ssh/id_ed25519" "$VM_USER@$ip" "$@"
fi
