#!/usr/bin/env bash
# Generates SecondHand.xcodeproj from project.yml.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || { echo "xcodegen not found: brew install xcodegen" >&2; exit 1; }
xcodegen generate
