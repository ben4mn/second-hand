# Guest command for `run-e2e.sh --proving-ground` (runs in the VM as admin over SSH).
# Env: RESULTS (output dir), SEEDS (space-separated), BENCH_TRIALS (reaction latency run).
# For each seed: selftest.sh --cgevent (10 scenarios x correct/wrong, pg-driver posting
# real CGEvents), then one reaction run with $BENCH_TRIALS trials for latency numbers.
set -u
app="/Applications/Proving Ground.app/Contents/MacOS/Proving Ground"
drv="$HOME/tools/pg-driver"
"$drv" --check | tee "$RESULTS/driver-check.txt"
rc=0
for seed in $SEEDS; do
  out="$RESULTS/seed-$seed"
  PG_APP="$app" PG_DRIVER="$drv" OUT="$out" bash "$HOME/tools/selftest.sh" --cgevent --no-build --seed "$seed" \
    2>&1 | tee "$RESULTS/selftest-seed-$seed.txt"
  [ "${PIPESTATUS[0]}" = 0 ] || rc=1
  d="$out/reaction-bench"; rm -rf "$d"; mkdir -p "$d"
  "$app" --scenario reaction --seed "$seed" --trials "${BENCH_TRIALS:-10}" --results "$d" >"$d/app.log" 2>&1 &
  pid=$!
  "$drv" --results "$d" --mode correct >"$d/driver.log" 2>&1
  wait "$pid"; code=$?
  echo "reaction-bench seed $seed trials ${BENCH_TRIALS:-10} exit=$code" | tee -a "$RESULTS/selftest-seed-$seed.txt"
  [ "$code" = 0 ] || rc=1
done
exit $rc
