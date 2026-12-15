#!/usr/bin/env bash
# Runs ON the VM host. One disposable test run:
#   clone golden -> boot headless -> install apps -> grant -> run command
#   -> screenshot -> collect results -> stop -> delete clone.
# Usage: host-run.sh <run-dir>
#   <run-dir>/apps/*.app   apps to install into /Applications in the VM
#   <run-dir>/tools/       optional; copied to ~/tools in the VM
#   <run-dir>/grant-paths.txt  optional; binaries to grant TCC by path
#   SHARE_XCODE=1          share the host's Xcode read-only into the VM at the
#                          same absolute path, and export DEVELOPER_DIR to cmd.sh
#   <run-dir>/cmd.sh       script to run in the VM as $VM_USER (GUI session);
#                          gets RESULTS=<dir> and APPS="<paths>" in its env
#   <run-dir>/results/     filled with whatever cmd.sh writes to $RESULTS,
#                          plus screenshot-*.png, timings.txt, vm.log
#   REVERSE_PORT=n         the command's SSH session forwards the VM's 127.0.0.1:n
#                          to this host's 127.0.0.1:n (a model server tunnel)
#   SECRETS_STDIN=1        read NAME=value lines from stdin (never a file or an
#                          argument) and hand them to cmd.sh on its stdin, with
#                          SH_SECRETS=1 set; cmd.sh exports them itself
set -uo pipefail
. "$(dirname "$0")/common.sh"
secrets=""
if [ -n "${SECRETS_STDIN:-}" ]; then secrets=$(cat); fi
run="${1:?run dir}"; run=$(cd "$run" && pwd)
name="sh-e2e-$(basename "$run")"
res="$run/results"; mkdir -p "$res"
T() { echo "$1 $(( $(date +%s) - t0 ))s" >> "$res/timings.txt"; log "$1 $(( $(date +%s) - t0 ))s"; }
VS() { "$(dirname "$0")/vmssh.sh" "$name" "$@"; }

cleanup() {
  tart stop "$name" >/dev/null 2>&1 || true
  [ -n "${KEEP_VM:-}" ] || tart delete "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

vm_exists "$GOLDEN_VM" || die "no $GOLDEN_VM; run make-golden.sh first"
t0=$(date +%s); tart clone "$GOLDEN_VM" "$name" || die "clone failed"; T clone
t0=$(date +%s)
dirs=(--dir="run:$run"); xdev=""
if [ -n "${SHARE_XCODE:-}" ]; then
  xdev=$(xcode-select -p)                     # .../Xcode-N.app/Contents/Developer
  xapp=${xdev%/Contents/Developer}
  dirs+=(--dir="xcode:$(dirname "$xapp"):ro")
fi
nohup tart run --no-graphics "${dirs[@]}" "$name" > "$res/vm.log" 2>&1 &
for _ in $(seq 1 90); do VS true 2>/dev/null && break; sleep 2; done
VS true || die "VM never answered ssh"
# Wait until the auto-login GUI session (Dock, Finder) is up.
VS 'for i in $(seq 1 60); do pgrep -x Dock >/dev/null && pgrep -x Finder >/dev/null && exit 0; sleep 1; done; exit 1' || die "no GUI session"
T boot-to-ssh-and-gui

share='/Volumes/My Shared Files/run'
# Fresh guest helpers every run, so golden never needs a rebuild for them.
cp -R "$(dirname "$0")/guest" "$run/guest"
VS "mkdir -p ~/sh-vm && cp '$share'/guest/* ~/sh-vm/ && chmod +x ~/sh-vm/*.sh" || die "guest helpers"
: > "$res/installed.txt"
if compgen -G "$run/apps/*.app" >/dev/null; then
  VS "set -e; for a in \"$share\"/apps/*.app; do [ -e \"\$a\" ] || continue; sudo rm -rf \"/Applications/\$(basename \"\$a\")\"; sudo ditto \"\$a\" \"/Applications/\$(basename \"\$a\")\"; sudo xattr -dr com.apple.quarantine \"/Applications/\$(basename \"\$a\")\" || true; echo \"/Applications/\$(basename \"\$a\")\"; done" > "$res/installed.txt" || die "install failed"
fi
apps=""; while IFS= read -r a; do [ -n "$a" ] && apps+="$(printf '%q' "$a") "; done < "$res/installed.txt"
# Re-grant from the installed bundles' real signatures. Golden already has
# grants for the known bundle ids; this covers re-signed or new apps.
[ -n "$apps" ] && [ -z "${NO_REGRANT:-}" ] && VS "sudo ~/sh-vm/grant-tcc.sh $apps" >> "$res/grant.log" 2>&1
# Extra files (CLI tools, scripts) in <run-dir>/tools go to ~/tools in the VM.
if [ -d "$run/tools" ]; then
  VS "rm -rf ~/tools && ditto '$share/tools' ~/tools && xattr -dr com.apple.quarantine ~/tools 2>/dev/null; true" || die "tools install failed"
fi
# Binaries granted by path, one per line in <run-dir>/grant-paths.txt (~ is the
# VM user's home). A CLI started over SSH is attributed to
# /usr/libexec/sshd-keygen-wrapper by TCC, so list that too when it posts events.
if [ -f "$run/grant-paths.txt" ]; then
  gp=""; while IFS= read -r p; do [ -n "$p" ] && gp+="--path $p "; done < "$run/grant-paths.txt"
  [ -n "$gp" ] && { VS "sudo ~/sh-vm/grant-tcc.sh $gp" >> "$res/grant.log" 2>&1 || die "path grants failed"; }
fi
# Host Xcode at the same absolute path in the guest, so binaries built on the
# host (rpaths into the toolchain) run unchanged.
if [ -n "$xdev" ]; then
  xparent=$(dirname "$xapp")
  VS "sudo mkdir -p '$(dirname "$xparent")' && sudo ln -sfn '/Volumes/My Shared Files/xcode' '$xparent' && test -x '$xdev/usr/bin/xcodebuild'" || die "xcode share"
fi
T install-and-grant

rc=0
if [ -f "$run/cmd.sh" ]; then
  envs="RESULTS=~/results APPS=$(printf '%q' "$apps") ${xdev:+DEVELOPER_DIR=$(printf '%q' "$xdev") }"
  if [ -n "$secrets" ]; then
    printf '%s\n' "$secrets" | VMSSH_REVERSE="${REVERSE_PORT:-}" VMSSH_STDIN=1 VS "mkdir -p ~/results && SH_SECRETS=1 ${envs}bash '$share/cmd.sh'" > "$res/cmd.out" 2>&1 || rc=$?
  else
    VMSSH_REVERSE="${REVERSE_PORT:-}" VS "mkdir -p ~/results && ${envs}bash '$share/cmd.sh'" > "$res/cmd.out" 2>&1 || rc=$?
  fi
fi
secrets=""
T command
VS "/usr/sbin/screencapture -x ~/results/screenshot-final.png" >/dev/null 2>&1 || true
VS "cp -R ~/results/. '$share/results/'" || true
echo "exit=$rc" >> "$res/timings.txt"
exit $rc
