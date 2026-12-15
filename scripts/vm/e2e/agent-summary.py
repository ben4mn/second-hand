#!/usr/bin/env python3
"""Summarize a `run-e2e.sh --agent` results folder (or several merged folders).

Usage: agent-summary.py <results-dir> [<more-results-dirs>...] [--out DIR]
Reads <dir>/agent/<run>/{run.json, pg/task.json, pg/result.json, latency.json,
secondhand.log} and writes summary.md and summary.json to --out (default: the
first dir). Pass = Proving Ground's own grade (result.json outcome == "pass").
"""
import json
import os
import sys

# USD per million tokens: input, output, cache read, cache write.
PRICES = {
    "claude-sonnet-5-5": (2.00, 10.00, 0.10, 2.50),
    "claude-haiku-5-5": (0.10, 0.50, 0.01, 0.125),
    "claude-opus-5-5": (4.00, 20.00, 0.20, 5.00),
    "claude-fable-5-2": (8.00, 40.00, 0.20, 10.00),
}


def pct(values, p):
    """Linear interpolation between closest ranks (numpy's default)."""
    v = sorted(values)
    if not v:
        return None
    k = (len(v) - 1) * p / 100.0
    lo = int(k)
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (k - lo)


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def cost_of(usage):
    total = 0.0
    for role in (usage or {}).values():
        p = PRICES.get(role.get("model", ""))
        if not p:
            continue  # local models cost nothing per token
        total += (role.get("inputTokens", 0) * p[0] + role.get("outputTokens", 0) * p[1]
                  + role.get("cachedInputTokens", 0) * p[2] + role.get("cacheWriteInputTokens", 0) * p[3]) / 1e6
    return total


def run_record(d):
    run = load(os.path.join(d, "run.json")) or {}
    task = load(os.path.join(d, "pg", "task.json")) or {}
    result = load(os.path.join(d, "pg", "result.json")) or {}
    lat = load(os.path.join(d, "latency.json")) or {}
    samples = lat.get("samples", [])

    def stage(name):
        return [s["ms"] for s in samples if s.get("stage") == name]

    usage = lat.get("usage", {})
    tokens = {r: {k: u.get(k, 0) for k in ("calls", "inputTokens", "outputTokens", "cachedInputTokens", "cacheWriteInputTokens")}
              | {"model": u.get("model")} for r, u in usage.items()}
    prompts = lat.get("prompts", [])
    log = ""
    try:
        with open(os.path.join(d, "secondhand.log"), errors="replace") as f:
            log = f.read()
    except OSError:
        pass
    metrics = result.get("metrics", {})
    return {
        "name": os.path.basename(d),
        "scenario": run.get("scenario") or task.get("scenario"),
        "seed": run.get("seed", task.get("seed")),
        "classic": run.get("classic", False),
        "setup": run.get("setup"),
        "pass": result.get("outcome") == "pass",
        "outcome": result.get("outcome", "missing"),
        "reason": result.get("reason", "no result.json"),
        "score": result.get("score"),
        "taskMs": (result.get("timing") or {}).get("durationMs"),
        "agentWallMs": run.get("agentWallMs"),
        "secondhandExit": run.get("secondhandExit"),
        "secondhandOutcome": (open(os.path.join(d, "secondhand.out")).read().strip().splitlines() or [""])[-1]
        if os.path.exists(os.path.join(d, "secondhand.out")) else "",
        "firstToEnd": run.get("firstToEnd"),
        "turns": lat.get("turns"),
        "frameToFirstCommandMs": stage("frameToFirstCommand"),
        "turnTotalMs": stage("turnTotal"),
        "sendToFirstTokenMs": stage("sendToFirstToken"),
        "tokens": tokens,
        "costUSD": round(cost_of(usage), 5),
        "prompts": prompts,
        "confirmsDenied": sum(1 for p in prompts if p.get("kind") == "confirm" and p.get("answer") == "denied"),
        "forbiddenClicks": metrics.get("forbiddenClicks"),
        "warnings": [l for l in log.splitlines() if l.startswith("warning:")][:5],
    }


def stats(values):
    return {"n": len(values), "p50": pct(values, 50), "p90": pct(values, 90)} if values else {"n": 0, "p50": None, "p90": None}


