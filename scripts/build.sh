#!/usr/bin/env bash
# Builds the app. DerivedData stays in .derived/ inside the repo (SH_DERIVED overrides it:
# scripts/build-qa.sh builds the QA copy into .derived-qa/).
# Usage: scripts/build.sh [Debug|Release] [extra xcodebuild args...]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Debug}"
shift || true
DERIVED="${SH_DERIVED:-.derived}"
[ -d SecondHand.xcodeproj ] || scripts/bootstrap.sh
xcodebuild \
  -project SecondHand.xcodeproj \
  -scheme SecondHand \
  -configuration "$CONFIG" \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED" \
  build "$@"
echo "Built: $DERIVED/Build/Products/$CONFIG/Second Hand.app"
