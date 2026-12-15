#!/usr/bin/env bash
# Builds the downloadable app: dist/Second-Hand-<version>.dmg and its .sha256.
# Ad-hoc signed (no Apple certificate), Apple silicon only. The version comes from project.yml.
# Usage: scripts/release.sh
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(sed -nE 's/.*CFBundleShortVersionString: "([^"]+)".*/\1/p' project.yml)
[ -n "$VERSION" ] || { echo "no version in project.yml" >&2; exit 1; }
DERIVED=.derived-release
scripts/bootstrap.sh
# No get-task-allow: other processes could attach.
xcodebuild -project SecondHand.xcodeproj -scheme SecondHand -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" clean build \
  ARCHS=arm64 CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
APP="$DERIVED/Build/Products/Release/Second Hand.app"
BIN="$APP/Contents/MacOS/Second Hand"
# Drop debug symbols and their local paths, then sign again.
strip -Sx "$BIN" 2>/dev/null
codesign --force --sign - --options runtime --entitlements App/SecondHand/SecondHand.entitlements "$APP"
fail() { echo "release check failed: $*" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
SIGNING=$(codesign -dv "$APP" 2>&1)
ENTITLEMENTS=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
[[ "$SIGNING" == *Signature=adhoc* ]] || fail "not ad-hoc signed"
[[ "$ENTITLEMENTS" == *audio-input* ]] || fail "entitlements are missing"
[[ "$ENTITLEMENTS" != *get-task-allow* ]] || fail "get-task-allow is set"
[ "$(lipo -archs "$BIN")" = arm64 ] || fail "wrong architectures"
grep -rqaF "$HOME" "$APP" && fail "the app contains a path from this machine"
mkdir -p dist
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Second Hand.app"
chmod 755 "$STAGE"
ln -s /Applications "$STAGE/Applications"
DMG="dist/Second-Hand-$VERSION.dmg"
hdiutil create -quiet -ov -volname "Second Hand" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
(cd dist && shasum -a 256 "$(basename "$DMG")" | tee "$(basename "$DMG").sha256")
echo "Built: $DMG"