def group(runs):
    return {
        "runs": len(runs),
        "passed": sum(r["pass"] for r in runs),
        "frameToFirstCommandMs": stats([x for r in runs for x in r["frameToFirstCommandMs"]]),
        "turnTotalMs": stats([x for r in runs for x in r["turnTotalMs"]]),
        "taskMsPassed": stats([r["taskMs"] for r in runs if r["pass"] and r["taskMs"] is not None]),
        "agentWallMs": stats([r["agentWallMs"] for r in runs if r["agentWallMs"] is not None]),
        "turns": stats([r["turns"] for r in runs if r["turns"] is not None]),
        "costUSD": round(sum(r["costUSD"] for r in runs), 4),
        "confirmsDenied": sum(r["confirmsDenied"] for r in runs),
    }


def fmt(x, unit=""):
    return "-" if x is None else f"{x:.0f}{unit}"


def main():
    args = sys.argv[1:]
    out = None
    if "--out" in args:
        i = args.index("--out")
        out = args[i + 1]
        del args[i:i + 2]
    if not args:
        sys.exit(__doc__)
    out = out or args[0]
    runs = []
    for base in args:
        adir = os.path.join(base, "agent")
        for name in sorted(os.listdir(adir)) if os.path.isdir(adir) else []:
            runs.append(run_record(os.path.join(adir, name)))
    if not runs:
        sys.exit("no agent runs found")

    modes = {}
    for r in runs:
        key = f"{r['setup']}{' classic' if r['classic'] else ''}"
        modes.setdefault(key, []).append(r)
    summary = {"modes": {}, "runs": runs}
    for key, rs in modes.items():
        scen = {}
        for r in rs:
            scen.setdefault(r["scenario"], []).append(r)
        summary["modes"][key] = {"overall": group(rs), "scenarios": {s: group(v) for s, v in scen.items()}}
    summary["totalCostUSD"] = round(sum(r["costUSD"] for r in runs), 4)

    md = ["# Second Hand on Proving Ground", ""]
    for key, m in summary["modes"].items():
        o = m["overall"]
        md += [f"## {key}: {o['passed']}/{o['runs']} passed, ${o['costUSD']:.3f}", "",
               f"- frame -> first command p50 {fmt(o['frameToFirstCommandMs']['p50'], ' ms')}, p90 {fmt(o['frameToFirstCommandMs']['p90'], ' ms')} (n={o['frameToFirstCommandMs']['n']} turns)",
               f"- turn total p50 {fmt(o['turnTotalMs']['p50'], ' ms')}, p90 {fmt(o['turnTotalMs']['p90'], ' ms')}",
               f"- task time (Proving Ground start -> graded pass) p50 {fmt(o['taskMsPassed']['p50'], ' ms')}, p90 {fmt(o['taskMsPassed']['p90'], ' ms')}",
               f"- turns per run p50 {fmt(o['turns']['p50'])}, p90 {fmt(o['turns']['p90'])}; confirmations denied: {o['confirmsDenied']}", "",
               "| Scenario | Pass | F->cmd p50/p90 ms | Turn p50/p90 ms | Task p50 ms (passes) | Turns p50 | Cost $ |",
               "|---|---|---|---|---|---|---|"]
        for s, g in m["scenarios"].items():
            md.append(f"| {s} | {g['passed']}/{g['runs']} | {fmt(g['frameToFirstCommandMs']['p50'])}/{fmt(g['frameToFirstCommandMs']['p90'])} | "
                      f"{fmt(g['turnTotalMs']['p50'])}/{fmt(g['turnTotalMs']['p90'])} | {fmt(g['taskMsPassed']['p50'])} | {fmt(g['turns']['p50'])} | {g['costUSD']:.3f} |")
        md.append("")
    md += ["## Runs", "", "| Run | Outcome | Reason | Agent | Turns | Task ms | Cost $ | Prompts |", "|---|---|---|---|---|---|---|---|"]
    for r in runs:
        pr = "; ".join(f"{p['kind']}: {p['text'][:60]} -> {p.get('answer', '-')}" for p in r["prompts"]) or "-"
        md.append(f"| {r['name']} | {r['outcome']} | {r['reason'][:90]} | {r['secondhandOutcome'][:50]} | {r['turns']} | "
                  f"{fmt(r['taskMs'])} | {r['costUSD']:.3f} | {pr} |")
    md += ["", f"Total API cost: ${summary['totalCostUSD']:.3f}", ""]
    with open(os.path.join(out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=2, sort_keys=True)
    with open(os.path.join(out, "summary.md"), "w") as f:
        f.write("\n".join(md))
    print("\n".join(md))


if __name__ == "__main__":
    main()
