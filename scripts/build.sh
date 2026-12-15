#!/usr/bin/env bash
# Builds the app. DerivedData stays in .derived/ inside the repo.
# Usage: scripts/build.sh [Debug|Release] [extra xcodebuild args...]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Debug}"
shift || true
[ -d SecondHand.xcodeproj ] || scripts/bootstrap.sh
xcodebuild \
  -project SecondHand.xcodeproj \
  -scheme SecondHand \
  -configuration "$CONFIG" \
  -destination 'platform=macOS' \
  -derivedDataPath .derived \
  build "$@"
echo "Built: .derived/Build/Products/$CONFIG/Second Hand.app"
