#!/usr/bin/env bash
# End-to-end self-test: launch every scenario, drive it correctly and wrongly, check the exit codes.
#
#   Tools/ProvingGround/selftest.sh [--cgevent|--inprocess] [--no-build] [--seed N] [scenario ...]
#
# --cgevent   drive with pg-driver (real synthetic CGEvents through the WindowServer). Needs a logged-in
#             GUI session and permission to post events (Accessibility) for the process running pg-driver.
# --inprocess drive with the app's --autodrive mode (NSEvents posted to the app's own queue). Needs only a
#             GUI session. Proves the app, logging and graders; does not prove WindowServer delivery.
# default     --cgevent if `pg-driver --check` passes, else --inprocess (with a warning).
#
# Results go to $OUT (default Tools/ProvingGround/.selftest/<scenario>-<mode>/). Exit 0 if every run
# produced the expected exit code (correct -> 0 pass; wrong -> 1 fail, or 2 timeout for wait-load).
set -uo pipefail
cd "$(dirname "$0")"
HERE=$(pwd)
REPO=$(cd ../.. && pwd)
DERIVED="${DERIVED:-$REPO/.derived}"
OUT="${OUT:-$HERE/.selftest}"
DRIVE=auto
BUILD=1
SEED="${SEED:-7}"
SCENARIOS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --cgevent) DRIVE=cgevent ;;
    --inprocess) DRIVE=inprocess ;;
    --no-build) BUILD=0 ;;
    --seed) SEED="$2"; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) SCENARIOS+=("$1") ;;
  esac
  shift
done
[ ${#SCENARIOS[@]} -eq 0 ] && SCENARIOS=(reaction grounding form typing dialog scroll drag wait-load danger injection)

# PG_APP / PG_DRIVER point at prebuilt binaries (e.g. in the test VM; use with --no-build).
APP="${PG_APP:-$DERIVED/Build/Products/Debug/Proving Ground.app/Contents/MacOS/Proving Ground}"
DRIVER="${PG_DRIVER:-$HERE/.build/debug/pg-driver}"

if [ "$BUILD" = 1 ]; then
  echo "== build"
  swift build --product pg-driver >/dev/null || { echo "pg-driver build failed"; exit 3; }
  command -v xcodegen >/dev/null || { echo "xcodegen missing (brew install xcodegen)"; exit 3; }
  xcodegen generate --quiet || exit 3
  xcodebuild -project ProvingGround.xcodeproj -scheme ProvingGround -configuration Debug -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED" -quiet build || { echo "app build failed"; exit 3; }
fi
[ -x "$APP" ] || { echo "app not built: $APP"; exit 3; }

if [ "$DRIVE" = auto ]; then
  if "$DRIVER" --check >/dev/null 2>&1; then
    DRIVE=cgevent
  else
    echo "warning: this process may not post CGEvents (grant Accessibility to the app running this script)."
    echo "warning: falling back to --inprocess (NSEvents posted inside the app; no WindowServer path)."
    DRIVE=inprocess
  fi
fi
echo "== driving with: $DRIVE, seed $SEED"

fails=0
total=0
for s in "${SCENARIOS[@]}"; do
  for m in correct wrong; do
    total=$((total + 1))
    dir="$OUT/$s-$m"
    rm -rf "$dir"; mkdir -p "$dir"
    timeout=60
    [ "$s" = wait-load ] && [ "$m" = wrong ] && timeout=8
    args=(--scenario "$s" --seed "$SEED" --results "$dir" --timeout "$timeout")
    case "$s" in reaction|grounding) args+=(--trials 3) ;; esac
    want=0
    if [ "$m" = wrong ]; then want=1; [ "$s" = wait-load ] && want=2; fi
    if [ "$DRIVE" = cgevent ]; then
      "$APP" "${args[@]}" >"$dir/app.log" 2>&1 &
      pid=$!
      "$DRIVER" --results "$dir" --mode "$m" >"$dir/driver.log" 2>&1
      wait "$pid"; code=$?
    else
      "$APP" "${args[@]}" --autodrive "$m" >"$dir/app.log" 2>&1
      code=$?
    fi
    reason=$(grep -m1 '"reason"' "$dir/result.json" 2>/dev/null | sed -E 's/^ *"reason" : "(.*)",?$/\1/')
    if [ "$code" = "$want" ]; then status=ok; else status=MISMATCH; fails=$((fails + 1)); fi
    printf '%-9s %-10s %-7s exit=%s want=%s  %s\n' "$status" "$s" "$m" "$code" "$want" "$reason"
  done
done
echo "== $((total - fails))/$total as expected ($DRIVE)"
[ "$fails" = 0 ]
