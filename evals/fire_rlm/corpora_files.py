"""Deterministic multi-domain corpus generators for Fire RLM/fire_pipe evals."""
from __future__ import annotations

import csv
import json
import random
import sqlite3
from pathlib import Path
from typing import Any


def build_sqlite_memory(root: Path, seed: int = 101) -> dict[str, Any]:
    rng = random.Random(seed)
    root.mkdir(parents=True, exist_ok=True)
    db_path = root / "memory.db"
    if db_path.exists():
        db_path.unlink()
    con = sqlite3.connect(str(db_path))
    con.execute("PRAGMA journal_mode=OFF")
    con.execute(
        "CREATE TABLE events (id INTEGER PRIMARY KEY, ts TEXT, role TEXT, "
        "topic TEXT, body TEXT)"
    )
    con.execute(
        "CREATE VIRTUAL TABLE events_fts USING fts5(body, topic, "
        "content='events', content_rowid='id')"
    )
    topics = ["build", "style", "ci", "deploy", "review", "tooling", "perf", "docs"]
    verbs = ["checked", "updated", "discussed", "reviewed", "noted", "logged"]
    objects = [
        "line wrapping rules in markdown docs",
        "formatter defaults for release notes",
        "cache eviction interval in staging",
        "worker retry jitter for batch jobs",
        "console summary column widths",
        "changelog bullet indentation",
        "lint warnings in legacy adapters",
        "test fixture timeout thresholds",
    ]
    rows: list[tuple[int, str, str, str, str]] = []
    for i in range(1, 15001):
        day = 1 + (i // 500)
        hr = (i * 7) % 24
        mn = (i * 13) % 60
        ts = f"2026-03-{day:02d}T{hr:02d}:{mn:02d}:00Z"
        role = "user" if i % 2 else "assistant"
        topic = rng.choice(topics)
        if i % 60 == 0:
            topic = "style"
            body = (
                f"Earlier draft style note #{i}: use {rng.choice(['tabs', '4 spaces', 'uppercase headers'])} "
                f"and {rng.choice(['verbose paragraphs', 'numbered tables'])} for status reports."
            )
        else:
            body = (
                f"Session note {i}: {rng.choice(verbs)} {rng.choice(objects)}; "
                f"module=svc-{rng.randint(1, 40)} ref=t{rng.randint(1000, 9999)} "
                f"elapsed_ms={rng.randint(12, 840)}."
            )
        rows.append((i, ts, role, topic, body))

    # Planted ground truth entries (late updates supersede earlier entries).
    planted = {
        1920: (
            "2026-03-04T11:20:00Z",
            "user",
            "style",
            "Old formatting preference: always format weekly status summaries as XML blocks with prose intros.",
        ),
        3410: (
            "2026-03-07T16:10:00Z",
            "user",
            "tooling",
            "Superseded operational rule OP-OLD-1: keep canary bake window at 10m in staging-west.",
        ),
        5220: (
            "2026-03-11T09:05:00Z",
            "user",
            "tooling",
            "Superseded operational rule OP-OLD-2: auto-retry failed billing exports up to 9 times.",
        ),
        8745: (
            "2026-03-18T14:30:00Z",
            "user",
            "tooling",
            "Workflow preference update: I explicitly prefer using snapshot-verify before merges, "
            "and I explicitly avoid using force-push-rebase on shared branches.",
        ),
        11205: (
            "2026-03-23T10:15:00Z",
            "user",
            "tooling",
            "Active operational rule OP-101: canary bake window is now 35m in staging-west (supersedes OP-OLD-1).",
        ),
        12680: (
            "2026-03-26T08:40:00Z",
            "user",
            "tooling",
            "Active operational rule OP-202: cap failed billing export retries at 3 attempts (supersedes OP-OLD-2).",
        ),
        13940: (
            "2026-03-28T19:00:00Z",
            "user",
            "style",
            "UPDATED formatting preference (final): write concise status digests using "
            "compact bullet-kv lines with ISO dates and no emoji.",
        ),
        14510: (
            "2026-03-30T12:00:00Z",
            "user",
            "tooling",
            "Active operational rule OP-303: freeze schema migrations on Friday after 16:00 UTC.",
        ),
    }
    for row_id, (ts, role, topic, body) in planted.items():
        rows[row_id - 1] = (row_id, ts, role, topic, body)

    con.executemany("INSERT INTO events(id, ts, role, topic, body) VALUES (?,?,?,?,?)", rows)
    con.execute("INSERT INTO events_fts(events_fts) VALUES ('rebuild')")
    con.commit()
    con.close()
    return {"db_path": db_path, "rows": len(rows)}


def build_jsonl_telemetry(root: Path, seed: int = 202) -> dict[str, Any]:
    rng = random.Random(seed)
    root.mkdir(parents=True, exist_ok=True)
    envs = ["prod", "staging", "dev"]
    regions = ["us-east", "us-west", "eu-central", "ap-south"]
    services = ["billing-edge", "auth-gw", "search-api", "ingest-core", "notify-hub"]
    components = ["pooler", "signer", "parser", "router", "cache-sync"]
    error_kinds = ["none", "timeout", "rate_limit", "bad_gateway", "tls_reset"]
    severities = ["info", "warn", "error", "critical"]

    prod_timeout_by_region: dict[str, int] = {}
    billing_503_count = 0
    billing_503_max = (-1, "")
    critical_retries: dict[str, int] = {}

    for fidx in range(150):
        fpath = root / f"shard_{fidx:03d}.jsonl"
        lines: list[str] = []
        for ridx in range(60):
            env = rng.choice(envs)
            region = rng.choice(regions)
            svc = rng.choice(services)
            comp = rng.choice(components)
            ek = rng.choices(error_kinds, weights=[60, 12, 10, 10, 8])[0]
            sev = rng.choices(severities, weights=[50, 25, 18, 7])[0]
            status = 200
            if ek == "timeout":
                status = 504
            elif ek == "bad_gateway":
                status = rng.choice([502, 503])
            elif ek == "rate_limit":
                status = 429
            latency = rng.randint(15, 2200)
            retries = rng.randint(0, 4) if sev != "critical" else rng.randint(1, 7)
            cost_cents = rng.randint(1, 45)
            # Bias region/component clearly so no accidental ties.
            if env == "prod" and ek == "timeout" and region == "eu-central":
                cost_cents += 25
            if sev == "critical" and comp == "signer":
                retries += 6
            trace_id = f"tr-{fidx:03d}-{ridx:02d}-{rng.randint(1000, 9999)}"
            if fidx == 117 and ridx == 42:
                svc = "billing-edge"
                status = 503
                ek = "bad_gateway"
                latency = 98765
                trace_id = "tr-bill-peak-98765"
            rec = {
                "ts": f"2026-04-{(fidx % 28) + 1:02d}T{ridx % 24:02d}:15:00Z",
                "env": env,
                "region": region,
                "service": svc,
                "component": comp,
                "error_kind": ek,
                "severity": sev,
                "status": status,
                "latency_ms": latency,
                "retries": retries,
                "cost_usd": round(cost_cents / 100.0, 2),
                "trace_id": trace_id,
            }
            lines.append(json.dumps(rec, separators=(",", ":")))
            if env == "prod" and ek == "timeout":
                prod_timeout_by_region[region] = prod_timeout_by_region.get(region, 0) + cost_cents
            if svc == "billing-edge" and status == 503:
                billing_503_count += 1
                if latency > billing_503_max[0]:
                    billing_503_max = (latency, trace_id)
            if sev == "critical":
                critical_retries[comp] = critical_retries.get(comp, 0) + retries
        fpath.write_text("\n".join(lines) + "\n", encoding="utf-8")

    top_region = max(prod_timeout_by_region.items(), key=lambda kv: kv[1])[0]
    total_cost = round(sum(prod_timeout_by_region.values()) / 100.0, 2)
    worst_comp, worst_retries = max(critical_retries.items(), key=lambda kv: kv[1])
    return {
        "total_cost": f"{total_cost:.2f}",
        "top_region": top_region,
        "billing_503_count": billing_503_count,
        "billing_max_trace": billing_503_max[1],
        "worst_comp": worst_comp,
        "worst_retries": worst_retries,
    }


def build_http_logs(root: Path, seed: int = 303) -> dict[str, Any]:
    rng = random.Random(seed)
    root.mkdir(parents=True, exist_ok=True)
    endpoints = ["/v1/query", "/v1/export", "/v1/auth", "/v1/billing", "/v1/health", "/v1/search"]
    tenants = ["acme", "globex", "initech", "umbrella", "soylent", "stark"]
    normal_ips = [f"10.0.{i // 10}.{10 + (i % 10)}" for i in range(40)]
    anomaly_ip = "203.0.113.77"
    spike_5xx: dict[str, int] = {}
    query_lat: dict[str, int] = {}
    ip_401: dict[str, int] = {}
    ip_200: set[str] = set()

    for fidx in range(25):
        fpath = root / f"access_{fidx:02d}.log"
        lines: list[str] = []
        for ridx in range(800):
            ep = rng.choice(endpoints)
            tenant = rng.choice(tenants)
            ip = rng.choice(normal_ips)
            status = rng.choices([200, 204, 400, 401, 404, 500, 502, 503], weights=[72, 6, 4, 3, 4, 4, 4, 3])[0]
            if status == 401:
                status = 400
            if status >= 500:
                ep = rng.choices(["/v1/export", "/v1/billing", "/v1/query", "/v1/search"], weights=[45, 30, 15, 10])[0]
            lat = rng.randint(8, 350)
            if ep == "/v1/query" and tenant == "globex":
                lat += 260
            # Controlled 401 noise on normal IPs (well under 50 each) and anomaly IP (> 50 + one 200).
            if fidx < 12 and ridx == 5:
                ip = anomaly_ip
                status = 401
            if fidx < 18 and ridx in (15, 25, 35):
                ip = anomaly_ip
                status = 401
            if fidx == 22 and ridx == 401:
                ip = anomaly_ip
                status = 200
                ep = "/v1/auth"
            if status == 200 and ip == normal_ips[ridx % len(normal_ips)]:
                pass
            if status == 401:
                ip_401[ip] = ip_401.get(ip, 0) + 1
            if status == 200:
                ip_200.add(ip)
            if status >= 500:
                spike_5xx[ep] = spike_5xx.get(ep, 0) + 1
            if ep == "/v1/query":
                query_lat[tenant] = query_lat.get(tenant, 0) + lat
            ts = f"2026-04-{(fidx % 25) + 1:02d}T{ridx % 24:02d}:{ridx % 60:02d}:00Z"
            lines.append(f"{ts}\tPOST\t{ep}\t{status}\t{lat}\t{tenant}\t{ip}\t{rng.randint(120, 9800)}")
        fpath.write_text("\n".join(lines) + "\n", encoding="utf-8")

    top2 = sorted(spike_5xx.items(), key=lambda kv: (-kv[1], kv[0]))[:2]
    slow_tenant, slow_sum = max(query_lat.items(), key=lambda kv: kv[1])
    anomalies = [(ip, c) for ip, c in ip_401.items() if c > 50 and ip in ip_200]
    assert len(anomalies) == 1, f"Expected 1 anomaly IP, got {anomalies}"
    return {
        "top2_5xx": top2,
        "slow_tenant": slow_tenant,
        "slow_lat_sum": slow_sum,
        "anomaly_ip": anomalies[0][0],
        "anomaly_401_count": anomalies[0][1],
    }


def build_source_code(root: Path, seed: int = 404) -> dict[str, Any]:
    rng = random.Random(seed)
    src = root / "src"
    tests = root / "tests"
    docs = root / "docs"
    for d in (src, tests, docs):
        d.mkdir(parents=True, exist_ok=True)

    owners = ["@mira", "@devon", "@sana", "@tobias", "@priya"]
    deprecated_files = {"token_mint.zig", "webhook_hmac.zig", "legacy_bridge.py", "session_cookie.zig"}
    fixme_target_counts = {"@mira": 19, "@devon": 7, "@sana": 11, "@tobias": 5, "@priya": 9}
    fixme_pool: list[str] = []
    for owner, cnt in fixme_target_counts.items():
        fixme_pool.extend([owner] * cnt)
    rng.shuffle(fixme_pool)

    code_files: list[Path] = []
    src_names = sorted(deprecated_files) + [
        "config_loader.zig",
        "env_override.zig",
        "defaults.zig",
    ]
    for idx in range(53):
        ext = ".zig" if idx % 3 else ".py"
        src_names.append(f"mod_{idx:02d}{ext}")
    for name in src_names:
        code_files.append(src / name)
    for idx in range(12):
        code_files.append(tests / f"test_case_{idx:02d}.{'zig' if idx % 2 else 'py'}")
    doc_files = [docs / f"guide_{idx:02d}.md" for idx in range(8)]

    fixme_cursor = 0
    for fpath in code_files:
        is_test = fpath.parent == tests
        name = fpath.name
        is_zig = fpath.suffix == ".zig"
        cmt = "//" if is_zig else "#"
        chunks = [f"{cmt} Module {name} generated for retrieval evaluation."]
        if name == "config_loader.zig":
            chunks.append(
                "// Config precedence resolved here (highest to lowest):\n"
                "// 1. cli_flag (checked first in loadEffectiveConfig)\n"
                "// 2. delegates to env_override.zig for step 2\n"
                "// 3. profile_file (loaded when neither cli_flag nor env override sets key)\n"
                "// 4. delegates to defaults.zig for step 4\n"
                "pub fn precedence() []const []const u8 { return &.{\"cli_flag\", \"env_var\", \"profile_file\", \"builtin_default\"}; }\n"
            )
        elif name == "env_override.zig":
            chunks.append(
                "// Step 2 in config resolution: env_var overrides profile_file and builtin_default.\n"
                "pub fn readEnvOverride(key: []const u8) ?[]const u8 { _ = key; return null; }\n"
            )
        elif name == "defaults.zig":
            chunks.append(
                "// Step 4 (lowest priority): builtin_default fallback when no higher source is present.\n"
                "pub const fallback = \"builtin_default\";\n"
            )
        if name in deprecated_files:
            chunks.append(f"fn callLegacy(buf: []const u8) void {{ _ = legacy_sign_v1(buf); }}")
        if is_test and fpath.name in ("test_case_01.py", "test_case_04.zig", "test_case_09.py"):
            chunks.append(f"{cmt} Test coverage for deprecated helper\nlegacy_sign_v1(\"fixture\")")
        if not is_test and name not in ("config_loader.zig", "env_override.zig", "defaults.zig"):
            if fixme_cursor < len(fixme_pool):
                for _ in range(min(2, len(fixme_pool) - fixme_cursor)):
                    owner = fixme_pool[fixme_cursor]
                    fixme_cursor += 1
                    chunks.append(f"{cmt} FIXME({owner}): tighten timeout boundary check {fixme_cursor}")
        # Pad with realistic boilerplate so total corpus is ~1.5 MB.
        for j in range(180):
            chunks.append(
                f"{cmt} helper_{j}: value={rng.randint(100, 999)} checksum={rng.randint(10000, 99999)} TODO(backlog): clean up"
            )
        fpath.write_text("\n".join(chunks) + "\n", encoding="utf-8")

    for idx, dpath in enumerate(doc_files):
        lines = [f"# Guide {idx:02d}", "Historical note: older prototypes considered profile_file before cli_flag (obsolete)."]
        for j in range(160):
            lines.append(f"- Section {j}: operational reference note for service slice {rng.randint(1, 30)}.")
        dpath.write_text("\n".join(lines) + "\n", encoding="utf-8")

    assert fixme_cursor == len(fixme_pool)
    return {
        "deprecated_count": len(deprecated_files),
        "deprecated_files": sorted(deprecated_files),
        "top_fixme_owner": "@mira",
        "top_fixme_count": fixme_target_counts["@mira"],
        "precedence": ["cli_flag", "env_var", "profile_file", "builtin_default"],
    }


def build_csv_ledger(root: Path, seed: int = 505) -> dict[str, Any]:
    rng = random.Random(seed)
    root.mkdir(parents=True, exist_ok=True)
    tiers = ["enterprise", "growth", "starter"]
    regions = ["NA", "EMEA", "APAC", "LATAM"]
    statuses = ["paid", "settled", "refunded", "void"]
    ent_by_region: dict[str, int] = {}
    month_rev: dict[str, int] = {}
    month_cogs: dict[str, int] = {}

    dup_specs = [
        ("INV-DUP-4401", "2025-02", "2025-07", 450000, 210000),
        ("INV-DUP-8812", "2025-05", "2025-11", 325000, 150000),
    ]
    dup_total_cents = sum(a[3] * 2 for a in dup_specs)

    seq = 100000
    for m in range(1, 13):
        month = f"2025-{m:02d}"
        fpath = root / f"{month}.csv"
        with fpath.open("w", newline="", encoding="utf-8") as fh:
            w = csv.writer(fh)
            w.writerow(["month", "invoice_id", "account_tier", "region", "status", "amount_cents", "cogs_cents"])
            for ridx in range(2000):
                seq += 1
                inv = f"INV-{m:02d}-{seq}"
                tier = rng.choices(tiers, weights=[25, 40, 35])[0]
                reg = rng.choice(regions)
                st = rng.choices(statuses, weights=[50, 36, 8, 6])[0]
                amt = rng.randint(5000, 95000)
                if tier == "enterprise" and reg == "EMEA":
                    amt += 40000
                # Distinctly lower gross margin in 2025-09.
                if month == "2025-09":
                    cogs = int(amt * rng.uniform(0.72, 0.80))
                else:
                    cogs = int(amt * rng.uniform(0.28, 0.42))
                w.writerow([month, inv, tier, reg, st, amt, cogs])
                if st not in ("refunded", "void"):
                    month_rev[month] = month_rev.get(month, 0) + amt
                    month_cogs[month] = month_cogs.get(month, 0) + cogs
                    if tier == "enterprise":
                        ent_by_region[reg] = ent_by_region.get(reg, 0) + amt
            for inv, m1, m2, amt, cogs in dup_specs:
                if month in (m1, m2):
                    w.writerow([month, inv, "growth", "NA", "paid", amt, cogs])
                    month_rev[month] = month_rev.get(month, 0) + amt
                    month_cogs[month] = month_cogs.get(month, 0) + cogs

    top_reg = max(ent_by_region.items(), key=lambda kv: kv[1])[0]
    net_ent = round(sum(ent_by_region.values()) / 100.0, 2)
    margins = {m: ((month_rev[m] - month_cogs[m]) / month_rev[m]) * 100.0 for m in month_rev}
    worst_month, worst_margin = min(margins.items(), key=lambda kv: kv[1])
    return {
        "ent_net_rev": f"{net_ent:.2f}",
        "ent_top_region": top_reg,
        "dup_invoices": [d[0] for d in dup_specs],
        "dup_combined_usd": f"{dup_total_cents / 100.0:.2f}",
        "worst_margin_month": worst_month,
        "worst_margin_pct": f"{worst_margin:.1f}",
    }


def build_ops_configs(root: Path, seed: int = 606) -> dict[str, Any]:
    rng = random.Random(seed)
    svc_dir = root / "services"
    doc_dir = root / "incidents"
    svc_dir.mkdir(parents=True, exist_ok=True)
    doc_dir.mkdir(parents=True, exist_ok=True)

    conflict_pair = ("billing-worker", "ledger-sync")
    conflict_port = 8443
    cve_services = {"edge-proxy", "webhook-relay", "audit-ingest"}
    safe_versions = ["3.4.2", "3.4.5", "3.5.0", "3.5.1"]
    vuln_versions = {"edge-proxy": "3.3.9", "webhook-relay": "3.4.1", "audit-ingest": "3.2.8"}

    svc_names = sorted(list(conflict_pair) + list(cve_services) + [f"svc-node-{i:02d}" for i in range(35)])
    for idx, name in enumerate(svc_names):
        port = conflict_port if name in conflict_pair else 9000 + idx
        tls = vuln_versions[name] if name in cve_services else rng.choice(safe_versions)
        manifest = {
            "service": name,
            "owner": f"team-{idx % 6}",
            "listen_port": port,
            "region_tier": rng.choice(["tier1", "tier2"]),
            "deps": {
                "libtls": tls,
                "libz": "1.3.1",
                "libhttp": rng.choice(["2.1.0", "2.2.4"]),
            },
            "replicas": rng.randint(2, 12),
            "labels": {f"k{j}": f"val-{rng.randint(100, 999)}" for j in range(40)},
        }
        (svc_dir / f"{name}.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    for idx in range(20):
        lines = [f"# Incident & RFC Note {idx:02d}"]
        if idx == 4:
            lines.append("Deploy Policy POL-19: initial canary soak duration is 15m across prod-east.")
        elif idx == 16:
            lines.append(
                "Deploy Policy POL-42 (SUPERSEDES POL-19): mandatory canary soak duration is now 45m "
                "before promoting any release to prod-east."
            )
        else:
            lines.append(f"Routine incident summary for ticket INC-{2000 + idx}: resolved with config reload.")
        for j in range(220):
            lines.append(f"log-entry {j}: service check ok latency_ms={rng.randint(10, 400)} node=n{rng.randint(1, 90)}")
        (doc_dir / f"rfc_{idx:02d}.md").write_text("\n".join(lines) + "\n", encoding="utf-8")

    return {
        "conflict_services": sorted(conflict_pair),
        "conflict_port": conflict_port,
        "new_policy": "POL-42",
        "old_policy": "POL-19",
        "soak_duration": "45m",
        "cve_services": sorted(cve_services),
        "cve_count": len(cve_services),
    }
