#!/usr/bin/env python3
"""Side-by-side DeepSWE table for the arm comparison.

  python3 compare_arms.py                              # baseline, branch-solo, branch-swarm under the arm root
  python3 compare_arms.py --arm NAME=DIR [--arm ...]   # explicit arm dirs (each with grades.jsonl, results.jsonl)

Reward, f2p, p2p and apply_failed come ONLY from each arm's grades.jsonl (grade_swe.py
output). A task with no grade row prints `missing`; it is never inferred from the run.
Wall, model calls, tool calls and tokens come from the arm's results.jsonl (fh_run.py);
a missing run value prints `-`. A grade whose patch hash differs from the run's cleaned
patch is flagged `stale` (graded a different patch than the run produced).
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import fh_arms  # noqa: E402

MISSING = "missing"


def read_jsonl(path: Path) -> dict:
    rows = {}
    if not path.is_file():
        return rows
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            r = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(r, dict) and r.get("task"):
            rows[r["task"]] = r  # last row for a task wins (a rerun appends)
    return rows


def load_arm(name: str, base: Path) -> dict:
    return {"name": name, "grades": read_jsonl(base / "grades.jsonl"), "runs": read_jsonl(base / "results.jsonl")}


def cell(task: str, arm: dict) -> dict:
    g = arm["grades"].get(task)
    r = arm["runs"].get(task) or {}
    c = {
        "wall": r.get("wall_s"),
        "calls": r.get("calls"),
        "tools": r.get("tool_calls"),
        "workers": r.get("workers"),
        "tok_in": r.get("tok_in"),
        "tok_out": r.get("tok_out"),
    }
    if g is None:
        c.update(reward=MISSING, f2p=None, p2p=None, apply_failed=None, stale=False, graded=False)
        return c
    reward = g.get("reward")
    if isinstance(reward, dict):
        value = reward.get("reward")
    else:
        value = None  # graded but no reward.json (grade_swe records FAIL + error)
    c.update(
        reward=value if value is not None else ("FAIL" if g.get("error") else MISSING),
        error=g.get("error"),
        f2p=g.get("f2p"),
        p2p=g.get("p2p"),
        apply_failed=g.get("apply_failed"),
        graded=True,
        stale=bool(r.get("patch_clean_sha256") and g.get("patch_sha256")
                   and r["patch_clean_sha256"] != g["patch_sha256"]),
    )
    return c


def fmt(v, kind=""):
    if v is None:
        return "-"
    if kind == "ratio" and isinstance(v, (int, float)):
        return f"{v:.3f}"
    if kind == "int" and isinstance(v, (int, float)):
        return f"{int(v):,}"
    if kind == "s" and isinstance(v, (int, float)):
        return f"{v:.0f}"
    if isinstance(v, bool):
        return "yes" if v else "no"
    return str(v)


def table(arms: list[dict], tasks: list[str] | None = None) -> str:
    tasks = tasks or sorted({t for a in arms for t in list(a["grades"]) + list(a["runs"])})
    head = ["task", "arm", "reward", "f2p", "p2p", "apply_failed", "wall_s", "calls", "tools", "workers",
            "tok_in", "tok_out", "note"]
    rows = [head]
    totals = {a["name"]: {"pass": 0, "graded": 0, "missing": 0, "wall": 0.0, "calls": 0, "tools": 0,
                          "tok_in": 0, "tok_out": 0, "runs": 0} for a in arms}
    for t in tasks:
        for a in arms:
            c = cell(t, a)
            tot = totals[a["name"]]
            if c["graded"]:
                tot["graded"] += 1
                if c["reward"] == 1:
                    tot["pass"] += 1
            else:
                tot["missing"] += 1
            if t in a["runs"]:
                tot["runs"] += 1
            for k, src in (("wall", "wall"), ("calls", "calls"), ("tools", "tools"), ("tok_in", "tok_in"),
                           ("tok_out", "tok_out")):
                if isinstance(c[src], (int, float)):
                    tot[k] += c[src]
            note = "stale" if c["stale"] else (c.get("error") or "")
            rows.append([t, a["name"], fmt(c["reward"]), fmt(c["f2p"], "ratio"), fmt(c["p2p"], "ratio"),
                         fmt(c["apply_failed"]), fmt(c["wall"], "s"), fmt(c["calls"], "int"),
                         fmt(c["tools"], "int"), fmt(c["workers"], "int"), fmt(c["tok_in"], "int"),
                         fmt(c["tok_out"], "int"), note])
    widths = [max(len(r[i]) for r in rows) for i in range(len(head))]
    line = lambda r: "  ".join(v.ljust(widths[i]) for i, v in enumerate(r)).rstrip()
    out = [line(rows[0]), line(["-" * w for w in widths])] + [line(r) for r in rows[1:]]
    out.append("")
    out.append("totals (reward from grades.jsonl only; run sums over tasks that have a run row)")
    th = ["arm", "pass", "graded", "missing", "runs", "wall_s", "calls", "tools", "tok_in", "tok_out"]
    trows = [th] + [[n, str(v["pass"]), str(v["graded"]), str(v["missing"]), str(v["runs"]), f"{v['wall']:.0f}",
                     f"{v['calls']:,}", f"{v['tools']:,}", f"{v['tok_in']:,}", f"{v['tok_out']:,}"]
                    for n, v in totals.items()]
    tw = [max(len(r[i]) for r in trows) for i in range(len(th))]
    out += ["  ".join(v.ljust(tw[i]) for i, v in enumerate(r)).rstrip() for r in trows]
    return "\n".join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--arm", action="append", default=[], help="NAME=DIR (repeatable)")
    ap.add_argument("--root", default=None, help="runs root holding <arm>/ dirs (default FH_RUNS, FH_STAGE/runs, ./arms)")
    ap.add_argument("--tasks", default="")
    a = ap.parse_args(argv)
    if a.arm:
        pairs = [s.split("=", 1) for s in a.arm]
    else:
        root = Path(a.root or fh_arms.runs_root())
        pairs = [(n, str(root / n)) for n in fh_arms.ARMS]
    arms = [load_arm(n, Path(d)) for n, d in pairs]
    tasks = [t for t in a.tasks.split(",") if t] or None
    if tasks is None:
        # Every DeepSWE task in the pack gets a row, so a task no arm graded still shows `missing`.
        pack = Path(fh_arms.staging_paths().task_pack) / "tasks"
        known = {t for arm in arms for t in list(arm["grades"]) + list(arm["runs"])}
        if pack.is_dir():
            for d in pack.iterdir():
                toml = d / "task.toml"
                if toml.is_file() and "swe-bench" in toml.read_text():
                    known.add(d.name)
        tasks = sorted(known)
    print(table(arms, tasks))


if __name__ == "__main__":
    main()
