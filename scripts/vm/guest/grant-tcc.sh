#!/bin/bash
# Runs INSIDE the test VM as root (sudo), with SIP disabled.
# Writes TCC grants for a live computer-use agent directly into TCC.db.
#
#   grant-tcc.sh /Applications/Foo.app [...]        grant to these bundles, csreq from their signature
#   grant-tcc.sh --id com.x.y --req 'designated...'  grant to a bundle id before it is installed
#   grant-tcc.sh --path /usr/libexec/sshd-keygen-wrapper   grant to a binary by path
#
# Services: ScreenCapture, Accessibility, ListenEvent, PostEvent (system db)
#           Microphone (user db of $GUEST_USER)
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
csrutil status | grep -q disabled || { echo "SIP is enabled; TCC.db is read-only" >&2; exit 1; }

GUEST_USER="${GUEST_USER:-admin}"
SYS_DB="/Library/Application Support/com.apple.TCC/TCC.db"
USER_DB="/Users/$GUEST_USER/Library/Application Support/com.apple.TCC/TCC.db"
SYS_SERVICES="kTCCServiceScreenCapture kTCCServiceAccessibility kTCCServiceListenEvent kTCCServicePostEvent"
USER_SERVICES="kTCCServiceMicrophone"

req_hex() {  # designated requirement text -> csreq blob hex
  local tmp; tmp=$(mktemp)
  printf '%s' "$1" | csreq -r- -b "$tmp"
  xxd -p "$tmp" | tr -d '\n'
  rm -f "$tmp"
}

upsert() {  # db service client client_type csreq_hex
  local db="$1" svc="$2" client="$3" ctype="$4" hex="$5" now
  now=$(date +%s)
  sqlite3 "$db" "INSERT OR REPLACE INTO access
    (service, client, client_type, auth_value, auth_reason, auth_version, csreq,
     policy_id, indirect_object_identifier_type, indirect_object_identifier,
     indirect_object_code_identity, flags, last_modified, pid, pid_version, boot_uuid, last_reminded)
    VALUES ('$svc', '$client', $ctype, 2, 4, 1, X'$hex',
     NULL, 0, 'UNUSED', NULL, 0, $now, NULL, NULL, 'UNUSED', $now);"
}

grant() {  # client client_type requirement-text [exe-path]
  local client="$1" ctype="$2" req="$3" exe="${4:-}" hex
  hex=$(req_hex "$req")
  for s in $SYS_SERVICES; do upsert "$SYS_DB" "$s" "$client" "$ctype" "$hex"; done
  if [ -f "$USER_DB" ]; then
    for s in $USER_SERVICES; do upsert "$USER_DB" "$s" "$client" "$ctype" "$hex"; done
  fi
  # macOS 15 re-asks screen-recording apps periodically ("... is requesting to
  # bypass the system private window picker"). Pre-approve far in the future.
  if [ -n "$exe" ]; then
    local plist="/Users/$GUEST_USER/Library/Group Containers/group.com.apple.replayd/ScreenCaptureApprovals.plist"
    sudo -u "$GUEST_USER" mkdir -p "$(dirname "$plist")"
    sudo -u "$GUEST_USER" defaults write "$plist" "$exe" -date "4000-01-01 00:00:00 +0000"
  fi
  echo "granted: $client"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --id)   grant "$2" 0 "$4"; shift 4 ;;           # --id BID --req REQ
    --path) grant "$2" 1 "$(codesign -d -r- "$2" 2>&1 | sed -n 's/^#* *designated => //p')" "$2"; shift 2 ;;
    *)
      app="${1%/}"
      bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
      exe="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
      req=$(codesign -d -r- "$app" 2>&1 | sed -n 's/^#* *designated => //p')
      [ -n "$req" ] || { echo "no designated requirement for $app (unsigned?)" >&2; exit 1; }
      grant "$bid" 0 "$req" "$exe"; shift ;;
  esac
done

# Make tccd drop its cache.
killall tccd 2>/dev/null || true
