"""Six-domain, 18-task (12 train / 6 held-out) dataset & verifier."""
from __future__ import annotations

import argparse
import csv
import json
import re
import sqlite3
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from corpora_files import (
    build_csv_ledger,
    build_http_logs,
    build_jsonl_telemetry,
    build_ops_configs,
    build_source_code,
    build_sqlite_memory,
)


@dataclass(frozen=True)
class Task:
    task_id: str
    domain: str
    split: str  # "train" | "heldout"
    mode: str  # "db" | "files"
    corpus_dir: Path
    prompt: str
    required: tuple[str, ...]


def normalize_text(text: str) -> str:
    return re.sub(r"(?<=\d),(?=\d)", "", text.lower())


def check_ok(text: str, required: tuple[str, ...]) -> bool:
    norm = normalize_text(text)
    return all(normalize_text(tok) in norm for tok in required)


def build_all(base_dir: Path) -> tuple[list[Task], dict[str, dict[str, Any]]]:
    base_dir.mkdir(parents=True, exist_ok=True)
    mem_dir = base_dir / "sqlite_memory"
    jsonl_dir = base_dir / "jsonl_telemetry"
    http_dir = base_dir / "http_logs"
    code_dir = base_dir / "source_code"
    csv_dir = base_dir / "csv_ledger"
    ops_dir = base_dir / "ops_configs"

    meta = {
        "sqlite_memory": build_sqlite_memory(mem_dir),
        "jsonl_telemetry": build_jsonl_telemetry(jsonl_dir),
        "http_logs": build_http_logs(http_dir),
        "source_code": build_source_code(code_dir),
        "csv_ledger": build_csv_ledger(csv_dir),
        "ops_configs": build_ops_configs(ops_dir),
    }

    j = meta["jsonl_telemetry"]
    h = meta["http_logs"]
    c = meta["source_code"]
    l = meta["csv_ledger"]
    o = meta["ops_configs"]

    tasks = [
        # Domain 1: SQLite Memory DB (2 train, 1 held-out)
        Task(
            "mem_style_pref", "sqlite_memory", "train", "db", mem_dir,
            "From the session events database, find the final UPDATED formatting preference for status digests. Quote the key style details.",
            ("compact bullet-kv", "iso dates", "no emoji"),
        ),
        Task(
            "mem_pos_neg_contrast", "sqlite_memory", "train", "db", mem_dir,
            "From the session events database, find the workflow preference note that contrasts what is explicitly preferred versus explicitly avoided. Name both.",
            ("snapshot-verify", "force-push-rebase"),
        ),
        Task(
            "mem_multi_rule", "sqlite_memory", "heldout", "db", mem_dir,
            "From the session events database, list all three currently active operational rules (OP-xxx) with their active values.",
            ("op-101", "35m", "op-202", "op-303", "16:00"),
        ),
        # Domain 2: JSONL Telemetry (2 train, 1 held-out)
        Task(
            "jsonl_cost_rollup", "jsonl_telemetry", "train", "files", jsonl_dir,
            "Across all .jsonl files in this workspace, compute the exact total cost_usd (2 decimal places) and top region by cost for rows where env=='prod' and error_kind=='timeout'.",
            (j["total_cost"], j["top_region"]),
        ),
        Task(
            "jsonl_error_triage", "jsonl_telemetry", "train", "files", jsonl_dir,
            "Across all .jsonl files, count how many rows have service=='billing-edge' and status==503, and report the trace_id with the highest latency_ms among them.",
            (str(j["billing_503_count"]), j["billing_max_trace"]),
        ),
        Task(
            "jsonl_worst_component", "jsonl_telemetry", "heldout", "files", jsonl_dir,
            "Across all .jsonl files, find the component with the highest total retries among rows where severity=='critical' and report its exact retry sum.",
            (j["worst_comp"], str(j["worst_retries"])),
        ),
        # Domain 3: HTTP Access Logs (2 train, 1 held-out)
        Task(
            "http_5xx_spike", "http_logs", "train", "files", http_dir,
            "Across all TSV .log files (columns: ts, method, path, status, latency_ms, tenant, ip, bytes), find the top 2 endpoints by 5xx status count (>=500) and their exact counts.",
            (h["top2_5xx"][0][0], str(h["top2_5xx"][0][1]), h["top2_5xx"][1][0], str(h["top2_5xx"][1][1])),
        ),
        Task(
            "http_slow_tenant", "http_logs", "train", "files", http_dir,
            "Across all TSV .log files (columns: ts, method, path, status, latency_ms, tenant, ip, bytes), find the tenant with the highest total latency_ms on /v1/query and report the exact sum.",
            (h["slow_tenant"], str(h["slow_lat_sum"])),
        ),
        Task(
            "http_auth_anomaly", "http_logs", "heldout", "files", http_dir,
            "Across all TSV .log files (columns: ts, method, path, status, latency_ms, tenant, ip, bytes), find the single IP with more than 50 status=401 responses that also received a status=200 response, plus its exact 401 count.",
            (h["anomaly_ip"], str(h["anomaly_401_count"])),
        ),
        # Domain 4: Source Codebase (2 train, 1 held-out)
        Task(
            "code_deprecated_callers", "source_code", "train", "files", code_dir,
            "In this codebase, find all non-test source files (excluding tests/) calling legacy_sign_v1(. Report the exact file count and every filename.",
            (str(c["deprecated_count"]), *c["deprecated_files"]),
        ),
        Task(
            "code_todo_owners", "source_code", "train", "files", code_dir,
            "Across all .zig and .py files in src/, find which @owner handle has the most FIXME(@owner) tags and report the exact count.",
            (c["top_fixme_owner"], str(c["top_fixme_count"])),
        ),
        Task(
            "code_config_precedence", "source_code", "heldout", "files", code_dir,
            "Determine the exact active config precedence order (highest to lowest) across src/config_loader.zig, src/env_override.zig, and src/defaults.zig. List all four source names.",
            tuple(c["precedence"]),
        ),
        # Domain 5: CSV Financial Ledger (2 train, 1 held-out)
        Task(
            "csv_net_revenue", "csv_ledger", "train", "files", csv_dir,
            "Across all monthly .csv files (month,invoice_id,account_tier,region,status,amount_cents,cogs_cents), compute exact net revenue in USD (amount_cents/100, 2 decimals) for account_tier=='enterprise' excluding status in {refunded, void}, and name the top region.",
            (l["ent_net_rev"], l["ent_top_region"]),
        ),
        Task(
            "csv_duplicate_invoices", "csv_ledger", "train", "files", csv_dir,
            "Across all monthly .csv files, find the two invoice_id values appearing more than once and report their combined USD amount across all occurrences (amount_cents/100, 2 decimals).",
            (*l["dup_invoices"], l["dup_combined_usd"]),
        ),
        Task(
            "csv_margin_drop", "csv_ledger", "heldout", "files", csv_dir,
            "Across all monthly .csv files, excluding status in {refunded, void}, find the month (YYYY-MM) with the lowest gross margin percentage ((sum(amount_cents)-sum(cogs_cents))/sum(amount_cents)*100) and report it to 1 decimal place.",
            (l["worst_margin_month"], l["worst_margin_pct"]),
        ),
        # Domain 6: Ops Configs & Postmortems (2 train, 1 held-out)
        Task(
            "ops_port_conflict", "ops_configs", "train", "files", ops_dir,
            "Across services/*.json manifests, find the two services sharing the same listen_port and report both service names and the port number.",
            (*o["conflict_services"], str(o["conflict_port"])),
        ),
        Task(
            "ops_policy_override", "ops_configs", "train", "files", ops_dir,
            "Across incidents/*.md docs, find the superseding deploy policy ID, the policy ID it supersedes, and the mandatory canary soak duration.",
            (o["new_policy"], o["old_policy"], o["soak_duration"]),
        ),
        Task(
            "ops_cve_exposure", "ops_configs", "heldout", "files", ops_dir,
            "Across services/*.json manifests, find every service pinning deps.libtls strictly below 3.4.2. Report the exact count and all service names.",
            (str(o["cve_count"]), *o["cve_services"]),
        ),
    ]
    return tasks, meta


