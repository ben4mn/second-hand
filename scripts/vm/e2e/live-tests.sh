# Guest command for `run-e2e.sh --live-tests` (runs in the VM as admin over SSH).
# Env: RESULTS, DEVELOPER_DIR (host Xcode, shared at the same path), PKG (absolute
# package path; the host-built package with .build is in the run share as pkg/),
# SUITES (space-separated: input capture).
set -u
share='/Volumes/My Shared Files/run'
sudo mkdir -p "$PKG" && sudo chown -R "$(id -u)" "$(dirname "$PKG")" || exit 2
ditto "$share/pkg" "$PKG" || exit 2
cd "$PKG"
# `swift test` would call xcrun, which refuses to run until the Xcode license is
# accepted inside the guest. Run the host-built bundle with SwiftPM's own
# Swift Testing helper instead, with the frameworks `swift test` would add.
helper="$DEVELOPER_DIR/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
bundle="$PKG/.build/debug/SecondHandPackageTests.xctest/Contents/MacOS/SecondHandPackageTests"
export DYLD_FRAMEWORK_PATH="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/Library/Frameworks"
export DYLD_LIBRARY_PATH="$DEVELOPER_DIR/Platforms/MacOSX.platform/Developer/usr/lib"
sw_vers > "$RESULTS/sw_vers.txt"
system_profiler SPDisplaysDataType > "$RESULTS/displays.txt" 2>&1
rc=0
for s in $SUITES; do
  case "$s" in
    input)   envv=SH_LIVE_INPUT;   filter=LiveInput ;;
    capture) envv=SH_LIVE_CAPTURE; filter=LiveCaptureTests ;;
    *) echo "unknown suite $s"; rc=2; continue ;;
  esac
  echo "=== $s ($filter) ==="
  env "$envv=1" SH_LIVE_OUT="$RESULTS/$s" "$helper" --test-bundle-path "$bundle" \
    --testing-library swift-testing --filter "$filter" \
    > "$RESULTS/live-$s.log" 2>&1
  r=$?
  echo "exit $r"; [ $r = 0 ] || rc=1
  grep -E '^(✔|✘|➜|◇|↳|\[live\])|passed|failed|Expectation|issue' "$RESULTS/live-$s.log" | grep -v '^Test Suite' | head -80
  /usr/sbin/screencapture -x "$RESULTS/screenshot-after-$s.png" 2>/dev/null
done
exit $rc
