#!/usr/bin/env python3
"""Stop times and late input of `run-e2e.sh --agent --stop-at` runs.
Usage: stop-summary.py <results dir>. Exit 1 if a run was not stopped in its phase,
took 5 s or more, or sent input after it exited."""
import glob
import json
import os
import sys

bad = False
print("| Phase | Signal to exit ms | Exit | Last input after signal ms | Input after exit | Events before |\n|---|---|---|---|---|---|")
for path in sorted(glob.glob(os.path.join(sys.argv[1], "agent", "stop-*", "stop.json"))):
    s = json.load(open(path))
    if not s["signalNs"]:
        print(f"| {s['phase']} | not reached | {s['exit']} | | | |")
        bad = True
        continue
    ms = (s["exitNs"] - s["signalNs"]) / 1e6
    try:
        events = json.load(open(os.path.join(os.path.dirname(path), "pg", "result.json")))["events"]
    except OSError:
        print(f"| {s['phase']} | {ms:.0f} | {s['exit']} | no event log | | |")
        bad = True
        continue
    # Releases (up events) are how a stop lets go; everything else is input.
    inputs = [e["tNs"] for e in events if e.get("synthetic") and not e["type"].endswith("Up")]
    late = [t for t in inputs if t > s["signalNs"]]
    after_exit = sum(t > s["exitNs"] for t in inputs)
    last = f"{(max(late) - s['signalNs']) / 1e6:.1f} ({len(late)} events)" if late else "none"
    print(f"| {s['phase']} | {ms:.0f} | {s['exit']} | {last} | {after_exit} | {len(inputs) - len(late)} |")
    bad |= s["killed"] or ms >= 5000 or after_exit > 0
sys.exit(1 if bad else 0)
