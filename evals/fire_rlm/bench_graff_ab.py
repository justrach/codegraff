"""Paired A/B harness driving compiled graff across models (vanilla vs fire)."""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

from dataset import Task, build_all, check_ok

TRAIN6_IDS = (
    "mem_style_pref",
    "jsonl_cost_rollup",
    "http_5xx_spike",
    "code_todo_owners",
    "csv_net_revenue",
    "ops_port_conflict",
)
DIRECT_FIRE_TOOLS = ("fire_pipe", "fgrep", "ffd", "fdu", "fjq", "fawk")


def select_tasks(all_tasks: list[Task], split: str) -> list[Task]:
    if split == "all":
        return all_tasks
    if split == "train6":
        wanted = set(TRAIN6_IDS)
        return [t for t in all_tasks if t.task_id in wanted]
    return [t for t in all_tasks if t.split == split]


def parse_ndjson(stdout_text: str) -> dict[str, Any]:
    text_parts: list[str] = []
    final_result = ""
    usage: dict[str, Any] = {}
    duration_ms = 0
    model_calls = 0
    exit_code = 0
    status = ""
    tool_counts: dict[str, int] = {}
    fire_pipe_errors = 0
    rlm_fire_calls = 0
    rlm_fire_errors = 0
    raw_tool_bytes = 0
    pending_tools: dict[str, tuple[str, Any]] = {}
    call_stack: list[tuple[str, Any]] = []
    call_trace: list[dict[str, Any]] = []
    error_samples: list[dict[str, Any]] = []

    def preview_args(args: Any) -> str:
        if isinstance(args, dict):
            for key in ("code", "command", "path", "args"):
                if key in args:
                    val = args[key]
                    text = val if isinstance(val, str) else json.dumps(val, ensure_ascii=False)
                    return text.replace("\n", "\\n")[:180]
            return json.dumps(args, ensure_ascii=False)[:180]
        return str(args or "")[:180]

    def is_rlm_fire(name: str, args: Any) -> bool:
        if name != "rlm" or not isinstance(args, dict):
            return False
        code = str(args.get("code") or "")
        return any(f"{fn}(" in code for fn in DIRECT_FIRE_TOOLS)

    for line in stdout_text.splitlines():
        line = line.strip()
        if not line or not line.startswith("{"):
            continue
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        etype = ev.get("type")
        if etype == "text":
            text_parts.append(str(ev.get("text") or ev.get("delta") or ""))
        elif etype == "tool_call":
            name = str(ev.get("name") or "")
            tool_counts[name] = tool_counts.get(name, 0) + 1
            args = ev.get("input")
            if args is None:
                args = ev.get("args")
            if is_rlm_fire(name, args):
                rlm_fire_calls += 1
            cid = str(ev.get("call_id") or ev.get("id") or "")
            if cid:
                pending_tools[cid] = (name, args)
            call_stack.append((name, args))
        elif etype == "tool_result":
            out = ev.get("output")
            if out is None:
                out = ev.get("text")
            out_s = out if isinstance(out, str) else json.dumps(out or "")
            raw_tool_bytes += len(out_s.encode("utf-8", errors="replace"))
            cid = str(ev.get("call_id") or ev.get("id") or "")
            tname, targs = pending_tools.pop(cid, ("", None))
            if not tname and call_stack:
                tname, targs = call_stack.pop(0)
            elif call_stack:
                for i, (nm, _) in enumerate(call_stack):
                    if nm == tname:
                        call_stack.pop(i)
                        break
            call_trace.append({
                "tool": tname,
                "preview": preview_args(targs),
                "is_error": bool(ev.get("is_error")),
                "out_bytes": len(out_s.encode("utf-8", errors="replace")),
            })
            if tname == "fire_pipe" and ev.get("is_error"):
                fire_pipe_errors += 1
                error_samples.append({"tool": tname, "args": targs, "error": out_s[:300]})
            elif is_rlm_fire(tname, targs) and ev.get("is_error"):
                rlm_fire_errors += 1
                error_samples.append({"tool": "rlm_fire", "args": targs, "error": out_s[:300]})
        elif etype == "result":
            final_result = str(ev.get("result") or "")
            usage = ev.get("usage") or {}
            duration_ms = int(ev.get("duration_ms") or 0)
            model_calls = int(ev.get("model_calls") or usage.get("api_calls") or 0)
            exit_code = int(ev.get("exit_code") or 0)
            status = str(ev.get("status") or "")

    answer = (final_result or "".join(text_parts)).strip()
    in_tok = int(usage.get("input_tokens") or 0)
    cached_tok = int(usage.get("cached_input_tokens") or 0)
    out_tok = int(usage.get("output_tokens") or 0)
    fire_pipe_calls = tool_counts.get("fire_pipe", 0)
    fire_tool_calls = sum(tool_counts.get(nm, 0) for nm in DIRECT_FIRE_TOOLS) + rlm_fire_calls
    shell_calls = tool_counts.get("shell", 0) + tool_counts.get("bash", 0)
    return {
        "answer": answer,
        "alt_answer": "".join(text_parts).strip(),
        "input_tokens": in_tok,
        "cached_tokens": cached_tok,
        "output_tokens": out_tok,
        "total_tokens": in_tok + out_tok,
        "uncached_tokens": max(0, in_tok - cached_tok) + out_tok,
        "model_calls": model_calls,
        "duration_ms": duration_ms,
        "exit_code": exit_code,
        "status": status,
        "tool_counts": tool_counts,
        "fire_pipe_calls": fire_pipe_calls,
        "fire_tool_calls": fire_tool_calls,
        "fire_pipe_errors": fire_pipe_errors,
        "rlm_fire_calls": rlm_fire_calls,
        "rlm_fire_errors": rlm_fire_errors,
        "shell_calls": shell_calls,
        "raw_tool_bytes": raw_tool_bytes,
        "call_trace": call_trace,
        "error_samples": error_samples,
    }


