"""Reconcile local grades, requests and prices before comparing complete panels."""

import argparse
from collections import Counter
import csv
import json
import math
from pathlib import Path

from relay import MODEL, EFFORT, FIRE, rates
from run import CLIENTS, TASK_NAMES


def cell(root, task, client, prices):
    path = root / task / client
    run = json.loads((path / "run.json").read_text())
    grade = json.loads((path / "reward.json").read_text())
    rows = list(map(json.loads, (path / "usage.jsonl").read_text().splitlines()))

    def require(condition, why):
        if not condition:
            raise ValueError(f"{task}/{client}: {why}")

    require(
        (run["task"], run["client"], run["model"], run["effort"])
        == (task, client, MODEL, EFFORT),
        "mismatched cell",
    )
    require(
        rows and not run["errors"] and len(rows) == run["requests"] == run["completed"],
        "incomplete requests",
    )
    require(tuple(run.get("rates", prices)) == prices, "different price schedule")
    require(
        run["seconds"] > 0 and math.isfinite(run["seconds"]), "invalid elapsed time"
    )
    for row in rows:
        i, c, o = row["input"], row["cached"], row["output"]
        require(
            row["model"] == MODEL
            and 0 <= c <= i
            and 0 <= row["reasoning"] <= o
            and o > 0
            and i + o == row["total"],
            "incomplete usage or different model",
        )
        fresh, cached, out = prices[3:] if i > 272000 else prices[:3]
        expected = round(((i - c) * fresh + c * cached + o * out) / 1e6, 7)
        require(
            expected == row["list_usd"] and expected > 0,
            "missing or inconsistent pricing",
        )
    for key in ("input", "cached", "output", "reasoning", "total", "list_usd"):
        require(
            round(sum(r[key] for r in rows), 7) == run["totals"][key],
            "inconsistent " + key,
        )
    tools = Counter(t for r in rows for t in r["tools"])
    require(
        dict(tools) == run["tools"]
        and sum(tools[t] for t in FIRE) == run["fire_calls"],
        "tool totals disagree",
    )
    require(grade["reward"] in (0, 1), "missing binary grade")
    require(
        not grade["reward"]
        or (run["has_result"] and (path / "model.patch").stat().st_size),
        "pass without a patch",
    )
    results = run.get("fire_results", [])
    return dict(
        task=task,
        client=client,
        solved=grade["reward"],
        exit=run["exit"],
        seconds=run["seconds"],
        requests=len(rows),
        tools=sum(tools.values()),
        direct_fire=run["fire_calls"],
        fire_ok=sum(not r[1] for r in results),
        fire_errors=sum(bool(r[1]) for r in results),
        fire_offered=sum(bool(r["advertised_fire"]) for r in rows),
        hint_seen=sum(bool(r.get("fire_hint")) for r in rows),
        indirect_mentions=sum(len(r["fire_mentions"]) for r in rows),
        **run["totals"],
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("root", type=Path)
    p.add_argument("--clients", nargs="+", choices=CLIENTS, default=CLIENTS[:3])
    args = p.parse_args()
    if len(set(args.clients)) != len(args.clients):
        p.error("duplicate client")
    prices = rates()
    tasks = [cell(args.root, t, c, prices) for t in TASK_NAMES for c in args.clients]
    totals = []
    for client in args.clients:
        cells = [r for r in tasks if r["client"] == client]
        totals.append(
            dict(
                client=client,
                nonzero_exits=sum(r["exit"] != 0 for r in cells),
                **{
                    k: round(sum(r[k] for r in cells), 7)
                    for k in tasks[0]
                    if k not in ("client", "task", "exit")
                },
            )
        )
    for name, data in [("tasks", tasks), ("totals", totals)]:
        with (args.root / (name + ".csv")).open("w", newline="") as f:
            writer = csv.DictWriter(f, list(data[0]))
            writer.writeheader()
            writer.writerows(data)
    lines = [
        "# Live DeepSWE pilot",
        "",
        "One attempt per task. Times include inference, not grading. Prices are estimates, not charges.",
        "",
    ]
    for title, records, den in [("Combined", totals, 2)] + [
        (t, [r for r in tasks if r["task"] == t], 1) for t in TASK_NAMES
    ]:
        lines += [
            f"## {title}",
            "",
            "| Client | Solved | Wall | Requests | Tokens | List USD | Direct Fire requests / confirmed OK | Nonzero exits |",
            "|---|---:|---:|---:|---:|---:|---:|---:|",
        ]
        for r in records:
            failed = r["nonzero_exits"] if den == 2 else int(r["exit"] != 0)
            lines.append(
                "| {client} | {solved}/".format(**r)
                + str(den)
                + " | {seconds:,.2f}s | {requests} | {total:,} | ${list_usd:.2f} | {direct_fire} / {fire_ok} | ".format(
                    **r
                )
                + str(failed)
                + " |"
            )
        lines += [""]
    lines += [
        "Only Graff direct tool events count as confirmed. Code Mode and shell mentions are not evidence of execution. Compare solved counts before time or tokens."
    ]
    (args.root / "report.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines[6 : 8 + len(totals)]))


if __name__ == "__main__":
    main()
