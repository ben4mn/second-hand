#!/usr/bin/env bash
# Builds scripts/vm/smoke into .derived/vm/SecondHandSmoke.app, signed like the
# real app (Apple Development identity, hardened runtime) so TCC grants keyed to
# the designated requirement behave the same way.
# Usage: scripts/vm/smoke/build.sh [codesign-identity]   ("-" = ad-hoc)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
identity="${1:-Apple Development}"
app="$root/.derived/vm/SecondHandSmoke.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$here/Info.plist" "$app/Contents/Info.plist"
swiftc -O -target arm64-apple-macos14.0 \
  -o "$app/Contents/MacOS/SecondHandSmoke" "$here/main.swift" 2>&1 | grep -v '^$' || true
test -x "$app/Contents/MacOS/SecondHandSmoke"
codesign --force --options runtime --entitlements "$here/smoke.entitlements" -s "$identity" "$app"
codesign -d -r- "$app" 2>&1 | grep designated
echo "$app"
