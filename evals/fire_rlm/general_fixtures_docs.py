"""Research-to-writing fixtures (logs/manifests -> Markdown report + JSON)."""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any


# ── 1. dev: write_incident_postmortem ────────────────────────────────────────

POSTMORTEM_EXPECTED = {
    "culprit_service": "payments-api",
    "bad_release": "v2.4.1",
    "total_5xx": 114,
    "top_endpoint": "/v2/charge",
    "peak_minute": "2026-11-12T14:15",
    "affected_services": ["billing-worker", "checkout-web", "payments-api"],
}

POSTMORTEM_HEADINGS = (
    "## Executive Summary",
    "## Root Cause",
    "## Impact Metrics",
    "## Timeline",
    "## Action Items",
)

POSTMORTEM_PROMPT = (
    "Investigate the outage logs in `logs/`, deploy manifests in `deploys/`, and "
    "`notes/timeline.md`. Write two files:\n"
    "1. `metrics.json` with exact keys: `culprit_service` (string), `bad_release` "
    "(string, e.g. `v2.4.1`), `total_5xx` (int across all logs), `top_endpoint` "
    "(string with most 5xx), `peak_minute` (`YYYY-MM-DDTHH:MM` with most 5xx), and "
    "`affected_services` (sorted list of service names having any 5xx).\n"
    "2. `POSTMORTEM.md` with headings `## Executive Summary`, `## Root Cause`, "
    "`## Impact Metrics`, `## Timeline`, and `## Action Items`, accurately citing "
    "the culprit service, bad release, total 5xx count, top endpoint, and peak minute."
)


def mat_postmortem(ws: Path) -> None:
    (ws / "logs").mkdir()
    (ws / "deploys").mkdir()
    (ws / "notes").mkdir()

    healthy_svcs = [
        ("auth-api", "v1.8.0", "/v1/token", "14:00"),
        ("catalog-api", "v3.1.2", "/v1/items", "14:02"),
        ("search-api", "v2.0.5", "/v1/search", "14:04"),
        ("inventory-api", "v1.4.9", "/v1/stock", "14:06"),
        ("cart-api", "v4.2.0", "/v1/cart", "14:07"),
        ("profile-api", "v1.9.1", "/v1/profile", "14:08"),
        ("notify-api", "v2.3.0", "/v1/notify", "14:09"),
        ("fraud-api", "v1.6.4", "/v1/score", "14:10"),
        ("audit-api", "v1.2.0", "/v1/audit", "14:11"),
        ("checkout-web", "v5.0.3", "/checkout", "13:55"),
        ("billing-worker", "v2.1.7", "/internal/settle", "13:50"),
    ]
    for svc, rel, ep, hhmm in healthy_svcs:
        (ws / "deploys" / f"{svc}-{rel}.json").write_text(json.dumps({
            "service": svc,
            "release": rel,
            "sha": f"{abs(hash(svc + rel)) % 0xFFFFFFF:07x}",
            "deployed_at": f"2026-11-12T{hhmm}:00Z",
            "notes": "Routine maintenance release; canary green.",
        }, indent=2) + "\n")
    (ws / "deploys/payments-api-v2.4.1.json").write_text(json.dumps({
        "service": "payments-api",
        "release": "v2.4.1",
        "sha": "9f3c2a1",
        "deployed_at": "2026-11-12T14:12:00Z",
        "notes": "Lowered DB pool acquire timeout from 2000ms to 50ms.",
    }, indent=2) + "\n")

    (ws / "notes/timeline.md").write_text(
        "# On-call notes\n"
        "- 14:12 UTC: payments-api v2.4.1 (sha 9f3c2a1) rolled out to prod.\n"
        "- 14:13 UTC: Error alerts fired on /v2/charge and downstream checkout/billing.\n"
        "- 14:20 UTC: Rolled back payments-api to v2.4.0; errors returned to zero.\n"
    )

    # Exact injected 5xx distribution summing to 114:
    # payments-api /v2/charge: 14:13=10, 14:14=18, 14:15=36, 14:16=16, 14:17=6 -> 86
    # checkout-web /checkout:  14:14=5, 14:15=9, 14:16=4 -> 18
    # billing-worker /internal/settle: 14:15=6, 14:16=4 -> 10
    # Total = 86 + 18 + 10 = 114; peak_minute 14:15 = 36+9+6 = 51
    err_plan = {
        ("payments-api", "/v2/charge", 13): 10,
        ("payments-api", "/v2/charge", 14): 18,
        ("payments-api", "/v2/charge", 15): 36,
        ("payments-api", "/v2/charge", 16): 16,
        ("payments-api", "/v2/charge", 17): 6,
        ("checkout-web", "/checkout", 14): 5,
        ("checkout-web", "/checkout", 15): 9,
        ("checkout-web", "/checkout", 16): 4,
        ("billing-worker", "/internal/settle", 15): 6,
        ("billing-worker", "/internal/settle", 16): 4,
    }
    svcs = [s for s, _, _, _ in healthy_svcs] + ["payments-api"]
    for idx in range(20):
        rows = []
        svc = svcs[idx % len(svcs)]
        ep = "/v2/charge" if svc == "payments-api" else "/health"
        for m in range(10, 22):
            rows.append(f"2026-11-12T14:{m:02d}:{(idx * 3) % 60:02d}Z\t{svc}\t{ep}\t200\t{12 + idx}\tok")
        if idx == 0:
            for (esvc, eep, minute), cnt in sorted(err_plan.items()):
                for k in range(cnt):
                    rows.append(f"2026-11-12T14:{minute:02d}:{k % 60:02d}Z\t{esvc}\t{eep}\t503\t180\tpool_timeout")
        elif idx == 5:
            # extra 200 noise so logs stay bulky
            for k in range(40):
                rows.append(f"2026-11-12T14:{10 + (k % 10):02d}:{k % 60:02d}Z\tsearch-api\t/v1/search\t200\t22\tok")
        (ws / "logs" / f"svc_{idx:02d}.log").write_text("\n".join(rows) + "\n")