def verify_all(base_dir: Path) -> None:
    t0 = time.time()
    tasks, meta = build_all(base_dir)
    assert len(tasks) == 18
    assert sum(1 for t in tasks if t.split == "train") == 12
    assert sum(1 for t in tasks if t.split == "heldout") == 6

    # Independently re-verify each domain from disk.
    con = sqlite3.connect(str(base_dir / "sqlite_memory" / "memory.db"))
    cnt = con.execute("SELECT COUNT(*) FROM events").fetchone()[0]
    assert cnt == 15000
    assert con.execute("SELECT COUNT(*) FROM events_fts WHERE events_fts MATCH 'compact'").fetchone()[0] >= 1
    con.close()

    # JSONL
    j_sum = 0
    j_503 = 0
    for p in sorted((base_dir / "jsonl_telemetry").glob("*.jsonl")):
        for line in p.read_text(encoding="utf-8").splitlines():
            r = json.loads(line)
            if r["env"] == "prod" and r["error_kind"] == "timeout":
                j_sum += round(r["cost_usd"] * 100)
            if r["service"] == "billing-edge" and r["status"] == 503:
                j_503 += 1
    assert f"{j_sum / 100.0:.2f}" == meta["jsonl_telemetry"]["total_cost"]
    assert j_503 == meta["jsonl_telemetry"]["billing_503_count"]

    # HTTP logs
    ip_401: dict[str, int] = {}
    ip_200: set[str] = set()
    for p in sorted((base_dir / "http_logs").glob("*.log")):
        for line in p.read_text(encoding="utf-8").splitlines():
            cols = line.split("\t")
            st, ip = int(cols[3]), cols[6]
            if st == 401:
                ip_401[ip] = ip_401.get(ip, 0) + 1
            elif st == 200:
                ip_200.add(ip)
    assert meta["http_logs"]["anomaly_ip"] in ip_200
    assert ip_401[meta["http_logs"]["anomaly_ip"]] > 50

    # Source code
    hits = [
        p.name
        for p in sorted((base_dir / "source_code" / "src").glob("*"))
        if "legacy_sign_v1(" in p.read_text(encoding="utf-8")
    ]
    assert sorted(hits) == meta["source_code"]["deprecated_files"]

    # CSV ledger
    seen: dict[str, list[int]] = {}
    for p in sorted((base_dir / "csv_ledger").glob("*.csv")):
        with p.open(encoding="utf-8") as fh:
            for row in csv.DictReader(fh):
                seen.setdefault(row["invoice_id"], []).append(int(row["amount_cents"]))
    dups = sorted(k for k, v in seen.items() if len(v) > 1)
    assert dups == sorted(meta["csv_ledger"]["dup_invoices"])

    # Ops configs
    ports: dict[int, list[str]] = {}
    cve: list[str] = []
    for p in sorted((base_dir / "ops_configs" / "services").glob("*.json")):
        d = json.loads(p.read_text(encoding="utf-8"))
        ports.setdefault(d["listen_port"], []).append(d["service"])
        ver = tuple(int(x) for x in d["deps"]["libtls"].split("."))
        if ver < (3, 4, 2):
            cve.append(d["service"])
    conflicts = [v for v in ports.values() if len(v) > 1]
    assert len(conflicts) == 1 and sorted(conflicts[0]) == meta["ops_configs"]["conflict_services"]
    assert sorted(cve) == meta["ops_configs"]["cve_services"]

    elapsed = time.time() - t0
    print(f"Verified 18 tasks (12 train, 6 heldout) across 6 domains in {elapsed:.2f}s")
    for dom in ("sqlite_memory", "jsonl_telemetry", "http_logs", "source_code", "csv_ledger", "ops_configs"):
        dpath = base_dir / dom
        sz = sum(f.stat().st_size for f in dpath.rglob("*") if f.is_file())
        nf = sum(1 for f in dpath.rglob("*") if f.is_file())
        print(f"  {dom:16s} files={nf:3d} size={sz / 1024 / 1024:.2f} MB")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--out", type=Path, default=None)
    args = ap.parse_args()
    if args.verify:
        with tempfile.TemporaryDirectory(prefix="fire_rlm_ds_") as td:
            verify_all(Path(td))
    elif args.out is not None:
        verify_all(args.out)


if __name__ == "__main__":
    main()
