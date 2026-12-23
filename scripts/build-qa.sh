#!/usr/bin/env bash
# Builds the QA copy of the app: bundle id com.ben4mn.secondhand.qa, display name
# "Second Hand QA", in .derived-qa/. It has its own settings domain, Keychain service and
# Application Support folder (SecondHand-QA), and no privacy grants of its own until they
# are given to it. Started through LaunchServices (`open -n`) it inherits none either.
# See docs/app.md, "A QA copy".
# Usage: scripts/build-qa.sh [Debug|Release] [extra xcodebuild args...]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Debug}"
shift || true
SH_DERIVED=.derived-qa scripts/build.sh "$CONFIG" SH_BUNDLE_ID=com.ben4mn.secondhand.qa SH_DISPLAY_NAME="Second Hand QA" "$@"
SRC=".derived-qa/Build/Products/$CONFIG/Second Hand.app"
DST=".derived-qa/Second Hand QA.app"
rm -rf "$DST"
ditto "$SRC" "$DST"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/$SRC" 2>/dev/null || true
"$LSREGISTER" -u "$PWD/$DST" 2>/dev/null || true
echo "QA copy: $PWD/$DST"