def run_one(
    graff_bin: Path,
    model: str,
    arm: str,
    task: Task,
    max_model_calls: int,
    extra_prompt: str,
    timeout_s: int,
) -> dict[str, Any]:
    # Keep real HOME so rotating OAuth credentials remain under graff's lock.
    env = dict(os.environ)
    if arm == "vanilla":
        env["GRAFF_FIRE_TOOLS"] = "0"
    else:
        env.pop("GRAFF_FIRE_TOOLS", None)

    prompt = task.prompt if not extra_prompt else f"{task.prompt}\n{extra_prompt}"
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
        prompt,
    ]
    t0 = time.monotonic()
    stderr_tail = ""
    try:
        proc = subprocess.run(
            cmd,
            cwd=task.corpus_dir,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout_s,
        )
        parsed = parse_ndjson(proc.stdout)
        stderr_tail = (proc.stderr or "").strip()[-400:]
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        parsed = parse_ndjson("")
        parsed["status"] = "timeout"
        stderr_tail = f"timed out after {timeout_s}s"
        rc = -1

    wall_ms = int((time.monotonic() - t0) * 1000)
    passed = check_ok(parsed["answer"], task.required) or check_ok(parsed["alt_answer"], task.required)
    return {
        "model": model,
        "arm": arm,
        "task_id": task.task_id,
        "domain": task.domain,
        "split": task.split,
        "mode": task.mode,
        "passed": passed,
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
        "fire_pipe_calls": parsed["fire_pipe_calls"],
        "fire_tool_calls": parsed["fire_tool_calls"],
        "fire_pipe_errors": parsed["fire_pipe_errors"],
        "rlm_fire_calls": parsed["rlm_fire_calls"],
        "rlm_fire_errors": parsed["rlm_fire_errors"],
        "shell_calls": parsed["shell_calls"],
        "tool_counts": parsed["tool_counts"],
        "call_trace": parsed["call_trace"],
        "error_samples": parsed["error_samples"],
        "answer_preview": parsed["answer"][:220],
        "stderr_tail": stderr_tail,
    }


def agg(rows: list[dict[str, Any]]) -> dict[str, Any]:
    n = len(rows)
    return {
        "n": n,
        "pass": sum(1 for r in rows if r["passed"]),
        "total_tokens": sum(r["total_tokens"] for r in rows),
        "uncached_tokens": sum(r["uncached_tokens"] for r in rows),
        "raw_tool_bytes": sum(r["raw_tool_bytes"] for r in rows),
        "model_calls": sum(r["model_calls"] for r in rows),
        "avg_s": round(sum(r["duration_ms"] for r in rows) / max(1, n) / 1000.0, 2),
        "fire_pipe_calls": sum(r["fire_pipe_calls"] for r in rows),
        "fire_tool_calls": sum(r["fire_tool_calls"] for r in rows),
        "fire_pipe_errors": sum(r["fire_pipe_errors"] for r in rows),
        "rlm_fire_calls": sum(r["rlm_fire_calls"] for r in rows),
        "rlm_fire_errors": sum(r["rlm_fire_errors"] for r in rows),
        "shell_calls": sum(r["shell_calls"] for r in rows),
    }


