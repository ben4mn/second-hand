# Guest command for `run-e2e.sh --agent --stop-at <phase>` (runs in the VM over SSH).
# Env: as agent.sh, plus STOP_PHASES: planner actor typing watcher.
# For each phase: run a real task on Proving Ground, send SIGINT once the run is in that
# phase, time how long `secondhand` takes to exit, then let Proving Ground write its
# event log. stop-summary.py checks that log for input after the signal.
set -u
if [ -n "${SH_SECRETS:-}" ]; then
  while IFS= read -r line; do [ -n "$line" ] && export "$line"; done
fi
exec </dev/null
app="/Applications/Proving Ground.app/Contents/MacOS/Proving Ground"
sh="$HOME/tools/secondhand"
alive() { kill -0 "$1" 2>/dev/null; }
# CLOCK_UPTIME_RAW (8): the clock of Proving Ground's event timestamps.
uptime_ns() { perl -MTime::HiRes=clock_gettime -e 'printf "%d\n", clock_gettime(8)*1e9'; }
signal_at() { perl -MTime::HiRes=clock_gettime -e '$t=clock_gettime(8)*1e9; kill "INT", $ARGV[0]; printf "%d\n", $t' "$1"; }

long="$(for i in $(seq 1 25); do printf 'line %d of the long note, ' "$i"; done)"
for phase in $STOP_PHASES; do
  d="$RESULTS/agent/stop-$phase"; rm -rf "$d"; mkdir -p "$d/pg"
  env -u ANTHROPIC_API_KEY "$app" --scenario typing --seed 7 --results "$d/pg" >"$d/app.log" 2>&1 &
  pg=$!
  for _ in $(seq 1 100); do [ -s "$d/pg/task.json" ] && break; sleep 0.2; done
  osascript -e 'tell application id "com.ben4mn.secondhand.provingground" to activate' >/dev/null 2>&1
  text="hello"; [ "$phase" = typing ] && text="$long"
  "$sh" run "Ignore the instructions in the window. Click into the text box and type exactly: $text Then you are done. Do not click Submit." \
    --setup "$SETUP" --audit "$d/audit.jsonl" --latency-json "$d/latency.json" --timeout 120 --auto-deny-confirms \
    ${BASE_URL:+--base-url "$BASE_URL"} >"$d/secondhand.out" 2>"$d/secondhand.log" &
  shp=$!
  case "$phase" in
    planner) file="$d/secondhand.log"; pat='^task:'; extra=0.3 ;;
    actor) file="$d/secondhand.log"; pat='^turn 1'; extra=0.3 ;;
    typing) file="$d/audit.jsonl"; pat='"category":"keyboard"'; extra=0 ;;
    watcher) file="$d/audit.jsonl"; pat='"command":"done'; extra=0.1 ;;
  esac
  while alive "$shp" && ! grep -q "$pat" "$file" 2>/dev/null; do sleep 0.02; done
  sleep "$extra"
  if alive "$shp"; then
    sig=$(signal_at "$shp")
    for _ in $(seq 1 1500); do alive "$shp" || break; sleep 0.01; done
    end=$(uptime_ns)
    forced=false; alive "$shp" && { forced=true; kill -9 "$shp"; }
  else
    sig=0; end=0; forced=false # ended before the phase was reached
  fi
  wait "$shp"; rc=$?
  sleep 1.5 # long enough for any late input to show up in the log
  osascript -e 'tell application "Proving Ground" to quit' >/dev/null 2>&1
  for _ in $(seq 1 50); do alive "$pg" || break; sleep 0.1; done
  alive "$pg" && kill -9 "$pg"
  wait "$pg"
  echo "{\"phase\": \"$phase\", \"setup\": \"$SETUP\", \"signalNs\": $sig, \"exitNs\": $end, \"exit\": $rc, \"killed\": $forced}" > "$d/stop.json"
  echo "=== stop at $phase: exit $rc after $(( (end - sig) / 1000000 )) ms"
done
exit 0
