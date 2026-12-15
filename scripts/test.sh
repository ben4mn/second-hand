#!/usr/bin/env bash
# Runs the SwiftPM unit tests.
set -euo pipefail
cd "$(dirname "$0")/.."
swift test "$@"
