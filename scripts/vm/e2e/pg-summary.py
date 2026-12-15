#!/usr/bin/env python3
"""Summarise a `run-e2e.sh --proving-ground` results folder.

Prints per-seed pass/fail per scenario, what the input-event records say about
synthetic input, and reaction latency (target on screen -> mouse-down received).
Usage: pg-summary.py <results-dir>
"""
import glob, json, os, sys

def pct(xs, p):  # linear interpolation between closest ranks (numpy default)
    xs = sorted(xs)
    if not xs: return float("nan")
    k = (len(xs) - 1) * p / 100.0
    f = int(k); c = min(f + 1, len(xs) - 1)
    return xs[f] + (xs[c] - xs[f]) * (k - f)

root = sys.argv[1]
want = lambda s, m: 0 if m == "correct" else (2 if s == "wait-load" else 1)
lat, ev_total, ev_synth, srcs = [], 0, 0, {}
bad = 0
for seed_dir in sorted(glob.glob(os.path.join(root, "seed-*"))):
    seed = seed_dir.split("seed-")[-1]
    row = []
    for rdir in sorted(glob.glob(os.path.join(seed_dir, "*"))):
        name = os.path.basename(rdir)
        try:
            r = json.load(open(os.path.join(rdir, "result.json")))
        except Exception:
            row.append(f"{name}=NO-RESULT"); bad += 1; continue
        for e in r.get("events", []):
            ev_total += 1
            ev_synth += bool(e.get("synthetic"))
            key = (e.get("sourceUserData"), e.get("sourceStateID"), bool(e.get("sourcePID")))
            srcs[key] = srcs.get(key, 0) + 1
        if name.startswith("reaction"):
            lat += [t["latencyMs"] for t in r.get("trialResults", []) if t.get("outcome") == "hit" and t.get("latencyMs") is not None]
        if name == "reaction-bench":
            ok = r["exitCode"] == 0
        else:
            s, m = name.rsplit("-", 1)
            ok = r["exitCode"] == want(s, m)
        bad += not ok
        row.append(f"{name}={r['outcome']}{'' if ok else '(UNEXPECTED)'}")
    print(f"seed {seed}: " + " ".join(row))
print(f"events: {ev_synth}/{ev_total} synthetic; (userData, stateID, hasPID) -> count: "
      + ", ".join(f"{k}:{v}" for k, v in sorted(srcs.items(), key=lambda kv: -kv[1])))
if lat:
    print(f"reaction latency (n={len(lat)}): p50 {pct(lat,50):.1f} ms, p90 {pct(lat,90):.1f} ms, "
          f"min {min(lat):.1f}, max {max(lat):.1f}")
print("ALL AS EXPECTED" if bad == 0 else f"{bad} UNEXPECTED")
sys.exit(1 if bad else 0)
