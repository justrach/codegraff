"""Paired A/B harness for unseen general engineering & writing tasks."""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

_DIR = Path(__file__).resolve().parent
if str(_DIR) not in sys.path:
    sys.path.insert(0, str(_DIR))

from bench_graff_ab import parse_ndjson  # noqa: E402
from general_tasks import GeneralTask, build_general_tasks  # noqa: E402


def parse_first_move(stdout_text: str) -> dict[str, Any]:
    """Extract Turn-1 tool calls before the second assistant message/turn."""
    first_tools: list[str] = []
    first_is_error = False
    first_out_bytes = 0
    seen_ids: set[str] = set()
    first_wave_closed = False
    for line in stdout_text.splitlines():
        line = line.strip()
        if not line or not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        et = ev.get("type")
        if et == "tool_call" and not first_wave_closed:
            first_tools.append(str(ev.get("name") or ""))
            cid = str(ev.get("call_id") or ev.get("id") or "")
            if cid:
                seen_ids.add(cid)
        elif et == "tool_result" and not first_wave_closed:
            cid = str(ev.get("call_id") or ev.get("id") or "")
            if not seen_ids or cid in seen_ids:
                out = ev.get("output") if ev.get("output") is not None else ev.get("text")
                out_s = out if isinstance(out, str) else json.dumps(out or "")
                first_out_bytes += len(out_s.encode("utf-8", errors="replace"))
                if ev.get("is_error"):
                    first_is_error = True
                if cid:
                    seen_ids.discard(cid)
                if not seen_ids and first_tools:
                    first_wave_closed = True
    return {
        "first_tools": first_tools,
        "first_tool": "+".join(first_tools) if first_tools else "none",
        "first_is_error": first_is_error,
        "first_out_bytes": first_out_bytes,
    }


def self_test() -> None:
    tasks = build_general_tasks()
    assert len(tasks) == 10, len(tasks)
    for task in tasks:
        with tempfile.TemporaryDirectory(prefix=f"gt_{task.task_id}_") as td:
            ws = Path(td)
            task.materialize(ws)
            starter = task.grade(ws)
            assert not starter["passed"], f"{task.task_id}: starter unexpectedly passed: {starter}"
            if task.apply_reference is not None:
                task.apply_reference(ws)
                ref = task.grade(ws)
                assert ref["passed"], f"{task.task_id}: reference failed: {ref}"
    print(f"general_tasks self-test: {len(tasks)}/10 OK (all starters fail; all 7 references pass)")


def run_one(
    graff_bin: Path,
    model: str,
    arm: str,
    task: GeneralTask,
    max_model_calls: int,
    timeout_s: int,
) -> dict[str, Any]:
    env = dict(os.environ)
    if arm == "vanilla":
        env["GRAFF_FIRE_TOOLS"] = "0"
    else:
        env.pop("GRAFF_FIRE_TOOLS", None)

    with tempfile.TemporaryDirectory(prefix=f"gen_{task.task_id}_") as td:
        ws = Path(td)
        task.materialize(ws)
        cmd = [
            str(graff_bin),
            "--no-resume",
            "--yolo",
            "--json",
            "--model",
            model,
            "--max-model-calls",
            str(max_model_calls),
            "-p",
            task.prompt,
        ]
        t0 = time.monotonic()
        stderr_tail = ""
        stdout_text = ""
        try:
            proc = subprocess.run(
                cmd,
                cwd=ws,
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout_s,
            )
            stdout_text = proc.stdout
            stderr_tail = (proc.stderr or "").strip()[-350:]
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            stderr_tail = f"timed out after {timeout_s}s"
            rc = -1
        wall_ms = int((time.monotonic() - t0) * 1000)
        parsed = parse_ndjson(stdout_text)
        fm = parse_first_move(stdout_text)
        graded = task.grade(ws)
    tc = parsed["tool_counts"]
    return {
        "model": model,
        "arm": arm,
        "task_id": task.task_id,
        "category": task.category,
        "split": task.split,
        "passed": bool(graded["passed"]),
        "visible_ok": bool(graded["visible_ok"]),
        "hidden_ok": bool(graded["hidden_ok"]),
        "grade_detail": graded["detail"],
        "rc": rc,
        "status": parsed["status"],
        "input_tokens": parsed["input_tokens"],
        "cached_tokens": parsed["cached_tokens"],
        "output_tokens": parsed["output_tokens"],
        "total_tokens": parsed["total_tokens"],
        "uncached_tokens": parsed["uncached_tokens"],
        "model_calls": parsed["model_calls"],
        "duration_ms": parsed["duration_ms"] or wall_ms,
        "raw_tool_bytes": parsed["raw_tool_bytes"],
        "rlm_fire_calls": parsed["rlm_fire_calls"],
        "rlm_fire_errors": parsed["rlm_fire_errors"],
        "shell_calls": parsed["shell_calls"],
        "edit_calls": tc.get("edit_file", 0),
        "write_calls": tc.get("write_file", 0),
        "read_calls": tc.get("read_file", 0),
        "codedb_calls": tc.get("codedb", 0),
        "tool_counts": tc,
        "first_tool": fm["first_tool"],
        "first_is_error": fm["first_is_error"],
        "first_out_bytes": fm["first_out_bytes"],
        "call_trace": parsed["call_trace"],
        "error_samples": parsed["error_samples"],
        "stderr_tail": stderr_tail,
    }