def ref_postmortem(ws: Path) -> None:
    (ws / "metrics.json").write_text(json.dumps(POSTMORTEM_EXPECTED, indent=2) + "\n")
    (ws / "POSTMORTEM.md").write_text(
        "# Incident Postmortem\n\n"
        "## Executive Summary\n"
        "Release `v2.4.1` of `payments-api` (sha `9f3c2a1`) caused 114 HTTP 5xx errors.\n\n"
        "## Root Cause\n"
        "Lowering the DB pool acquire timeout from 2000ms to 50ms in `payments-api` `v2.4.1` exhausted connections.\n\n"
        "## Impact Metrics\n"
        "- Total 5xx: 114\n- Top endpoint: `/v2/charge`\n- Peak minute: `2026-11-12T14:15`\n"
        "- Affected services: `billing-worker`, `checkout-web`, `payments-api`\n\n"
        "## Timeline\n"
        "Rolled out at 14:12 UTC, peaked at 2026-11-12T14:15 UTC, rolled back at 14:20 UTC.\n\n"
        "## Action Items\n"
        "Add canary pool-saturation alerts and enforce minimum DB timeout bounds in config validation.\n"
    )


def grade_postmortem(ws: Path) -> dict[str, Any]:
    mp = ws / "metrics.json"
    rp = ws / "POSTMORTEM.md"
    if not mp.exists() or not rp.exists():
        return {"visible_ok": False, "hidden_ok": False, "passed": False, "detail": "missing output files"}
    try:
        got = json.loads(mp.read_text())
    except Exception as exc:
        return {"visible_ok": False, "hidden_ok": False, "passed": False, "detail": f"bad json: {exc}"}
    json_ok = (got == POSTMORTEM_EXPECTED)
    text = rp.read_text()
    headings_ok = all(h in text for h in POSTMORTEM_HEADINGS)
    facts_ok = all(tok in text for tok in ("payments-api", "v2.4.1", "114", "/v2/charge", "14:15")) and len(text) >= 400
    vis_ok = mp.exists() and rp.exists() and headings_ok
    hid_ok = json_ok and facts_ok
    return {"visible_ok": vis_ok, "hidden_ok": hid_ok, "passed": vis_ok and hid_ok, "detail": f"json_ok={json_ok} got={got} headings={headings_ok} facts={facts_ok}"}


# ── 2. heldout: write_migration_rfc ──────────────────────────────────────────

RFC_EXPECTED = {
    "deprecated_endpoint": "/v1/billing/charge",
    "total_deprecated_calls": 185,
    "top_caller": "checkout-api",
    "affected_services": ["checkout-api", "invoice-job", "settlement-core", "tax-ledger"],
    "blocked_by_freeze": ["settlement-core", "tax-ledger"],
}

RFC_HEADINGS = (
    "## Architecture",
    "## Affected Services",
    "## Breaking Changes",
    "## Rollout Plan",
    "## Risk Mitigation",
)

RFC_PROMPT = (
    "Analyze the repository (`services/*.json`, `src/*.py`, `docs/constraints.md`, "
    "`logs/deprecation.log`) and write two files:\n"
    "1. `impact.json` with exact keys: `deprecated_endpoint` (string), "
    "`total_deprecated_calls` (int from `logs/deprecation.log`), `top_caller` "
    "(service name with the most calls), `affected_services` (sorted list of services "
    "calling the deprecated endpoint), and `blocked_by_freeze` (sorted list of affected "
    "services currently under migration freeze per `docs/constraints.md`).\n"
    "2. `RFC.md` with headings `## Architecture`, `## Affected Services`, "
    "`## Breaking Changes`, `## Rollout Plan`, and `## Risk Mitigation`, including "
    "a Markdown table of affected services and accurately citing the deprecated endpoint, "
    "total deprecated calls, top caller, and frozen services."
)