def print_summary(model: str, arm: str, split: str, rows: list[dict[str, Any]], dump_errors: bool, dump_calls: bool = False) -> dict[str, Any]:
    all_s = agg(rows)
    file_rows = [r for r in rows if r["mode"] == "files"]
    files_s = agg(file_rows)
    print(
        f"[{model} | {arm:7s} | {split:7s}] "
        f"all={all_s['pass']}/{all_s['n']} tok={all_s['total_tokens']:,} uncached={all_s['uncached_tokens']:,} "
        f"raw={all_s['raw_tool_bytes']:,}B calls={all_s['model_calls']} avg={all_s['avg_s']:.1f}s "
        f"fpipe={all_s['fire_pipe_calls']}(err={all_s['fire_pipe_errors']}) rlm_f={all_s['rlm_fire_calls']}(err={all_s['rlm_fire_errors']}) ftools={all_s['fire_tool_calls']} sh={all_s['shell_calls']}"
    )
    if file_rows and len(file_rows) != len(rows):
        print(
            f"  5-file-domains: "
            f"pass={files_s['pass']}/{files_s['n']} tok={files_s['total_tokens']:,} uncached={files_s['uncached_tokens']:,} "
            f"raw={files_s['raw_tool_bytes']:,}B calls={files_s['model_calls']} avg={files_s['avg_s']:.1f}s "
            f"fpipe={files_s['fire_pipe_calls']}(err={files_s['fire_pipe_errors']}) rlm_f={files_s['rlm_fire_calls']}(err={files_s['rlm_fire_errors']}) ftools={files_s['fire_tool_calls']} sh={files_s['shell_calls']}"
        )
    if dump_errors:
        for r in rows:
            if not r["passed"] or r["rc"] != 0:
                print(
                    f"  FAIL {r['task_id']}: rc={r['rc']} status={r['status']} tok={r['total_tokens']:,} "
                    f"tools={r['tool_counts']} ans={r['answer_preview']!r} err={r['stderr_tail']!r}"
                )
            for es in r["error_samples"]:
                print(f"  FPIPE_ERR {r['task_id']}: args={json.dumps(es['args'])[:200]} -> {es['error'][:200]!r}")
    if dump_calls:
        for r in rows:
            print(f"  CALLS {r['task_id']} (pass={r['passed']} tok={r['total_tokens']:,} calls={r['model_calls']}):")
            for step in r.get("call_trace", []):
                mark = "ERR" if step.get("is_error") else "ok "
                print(f"    [{mark} {step.get('out_bytes', 0):>5}B] {step.get('tool')}: {step.get('preview')}")
    return {"label": f"{model}:{arm}:{split}", "model": model, "arm": arm, "split": split, "all": all_s, "files": files_s, "tasks": rows}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--graff", type=Path, default=Path("./zig-out/bin/graff"))
    ap.add_argument("--models", required=True)
    ap.add_argument("--split", choices=["train", "heldout", "train6", "all"], default="train6")
    ap.add_argument("--arms", default="vanilla,fire")
    ap.add_argument("--workers", type=int, default=2)
    ap.add_argument("--max-model-calls", type=int, default=14)
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--extra-prompt", default="")
    ap.add_argument("--ledger", type=Path, default=None)
    ap.add_argument("--dump-errors", action="store_true")
    ap.add_argument("--dump-calls", action="store_true")
    args = ap.parse_args()

    graff_bin = args.graff.resolve()
    models = [m.strip() for m in args.models.split(",") if m.strip()]
    arms = [a.strip() for a in args.arms.split(",") if a.strip()]
    workers = max(1, args.workers)

    with tempfile.TemporaryDirectory(prefix="fire_ab_") as td:
        all_tasks, _ = build_all(Path(td))
        tasks = select_tasks(all_tasks, args.split)
        for model in models:
            for arm in arms:
                with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
                    rows = list(
                        ex.map(
                            lambda t: run_one(graff_bin, model, arm, t, args.max_model_calls, args.extra_prompt, args.timeout),
                            tasks,
                        )
                    )
                rows.sort(key=lambda r: r["task_id"])
                rec = print_summary(model, arm, args.split, rows, args.dump_errors, args.dump_calls)
                if args.ledger:
                    args.ledger.parent.mkdir(parents=True, exist_ok=True)
                    with args.ledger.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps(rec) + "\n")


if __name__ == "__main__":
    main()
