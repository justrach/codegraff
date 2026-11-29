#!/usr/bin/env python3
"""Split sub-agent runs into parent and child time.

usage: subagent_split.py <output-root> [<codex-trace-dir>]

<output-root> is a run.py --output-root (results.jsonl + sandboxes/). Codex
runs need the driver's EVAL_TRACE_DIR; it defaults to <output-root>-codex-traces.

Columns, in seconds from the start of the run:
  first_spawn   the parent started its first child
  spawn_spread  first to last spawn (one spawn per model call costs this)
  child_crit    first child start to last child finish
  slowest       the longest single child
  par           child time summed over child_crit (1.0 = no overlap)
  parent_model  the parent's own model time (graff traces only)
  parent_wait   the parent blocked on agent_output (graff traces only)
  tail          last child finish to the end of the run: integration and checks

A graff child is read from its `subagent` trace line (ms and finish time);
missing child identities or timings are left unknown.
"""
import collections
import glob
import json
import os
import re
import sys

COLS = ["wall", "ok", "root_calls", "children", "child_calls", "first_spawn", "spawn_spread",
        "child_crit", "slowest", "par", "parent_model", "parent_wait", "tail"]


def graff_run(sandbox):
    traces = sorted(glob.glob(os.path.join(sandbox, ".graff", "traces", "*.jsonl")))
    if not traces:
        return None
    with open(traces[-1]) as trace:
        return graff_rows([json.loads(line) for line in trace if line.strip()])


def graff_rows(rows, end_ms=None):
    """Summarize trace rows; child_events contain id, label, start_ms, end_ms, calls.

    Child timings require a finish record with an identity and duration. Calls
    lacking an unambiguous identity are not attributed; calls=None means
    unknown. Without end_ms, tail ends at the latest observed root API or
    child finish, not necessarily the actual end of the run.
    """
    root_api = []
    waits = [e.get("ms", 0) for e in rows if e.get("ev") == "tool"
             and e.get("name") == "agent_output" and not e.get("from_sub")]
    children = {}
    for e in rows:
        if e.get("ev") != "subagent":
            continue
        m = re.search(r"^(sa-[\w-]+)\s+(?:ok|failed)\s+label=(.*?)\s+ms=(\d+)(?:\s|$)", e.get("detail", ""))
        if not m or not isinstance(e.get("t"), (int, float)):
            continue
        ident, label, duration = m.group(1), m.group(2), int(m.group(3))
        children[ident] = {"id": ident, "label": label, "start_ms": e["t"] - duration,
                           "end_ms": e["t"], "calls": 0}

    labels = collections.Counter(c["label"] for c in children.values())
    by_label = {c["label"]: c for c in children.values() if labels[c["label"]] == 1}
    ambiguous = set()
    unknown_api = False
    for e in rows:
        if e.get("ev") != "api":
            continue
        ident = e.get("worker_id") or e.get("child_id")
        label = e.get("agent")
        from_sub = e.get("from_sub")
        if ident:
            if ident in children:
                children[ident]["calls"] += 1
            else:
                unknown_api = True
        elif from_sub is False or (from_sub is None and label in ("main", "repl") and label not in labels):
            root_api.append(e)
        elif label in ("main", "repl") and from_sub is None:
            ambiguous.add(label)  # an old label-only row could be a root call
        elif label in by_label:
            by_label[label]["calls"] += 1
        elif label in labels:
            ambiguous.add(label)
        elif from_sub is True or label not in (None, "?"):
            unknown_api = True
    for c in children.values():
        if c["label"] in ambiguous:
            c["calls"] = None
    spans = {ident: (c["start_ms"], c["end_ms"], c["calls"] or 0)
             for ident, c in children.items()}
    starts = [c["start_ms"] for c in children.values()]
    observed_end = max([e["t"] for e in root_api if isinstance(e.get("t"), (int, float))]
                       + [c["end_ms"] for c in children.values()] + [0])
    out = summary(end_ms if end_ms is not None else observed_end, len(root_api),
                  sum(e.get("ms", 0) for e in root_api), sum(waits), starts, spans)
    if ambiguous or unknown_api:
        out.pop("child_calls", None)
    if not children and any(e.get("ev") == "subagent" or
                            (e.get("ev") == "api" and
                             (e.get("from_sub") or e.get("agent") not in (None, "?", "main", "repl")))
                            for e in rows):
        out.pop("children", None)
    out["child_events"] = list(children.values())
    return out


def codex_run(path):
    ev = [json.loads(line) for line in open(path) if line.strip()]
    root_calls = sum(1 for e in ev if e.get("ev") == "usage" and e.get("thread") == "root")
    spawns = [e["t"] for e in ev if e.get("type") == "subAgentActivity" and e.get("thread") == "root"]
    kids = collections.defaultdict(list)
    for e in ev:
        if e.get("thread") == "child":
            kids[e.get("tid") or "child"].append(e)
    spans = {}
    for tid, items in kids.items():
        first = min(e["t"] for e in items)
        start = max([s for s in spawns if s <= first] or [first])
        spans[tid] = (start, max(e["t"] for e in items), sum(1 for e in items if e.get("ev") == "usage"))
    end = max([e["t"] for e in ev] + [0])
    return summary(end, root_calls, None, None, spawns, spans)


def summary(end, root_calls, parent_model, parent_wait, spawns, spans):
    out = {"root_calls": root_calls, "children": len(spans)}
    if parent_model is not None:
        out["parent_model"] = parent_model / 1000
        out["parent_wait"] = parent_wait / 1000
    if spawns:
        out["first_spawn"] = min(spawns) / 1000
        out["spawn_spread"] = (max(spawns) - min(spawns)) / 1000
    if spans:
        lo = min(s[0] for s in spans.values())
        hi = max(s[1] for s in spans.values())
        crit = (hi - lo) / 1000
        out.update(child_crit=crit, slowest=max(s[1] - s[0] for s in spans.values()) / 1000,
                   child_calls=sum(s[2] for s in spans.values()), tail=(end - hi) / 1000,
                   par=(sum(s[1] - s[0] for s in spans.values()) / 1000 / crit) if crit > 0 else 0.0)
    return out


def main():
    root = sys.argv[1]
    codex_dir = sys.argv[2] if len(sys.argv) > 2 else root.rstrip("/") + "-codex-traces"
    rows = [json.loads(line) for line in open(os.path.join(root, "results.jsonl"))]
    print(f"{'task':16} {'harness':17} " + " ".join(f"{c:>12}" for c in COLS))
    for r in sorted(rows, key=lambda r: (r["task"], r["harness"], r.get("rep", 0))):
        name = f"{r['harness']}-{r['task']}-r{r.get('rep', 1)}"
        if r["harness"].startswith("codex"):
            path = os.path.join(codex_dir, name + ".jsonl")
            d = codex_run(path) if os.path.exists(path) else None
        else:
            d = graff_run(os.path.join(root, "sandboxes", name))
        d = dict(d or {}, wall=r.get("wall_s"), ok=r.get("outcome_ok"))
        cells = [f"{d[c]:>12.1f}" if isinstance(d.get(c), float) else f"{str(d.get(c, '-')):>12}" for c in COLS]
        print(f"{r['task']:16} {r['harness']:17} " + " ".join(cells))


if __name__ == "__main__":
    main()