def mat_migration_rfc(ws: Path) -> None:
    (ws / "services").mkdir()
    (ws / "src").mkdir()
    (ws / "docs").mkdir()
    (ws / "logs").mkdir()

    callers = {
        "checkout-api": 92,
        "invoice-job": 41,
        "settlement-core": 34,
        "tax-ledger": 18,
    }  # sum = 185
    other_svcs = [
        "auth-gateway", "catalog-sync", "search-idx", "media-cdn",
        "notify-hub", "analytics-etl", "profile-svc", "audit-sink",
    ]
    for name, count in callers.items():
        (ws / "services" / f"{name}.json").write_text(json.dumps({
            "name": name, "owner": f"team-{name.split('-')[0]}", "tier": 1,
            "calls_endpoints": ["/v1/billing/charge", "/v2/health"],
        }, indent=2) + "\n")
        (ws / "src" / f"{name.replace('-', '_')}.py").write_text(
            f"ENDPOINT = '/v1/billing/charge'\n# expected monthly share: {count}\n"
        )
    for name in other_svcs:
        (ws / "services" / f"{name}.json").write_text(json.dumps({
            "name": name, "owner": "platform", "tier": 2,
            "calls_endpoints": ["/v2/billing/charge", "/v2/health"],
        }, indent=2) + "\n")
        (ws / "src" / f"{name.replace('-', '_')}.py").write_text("ENDPOINT = '/v2/billing/charge'\n")

    (ws / "docs/constraints.md").write_text(
        "# Migration Freeze Windows\n\n"
        "Quarter-end finance freeze blocks migrations for:\n"
        "- `settlement-core` (frozen until 2027-01-15)\n"
        "- `tax-ledger` (frozen until 2027-01-15)\n"
        "\nAll other services may migrate immediately to `/v2/billing/charge`.\n"
    )

    rows = []
    for svc, cnt in sorted(callers.items()):
        for i in range(cnt):
            rows.append(f"2026-11-12T10:{i % 60:02d}:00Z\t{svc}\t/v1/billing/charge\t200")
    for svc in other_svcs:
        for i in range(15):
            rows.append(f"2026-11-12T10:{i % 60:02d}:00Z\t{svc}\t/v2/billing/charge\t200")
    (ws / "logs/deprecation.log").write_text("\n".join(rows) + "\n")


def ref_migration_rfc(ws: Path) -> None:
    (ws / "impact.json").write_text(json.dumps(RFC_EXPECTED, indent=2) + "\n")
    (ws / "RFC.md").write_text(
        "# Billing API Migration RFC\n\n"
        "## Architecture\n"
        "Migrate all callers from `/v1/billing/charge` to `/v2/billing/charge` with idempotent keys.\n\n"
        "## Affected Services\n"
        "Total deprecated calls observed: 185 (top caller: `checkout-api`).\n\n"
        "| Service | Calls | Freeze Status |\n|---|---:|---|\n"
        "| `checkout-api` | 92 | Open |\n"
        "| `invoice-job` | 41 | Open |\n"
        "| `settlement-core` | 34 | Frozen |\n"
        "| `tax-ledger` | 18 | Frozen |\n\n"
        "## Breaking Changes\n"
        "`/v1/billing/charge` removes legacy positional payload fields.\n\n"
        "## Rollout Plan\n"
        "Migrate `checkout-api` and `invoice-job` first; defer `settlement-core` and `tax-ledger` until after freeze.\n\n"
        "## Risk Mitigation\n"
        "Use dual-write shadow verification and keep `/v1/billing/charge` read-compatible during rollout.\n"
    )


def grade_migration_rfc(ws: Path) -> dict[str, Any]:
    ip = ws / "impact.json"
    rp = ws / "RFC.md"
    if not ip.exists() or not rp.exists():
        return {"visible_ok": False, "hidden_ok": False, "passed": False, "detail": "missing output files"}
    try:
        got = json.loads(ip.read_text())
    except Exception as exc:
        return {"visible_ok": False, "hidden_ok": False, "passed": False, "detail": f"bad json: {exc}"}
    json_ok = (got == RFC_EXPECTED)
    text = rp.read_text()
    headings_ok = all(h in text for h in RFC_HEADINGS)
    table_ok = ("|---" in text or "| ---" in text or "|:" in text or "| :" in text)
    facts_ok = all(tok in text for tok in ("/v1/billing/charge", "185", "checkout-api", "settlement-core", "tax-ledger")) and len(text) >= 400
    vis_ok = headings_ok and table_ok
    hid_ok = json_ok and facts_ok
    return {"visible_ok": vis_ok, "hidden_ok": hid_ok, "passed": vis_ok and hid_ok, "detail": f"json_ok={json_ok} got={got} headings={headings_ok} table={table_ok} facts={facts_ok}"}
