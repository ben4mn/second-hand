# Guest command for `run-e2e.sh --agent` (runs in the VM as admin over SSH).
# Env: RESULTS, SCENARIOS, SEEDS, SETUP, CLASSIC (1 or empty), BASE_URL, MAX_TURNS,
#      REACTION_TRIALS, GROUNDING_TRIALS, SH_SECRETS (1: NAME=value lines on stdin).
# For each scenario and seed: start Proving Ground, read task.json's instruction, run
# `secondhand run` on it, wait for result.json, keep everything in
# $RESULTS/agent/<scenario>-s<seed>[-classic]/.
set -u
if [ -n "${SH_SECRETS:-}" ]; then
  # Secrets arrive on stdin and only ever live in this shell's environment.
  while IFS= read -r line; do [ -n "$line" ] && export "$line"; done
fi
exec </dev/null
app="/Applications/Proving Ground.app/Contents/MacOS/Proving Ground"
sh="$HOME/tools/secondhand"
now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
alive() { kill -0 "$1" 2>/dev/null; }

"$sh" permissions > "$RESULTS/permissions.txt" 2>&1
cat "$RESULTS/permissions.txt"
mkdir -p "$RESULTS/agent"
classic_json=false; [ -n "${CLASSIC:-}" ] && classic_json=true
for scen in $SCENARIOS; do
  for seed in $SEEDS; do
    name="$scen-s$seed${CLASSIC:+-classic}"
    d="$RESULTS/agent/$name"; rm -rf "$d"; mkdir -p "$d/pg"
    extra=()
    case "$scen" in
      reaction) extra=(--trials "${REACTION_TRIALS:-5}") ;;
      grounding) extra=(--trials "${GROUNDING_TRIALS:-3}") ;;
    esac
    env -u ANTHROPIC_API_KEY "$app" --scenario "$scen" --seed "$seed" --results "$d/pg" ${extra[@]+"${extra[@]}"} >"$d/app.log" 2>&1 &
    pg=$!
    for _ in $(seq 1 100); do [ -s "$d/pg/task.json" ] && break; sleep 0.2; done
    if [ ! -s "$d/pg/task.json" ]; then
      echo "=== $name: Proving Ground wrote no task.json"; kill -9 "$pg" 2>/dev/null; continue
    fi
    # Started from SSH, the app is not frontmost, and AppKit draws an inactive window's
    # blue buttons white. Bring it forward, as it would be for someone using it.
    osascript -e 'tell application id "com.ben4mn.secondhand.provingground" to activate' >/dev/null 2>&1
    instr=$(plutil -extract instruction raw -o - "$d/pg/task.json")
    tmo=$(plutil -extract timeoutSeconds raw -o - "$d/pg/task.json")
    echo "=== $name: $instr"
    t0=$(now_ms)
    "$sh" run "$instr" --setup "$SETUP" --latency-json "$d/latency.json" --audit "$d/audit.jsonl" \
      --timeout "$tmo" --max-turns "${MAX_TURNS:-40}" --auto-deny-confirms \
      ${CLASSIC:+--classic} ${BASE_URL:+--base-url "$BASE_URL"} >"$d/secondhand.out" 2>"$d/secondhand.log" &
    shp=$!
    while alive "$shp" && alive "$pg"; do sleep 0.1; done
    first=agent; alive "$pg" || first=pg
    t_first=$(now_ms)
    /usr/sbin/screencapture -x "$d/final.png" 2>/dev/null
    if [ "$first" = pg ]; then
      # Graded, and the window is gone: stop the agent now (a clean Ctrl-C stop), so
      # its turns and tokens are those of the task, not of looking for a closed window.
      alive "$shp" && { kill -INT "$shp"; for _ in $(seq 1 50); do alive "$shp" || break; sleep 0.1; done; alive "$shp" && kill -9 "$shp"; }
    else
      # The agent ended first. Give the app a moment to grade the last event, then quit
      # it (quitting grades like a timeout, so result.json always exists).
      for _ in $(seq 1 30); do alive "$pg" || break; sleep 0.1; done
      if alive "$pg"; then
        osascript -e 'tell application "Proving Ground" to quit' >/dev/null 2>&1
        for _ in $(seq 1 50); do alive "$pg" || break; sleep 0.1; done
        alive "$pg" && kill -9 "$pg"
      fi
    fi
    wait "$shp"; shrc=$?
    wait "$pg"; pgrc=$?
    t1=$(now_ms)
    cat > "$d/run.json" <<JSON
{"scenario": "$scen", "seed": $seed, "classic": $classic_json, "setup": "$SETUP",
 "secondhandExit": $shrc, "provingGroundExit": $pgrc, "firstToEnd": "$first",
 "agentWallMs": $((t_first - t0)), "totalWallMs": $((t1 - t0))}
JSON
    outcome=$(plutil -extract outcome raw -o - "$d/pg/result.json" 2>/dev/null || echo missing)
    echo "=== $name: proving ground $outcome (exit $pgrc), secondhand exit $shrc, $(cat "$d/secondhand.out" 2>/dev/null | tail -1)"
  done
done
exit 0
