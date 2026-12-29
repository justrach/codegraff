"""Automated hill-climbing runner for Fire RLM & fire_pipe on 6 domains."""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import tempfile
from pathlib import Path
from typing import Any

from dataset import Task, build_all
from runtime import CandidateConfig, Metrics, find_fire_tools_dir, run_fire, run_vanilla

PIPE_DESC_V0 = (
    "Chain 1-8 native Fire tools (fgrep, ffd, fdu, fjq, fawk) via direct argv piping. "
    "Optional glob_ext discovers files via ffd and appends them to stage 0."
)

PIPE_DESC_V1 = (
    "Chain 1-8 native Fire tools (fgrep, ffd, fdu, fjq, fawk) via direct argv piping; "
    "optional glob_ext (jsonl/csv/log/zig/py/json/md) passes matching files to stage 0. "
    "Aggregate off-context (fjq -s for JSONL/JSON; fawk -F ',' for CSV; fawk -F '\\t' for TSV; "
    "fgrep -h skips filename prefixes) so output stays tiny."
)

CANDIDATES: dict[str, CandidateConfig] = {
    "c0_baseline": CandidateConfig(
        name="c0_baseline",
        sys_prompt_files=(
            "Use fire_pipe/fire tools or read_file to answer accurately. "
            "Aggregate data before returning it. Give a concise final answer with exact values."
        ),
        sys_prompt_db=(
            "Use fire_rlm to query events(id,ts,role,topic,body) and events_fts. "
            "Give a concise final answer with exact values."
        ),
        pipe_desc=PIPE_DESC_V0,
        stdout_cap_bytes=3200,
        max_turns_files=5,
        max_turns_db=4,
        expose_individual_tools=True,
        expose_read_file=True,
    ),
    "c1_pipe_only_one_call": CandidateConfig(
        name="c1_pipe_only_one_call",
        sys_prompt_files=(
            "Compute off-context with ONE fire_pipe call first (no parallel duplicates). "
            "Use glob_ext to target all matching files; use fgrep -h before fjq/fawk so lines have no filename prefix. "
            "Stop and answer concisely as soon as you have the exact values."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with ONE fire_rlm call first. "
            "Stop and answer concisely as soon as you have the exact values."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=2400,
        max_turns_files=4,
        max_turns_db=3,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
    "c2_compact_idioms": CandidateConfig(
        name="c2_compact_idioms",
        sys_prompt_files=(
            "Solve in 1 fire_pipe call when possible (no parallel duplicates). Return ONLY tiny aggregated results.\n"
            "- JSONL: glob_ext='jsonl', fgrep -h prefilter -> fjq -s 'map(select(...)) | ...'\n"
            "- JSON manifests: glob_ext='json', fjq -s '...' (each file parsed into array)\n"
            "- TSV logs: glob_ext='log', fawk -F '\\t' '...' (or fgrep -h first)\n"
            "- CSV: glob_ext='csv', fawk -F ',' 'FNR>1 && ...'\n"
            "- Code/docs: glob_ext='zig'/'py'/'md' with fgrep -rnE / -l / -c; exclude tests/ if asked.\n"
            "Stop immediately once answered; give exact numbers/names concisely."
        ),
        sys_prompt_db=(
            "Issue ONE fire_rlm call first (no parallel duplicates). "
            "Prefer sql with WHERE/ORDER BY id DESC LIMIT or FTS query + fgrep (!pat drops). "
            "Stop immediately once answered; quote key exact values concisely."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=1800,
        max_turns_files=4,
        max_turns_db=3,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
    "c3_ultra_lean": CandidateConfig(
        name="c3_ultra_lean",
        sys_prompt_files=(
            "1 fire_pipe call first; return only tiny final stats.\n"
            "JSONL/JSON: glob_ext + fjq -s (use fgrep -h to prefilter JSONL). "
            "CSV: glob_ext='csv' + fawk -F ',' 'FNR>1 && ...' (printf \"%.2f\" for USD). "
            "TSV: glob_ext='log' + fawk -F '\\t' '...' (fgrep -h if prefiltering). "
            "Code/docs: fgrep -l/-c or ffd; pass -h to drop filenames. "
            "Answer concisely with exact values; stop as soon as known."
        ),
        sys_prompt_db=(
            "1 fire_rlm call first. Tables: events(id,ts,role,topic,body), events_fts. "
            "Use sql ORDER BY id DESC or FTS query + fgrep (!pat drops). Answer concisely with exact values."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=1600,
        max_turns_files=3,
        max_turns_db=2,
        expose_individual_tools=False,
        expose_read_file=False,
    ),
    "c4_lean_with_read_fallback": CandidateConfig(
        name="c4_lean_with_read_fallback",
        sys_prompt_files=(
            "1 fire_pipe call first (no duplicates); aggregate off-context so output stays tiny.\n"
            "JSONL: glob_ext='jsonl', fgrep -h prefilter -> fjq -s '...'. "
            "JSON: glob_ext='json', fjq -s '...' (avoid shell quotes; args are argv). "
            "CSV: glob_ext='csv', fawk -F ',' 'FNR>1 && ...' (printf \"%.2f\" for USD). "
            "TSV: glob_ext='log', fawk -F '\\t' '...'. "
            "Code/docs: fgrep -nE / -l (use glob_ext='zig' or 'py' or 'md'). "
            "Use read_file only for a few targeted lines. Stop once answered."
        ),
        sys_prompt_db=(
            "1 fire_rlm call first. Table: events(id,ts,role,topic,body), events_fts. "
            "Use sql ORDER BY id DESC LIMIT 10 or FTS query + fgrep (!pat drops). Stop once answered."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=1600,
        max_turns_files=3,
        max_turns_db=2,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
    "c5_c1_tight": CandidateConfig(
        name="c5_c1_tight",
        sys_prompt_files=(
            "Compute off-context with 1 fire_pipe call first (no duplicates). "
            "Use glob_ext for matching files; fgrep -h drops filename prefixes before fjq/fawk. "
            "Stop and answer concisely once exact values are known."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with 1 fire_rlm call first. "
            "fgrep is already case-insensitive (!pat drops; never (?i)). "
            "Stop and answer concisely once exact values are known."
        ),
        pipe_desc=(
            "Chain 1-8 native Fire tools (fgrep, ffd, fdu, fjq, fawk) via argv piping; "
            "optional glob_ext passes matching files to stage 0. "
            "Aggregate off-context (fjq -s, fawk -F ',' or -F '\\t', fgrep -h) so output stays compact."
        ),
        stdout_cap_bytes=1600,
        max_turns_files=4,
        max_turns_db=3,
        expose_individual_tools=False,
        expose_read_file=False,
    ),
    "c6_c1_cap1600_read": CandidateConfig(
        name="c6_c1_cap1600_read",
        sys_prompt_files=(
            "Compute off-context with 1 fire_pipe call first (no duplicates). "
            "Use glob_ext for matching files; fgrep -h drops filename prefixes before fjq/fawk. "
            "Stop and answer concisely once exact values are known."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with 1 fire_rlm call first. "
            "fgrep is already case-insensitive (!pat drops; never (?i)). "
            "Stop and answer concisely once exact values are known."
        ),
        pipe_desc=(
            "Chain 1-8 native Fire tools (fgrep, ffd, fdu, fjq, fawk) via argv piping; "
            "optional glob_ext passes matching files to stage 0. "
            "Aggregate off-context (fjq -s, fawk -F ',' or -F '\\t', fgrep -h) so output stays compact."
        ),
        stdout_cap_bytes=1600,
        max_turns_files=4,
        max_turns_db=3,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
    "c7_c1_tight_v1": CandidateConfig(
        name="c7_c1_tight_v1",
        sys_prompt_files=(
            "Compute off-context with ONE fire_pipe call first (no parallel duplicates). "
            "Use glob_ext to target all matching files; use fgrep -h before fjq/fawk so lines have no filename prefix. "
            "Stop and answer concisely as soon as you have the exact values."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with ONE fire_rlm call first. "
            "fgrep is case-insensitive (!pat drops; never (?i)). "
            "Stop and answer concisely as soon as you have the exact values."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=2000,
        max_turns_files=4,
        max_turns_db=3,
        expose_individual_tools=False,
        expose_read_file=False,
    ),
    "c8_reliable_lean": CandidateConfig(
        name="c8_reliable_lean",
        sys_prompt_files=(
            "Compute off-context with ONE fire_pipe call first (no parallel duplicates). "
            "Use glob_ext to target matching files; use fgrep -h before fjq/fawk to drop filename prefixes; "
            "use fgrep -i (never (?i)). Stop and answer concisely as soon as you have the exact values."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with ONE fire_rlm call first. "
            "Use fgrep -i (!pat drops; never (?i)). Stop and answer concisely as soon as you have the exact values."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=2400,
        max_turns_files=6,
        max_turns_db=4,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
    "c9_compute_in_tool": CandidateConfig(
        name="c9_compute_in_tool",
        sys_prompt_files=(
            "Compute off-context with ONE fire_pipe call first (no parallel duplicates). "
            "Use glob_ext (omit dir/file args when set); fgrep -h drops filename prefixes before fjq/fawk; use fgrep -i (never (?i)). "
            "Always count/sum/group inside fawk or fjq — never tally raw lines by eye. Quote identifiers verbatim and stop once exact values are known."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with ONE fire_rlm call first. "
            "Use fgrep -i (!pat drops; never (?i)). Quote values verbatim and stop once exact values are known."
        ),
        pipe_desc=(
            "Chain 1-8 native Fire tools (fgrep, ffd, fdu, fjq, fawk) via direct argv piping; "
            "optional glob_ext passes matching files to stage 0 (omit file/dir args when set). "
            "Aggregate inside fjq -s (JSON/JSONL) or fawk ({c[$1]++} END{...}, -F ',' CSV, -F '\\t' TSV; fgrep -h drops filename prefix)."
        ),
        stdout_cap_bytes=2400,
        max_turns_files=6,
        max_turns_db=4,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
    "c10_best": CandidateConfig(
        name="c10_best",
        sys_prompt_files=(
            "Compute off-context with ONE fire_pipe call first (no parallel duplicates). "
            "Use glob_ext for single-extension sets (JSONL/JSON/CSV/TSV); for mixed-extension code, pass 'src' or '.' to fgrep -rn. "
            "Always count/sum inside fawk or fjq (never tally raw lines by eye); fgrep -h drops prefixes, fgrep -i ignores case. "
            "Stop and answer concisely as soon as you have the exact values."
        ),
        sys_prompt_db=(
            "Query events(id,ts,role,topic,body) / events_fts with ONE fire_rlm call first. "
            "Use fgrep -i (!pat drops; never (?i)). Stop and answer concisely as soon as you have the exact values."
        ),
        pipe_desc=PIPE_DESC_V1,
        stdout_cap_bytes=2400,
        max_turns_files=6,
        max_turns_db=4,
        expose_individual_tools=False,
        expose_read_file=True,
    ),
}


def fitness_score(results: list[Metrics]) -> int:
    passes = sum(1 for r in results if r.passed)
    toks = sum(r.overall_tokens for r in results)
    raw_b = sum(r.raw_in_root_bytes for r in results)
    return passes * 100_000 - toks - int(0.25 * raw_b)


def summarize(label: str, results: list[Metrics]) -> dict[str, Any]:
    passes = sum(1 for r in results if r.passed)
    total = len(results)
    toks = sum(r.overall_tokens for r in results)
    raw_b = sum(r.raw_in_root_bytes for r in results)
    turns = sum(r.turns for r in results)
    fit = fitness_score(results)
    print(f"[{label}] pass={passes}/{total} tok={toks:,} raw={raw_b:,}B turns={turns} fitness={fit:,}")
    return {
        "label": label,
        "pass": passes,
        "total": total,
        "overall_tokens": toks,
        "raw_bytes": raw_b,
        "turns": turns,
        "fitness": fit,
        "tasks": [
            {
                "id": r.task_id,
                "domain": r.domain,
                "split": r.split,
                "passed": r.passed,
                "tok": r.overall_tokens,
                "root_in": r.root_in,
                "root_out": r.root_out,
                "root_r": r.root_r,
                "raw_b": r.raw_in_root_bytes,
                "turns": r.turns,
                "tcalls": r.tool_calls,
                "answer": r.answer[:180],
            }
            for r in results
        ],
    }


def eval_batch(
    api_key: str,
    tasks: list[Task],
    fire_dir: Path,
    runner: str,
    cfg: CandidateConfig | None,
    *,
    model: str = "deepseek-flash",
    effort: str | None = "minimal",
) -> list[Metrics]:
    def _one(t: Task) -> Metrics:
        if runner == "vanilla":
            return run_vanilla(api_key, t, fire_dir, model=model, reasoning_effort=(None if effort == "__default__" else effort))
        assert cfg is not None
        return run_fire(api_key, t, cfg, fire_dir, model=model, reasoning_effort=effort)

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        results = list(ex.map(_one, tasks))
    return sorted(results, key=lambda r: r.task_id)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["vanilla", "fire", "compare"], required=True)
    ap.add_argument("--candidate", choices=sorted(CANDIDATES.keys()), default="c0_baseline")
    ap.add_argument("--split", choices=["train", "heldout", "all"], default="train")
    ap.add_argument("--model", default="deepseek-flash")
    ap.add_argument("--effort", choices=["minimal", "none", "default"], default="minimal")
    ap.add_argument("--ledger", type=Path, default=None)
    args = ap.parse_args()
    effort_val: str | None = "__default__" if args.effort == "default" else args.effort

    api_key = os.environ.get("CODEGRAFF_API_KEY", "").strip()
    if not api_key:
        raise SystemExit("CODEGRAFF_API_KEY env var required")
    fire_dir = find_fire_tools_dir()

    with tempfile.TemporaryDirectory(prefix="fire_hc_") as td:
        tasks, _ = build_all(Path(td))
        if args.split != "all":
            tasks = [t for t in tasks if t.split == args.split]

        rows: list[dict[str, Any]] = []
        prefix = "" if args.model == "deepseek-flash" else f"{args.model}:"
        if args.mode in ("vanilla", "compare"):
            vr = eval_batch(api_key, tasks, fire_dir, "vanilla", None, model=args.model, effort=effort_val)
            rows.append(summarize(f"{prefix}vanilla:{args.split}", vr))
        if args.mode in ("fire", "compare"):
            cfg = CANDIDATES[args.candidate]
            fr = eval_batch(api_key, tasks, fire_dir, "fire", cfg, model=args.model, effort=effort_val)
            rows.append(summarize(f"{prefix}{cfg.name}:{args.split}", fr))

        if args.ledger:
            args.ledger.parent.mkdir(parents=True, exist_ok=True)
            with args.ledger.open("a", encoding="utf-8") as fh:
                for row in rows:
                    fh.write(json.dumps(row) + "\n")

        for row in rows:
            failed = [t for t in row["tasks"] if not t["passed"]]
            if failed:
                print(f"  FAILS ({row['label']}):")
                for t in failed:
                    print(f"    - {t['id']}: tok={t['tok']} raw={t['raw_b']}B ans={t['answer']!r}")
            top3 = sorted(row["tasks"], key=lambda x: -x["tok"])[:3]
            print(f"  TOP3_TOK ({row['label']}): " + ", ".join(f"{t['id']}={t['tok']:,}" for t in top3))


if __name__ == "__main__":
    main()
