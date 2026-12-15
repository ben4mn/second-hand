# Shared settings for scripts/vm/*.sh. Sourced, not run.
# Override any of these in the environment.
: "${VM_HOST:=mini}"                                  # ssh alias of the VM host (Mac mini)
: "${TART_HOME:=/Volumes/Dev/tart}"                   # all VM storage lives here, never on the internal disk
: "${SH_DIR:=$TART_HOME/second-hand}"                 # our runs, keys, logs
: "${BASE_IMAGE:=ghcr.io/cirruslabs/macos-sequoia-base:latest}"
: "${BASE_VM:=sh-base}"                               # local clone of BASE_IMAGE we customise
: "${GOLDEN_VM:=sh-golden}"                           # SIP off + TCC grants; never booted by tests
: "${VM_CPU:=4}"
: "${VM_MEM:=4096}"
: "${VM_DISPLAY:=1440x900}"
: "${VM_USER:=admin}"                                 # Cirrus image default account (admin/admin)
export TART_HOME
PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
vm_state() { tart list 2>/dev/null | awk -v n="$1" '$2==n{print $NF; exit}'; }   # running|stopped|"" (missing)
vm_exists() { [ -n "$(vm_state "$1")" ]; }