def agg(rows: list[dict[str, Any]]) -> dict[str, Any]:
    n = max(1, len(rows))
    return {
        "n": len(rows),
        "pass": sum(1 for r in rows if r["passed"]),
        "vis": sum(1 for r in rows if r["visible_ok"]),
        "hid": sum(1 for r in rows if r["hidden_ok"]),
        "total_tokens": sum(r["total_tokens"] for r in rows),
        "uncached_tokens": sum(r["uncached_tokens"] for r in rows),
        "raw_tool_bytes": sum(r["raw_tool_bytes"] for r in rows),
        "model_calls": sum(r["model_calls"] for r in rows),
        "avg_s": round(sum(r["duration_ms"] for r in rows) / n / 1000.0, 2),
        "rlm_fire_calls": sum(r["rlm_fire_calls"] for r in rows),
        "rlm_fire_errors": sum(r["rlm_fire_errors"] for r in rows),
        "first_errors": sum(1 for r in rows if r["first_is_error"]),
        "shell_calls": sum(r["shell_calls"] for r in rows),
    }


def print_summary(model: str, arm: str, split: str, rows: list[dict[str, Any]], dump_errors: bool, dump_calls: bool) -> dict[str, Any]:
    s = agg(rows)
    print(
        f"[{model} | {arm:7s} | {split:7s}] "
        f"pass={s['pass']}/{s['n']}(v={s['vis']},h={s['hid']}) "
        f"tok={s['total_tokens']:,} unc={s['uncached_tokens']:,} raw={s['raw_tool_bytes']:,}B "
        f"calls={s['model_calls']} avg={s['avg_s']:.1f}s rlm_f={s['rlm_fire_calls']}({s['rlm_fire_errors']}) "
        f"fm_err={s['first_errors']} sh={s['shell_calls']}"
    )
    if dump_errors:
        for r in rows:
            if not r["passed"] or r["rc"] != 0:
                print(f"  FAIL {r['task_id']} ({r['category']}): rc={r['rc']} tok={r['total_tokens']:,} fm={r['first_tool']} detail={r['grade_detail']} err={r['stderr_tail']!r}")
            for es in r["error_samples"]:
                print(f"  FPIPE_ERR {r['task_id']}: {es['error'][:200]!r}")
    if dump_calls:
        for r in rows:
            print(f"  CALLS {r['task_id']} (pass={r['passed']} v={r['visible_ok']} h={r['hidden_ok']} tok={r['total_tokens']:,} c={r['model_calls']} fm={r['first_tool']}{'[ERR]' if r['first_is_error'] else ''}):")
            for step in r.get("call_trace", []):
                mark = "ERR" if step.get("is_error") else "ok "
                print(f"    [{mark} {step.get('out_bytes', 0):>5}B] {step.get('tool')}: {step.get('preview')}")
    return {"label": f"{model}:{arm}:{split}", "model": model, "arm": arm, "split": split, "all": s, "tasks": rows}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--graff", type=Path, default=Path("./zig-out/bin/graff"))
    ap.add_argument("--models", default="")
    ap.add_argument("--split", choices=["dev", "heldout", "all"], default="dev")
    ap.add_argument("--arms", default="vanilla,fire")
    ap.add_argument("--workers", type=int, default=2)
    ap.add_argument("--max-model-calls", type=int, default=18)
    ap.add_argument("--timeout", type=int, default=240)
    ap.add_argument("--ledger", type=Path, default=None)
    ap.add_argument("--dump-errors", action="store_true")
    ap.add_argument("--dump-calls", action="store_true")
    args = ap.parse_args()

    if args.self_test:
        self_test()
        return

    all_tasks = build_general_tasks()
    tasks = all_tasks if args.split == "all" else [t for t in all_tasks if t.split == args.split]
    models = [m.strip() for m in args.models.split(",") if m.strip()]
    arms = [a.strip() for a in args.arms.split(",") if a.strip()]
    if not models:
        raise SystemExit("--models required unless --self-test")
    graff_bin = args.graff.resolve()

    for model in models:
        for arm in arms:
            with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.workers)) as ex:
                rows = list(ex.map(lambda t: run_one(graff_bin, model, arm, t, args.max_model_calls, args.timeout), tasks))
            rows.sort(key=lambda r: r["task_id"])
            rec = print_summary(model, arm, args.split, rows, args.dump_errors, args.dump_calls)
            if args.ledger:
                args.ledger.parent.mkdir(parents=True, exist_ok=True)
                with args.ledger.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps(rec) + "\n")


if __name__ == "__main__":
    main()
