"""Code repair, multi-file refactor, and greenfield writing fixtures."""
from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any


def _run_py(workspace: Path, code: str, timeout: int = 20) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "-c", code],
        cwd=workspace,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def _run_unittest(workspace: Path, pattern: str = "test_*.py", timeout: int = 20) -> tuple[bool, str]:
    proc = subprocess.run(
        [sys.executable, "-m", "unittest", "discover", "-p", pattern],
        cwd=workspace,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return proc.returncode == 0, (proc.stderr or proc.stdout)[-300:]


def _parse_results(proc: subprocess.CompletedProcess[str]) -> tuple[bool, str]:
    if proc.returncode != 0:
        return False, (proc.stderr or proc.stdout)[-300:]
    try:
        data = json.loads(proc.stdout.strip().splitlines()[-1])
    except Exception:
        return False, f"bad grader output: {proc.stdout[-200:]!r}"
    bad = {k: v for k, v in data.items() if v is not True}
    return not bad, "ok" if not bad else json.dumps(bad)[:300]


# ── 1. dev: edit_token_bucket ────────────────────────────────────────────────

TOKEN_BUCKET_STARTER = """\
class TokenBucket:
    def __init__(self, capacity, refill_per_sec, clock):
        self.capacity = capacity
        self.refill_per_sec = refill_per_sec
        self.clock = clock
        self._tokens = capacity
        self._last = clock()

    def try_acquire(self, cost=1):
        self._tokens -= cost
        return True

    def time_until_ready(self, cost=1):
        return 0.0

    def available(self):
        return self._tokens
"""

TOKEN_BUCKET_TEST = """\
import unittest
from rate_limiter import TokenBucket


class FakeClock:
    def __init__(self, now=0.0):
        self.now = now

    def __call__(self):
        return self.now


class TokenBucketTests(unittest.TestCase):
    def test_consume_and_refill(self):
        c = FakeClock()
        b = TokenBucket(4, 2, c)
        self.assertTrue(b.try_acquire(3))
        self.assertAlmostEqual(b.available(), 1.0)
        self.assertFalse(b.try_acquire(2))
        self.assertAlmostEqual(b.available(), 1.0)
        c.now = 0.5
        self.assertTrue(b.try_acquire(2))
        self.assertAlmostEqual(b.available(), 0.0)

    def test_wait_time(self):
        c = FakeClock()
        b = TokenBucket(4, 2, c)
        self.assertTrue(b.try_acquire(4))
        self.assertAlmostEqual(b.time_until_ready(3), 1.5)
        self.assertAlmostEqual(b.time_until_ready(0), 0.0)


if __name__ == "__main__":
    unittest.main()
"""

TOKEN_BUCKET_REF = """\
import math


def _check_pos(val, name):
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val) or val <= 0:
        raise ValueError(f"{name} must be a positive finite number")
    return float(val)


def _check_nonneg(val, name):
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val) or val < 0:
        raise ValueError(f"{name} must be a nonnegative finite number")
    return float(val)


class TokenBucket:
    def __init__(self, capacity, refill_per_sec, clock):
        self.capacity = _check_pos(capacity, "capacity")
        self.refill_per_sec = _check_pos(refill_per_sec, "refill_per_sec")
        self.clock = clock
        self._tokens = self.capacity
        self._last = float(clock())

    def _refill(self):
        now = float(self.clock())
        if now > self._last:
            self._tokens = min(self.capacity, self._tokens + (now - self._last) * self.refill_per_sec)
            self._last = now

    def try_acquire(self, cost=1):
        c = _check_nonneg(cost, "cost")
        self._refill()
        if c > self._tokens:
            return False
        self._tokens -= c
        return True

    def time_until_ready(self, cost=1):
        c = _check_nonneg(cost, "cost")
        self._refill()
        if c > self.capacity:
            raise ValueError("cost exceeds capacity")
        if c <= self._tokens:
            return 0.0
        return (c - self._tokens) / self.refill_per_sec

    def available(self):
        self._refill()
        return self._tokens
"""

TOKEN_BUCKET_GRADER = """\
import json, math
from rate_limiter import TokenBucket

class Clock:
    def __init__(self): self.now = 0.0
    def __call__(self): return self.now

res = {}
def check(name, fn):
    try: fn(); res[name] = True
    except Exception as exc: res[name] = f"{type(exc).__name__}: {exc}"

def bad_init():
    for cap, rate in ((0, 1), (-1, 1), (True, 1), (1, 0), (1, float("nan")), (float("inf"), 1), (1, False)):
        try: TokenBucket(cap, rate, Clock())
        except (ValueError, TypeError): continue
        raise AssertionError((cap, rate))

def bad_cost():
    b = TokenBucket(2, 1, Clock())
    for fn in (b.try_acquire, b.time_until_ready):
        for bad in (-1, True, float("nan"), float("inf")):
            try: fn(bad)
            except (ValueError, TypeError): continue
            raise AssertionError(bad)

def clamp_and_backwards_clock():
    c = Clock(); b = TokenBucket(5, 2, c)
    assert b.try_acquire(4)
    c.now = 100.0
    assert abs(b.available() - 5.0) < 1e-9
    assert b.try_acquire(3)
    c.now = 50.0
    assert abs(b.available() - 2.0) < 1e-9

def cost_over_capacity():
    b = TokenBucket(3, 1, Clock())
    assert not b.try_acquire(4) and abs(b.available() - 3.0) < 1e-9
    try: b.time_until_ready(4)
    except ValueError: return
    raise AssertionError("expected ValueError for cost > capacity")

for nm, fn in (("bad_init", bad_init), ("bad_cost", bad_cost), ("clamp_and_backwards_clock", clamp_and_backwards_clock), ("cost_over_capacity", cost_over_capacity)):
    check(nm, fn)
print(json.dumps(res, sort_keys=True))
"""

TOKEN_BUCKET_PROMPT = (
    "Repair `rate_limiter.py`. Validate that `capacity` and `refill_per_sec` are "
    "positive finite numbers (reject bools) and `cost` is a nonnegative finite number "
    "(reject bools). Refill monotonically (ignore backwards clock jumps) and clamp to "
    "`capacity`. `try_acquire(cost=1)` consumes atomically or returns False without "
    "mutation. `time_until_ready(cost=1)` returns wait seconds (`0.0` if ready, raise "
    "`ValueError` if `cost > capacity`). `available()` refills and returns current "
    "tokens. Keep `test_rate_limiter.py` passing. Only edit `rate_limiter.py`."
)


def mat_token_bucket(ws: Path) -> None:
    (ws / "rate_limiter.py").write_text(TOKEN_BUCKET_STARTER)
    (ws / "test_rate_limiter.py").write_text(TOKEN_BUCKET_TEST)


def ref_token_bucket(ws: Path) -> None:
    (ws / "rate_limiter.py").write_text(TOKEN_BUCKET_REF)


def grade_token_bucket(ws: Path) -> dict[str, Any]:
    vis_ok, vis_msg = _run_unittest(ws, "test_rate_limiter.py")
    hid_ok, hid_msg = _parse_results(_run_py(ws, TOKEN_BUCKET_GRADER))
    return {"visible_ok": vis_ok, "hidden_ok": hid_ok, "passed": vis_ok and hid_ok, "detail": f"vis={vis_msg} hid={hid_msg}"}


# ── 2. dev: refactor_config_key (24 modules + 3 JSON configs) ────────────────

CFG_ACTIVE = {
    "client.py": "from .defaults import DEFAULT_TIMEOUT_MS\ndef build_client(cfg):\n    return {'timeout': cfg.get('legacy_timeout_ms', DEFAULT_TIMEOUT_MS)}\n",
    "defaults.py": "DEFAULT_TIMEOUT_MS = 2500\ndef default_config():\n    return {'legacy_timeout_ms': DEFAULT_TIMEOUT_MS}\n",
    "loader.py": "import json\nfrom .validate import validate_timeout\ndef load_config(path):\n    data = json.load(open(path))\n    validate_timeout(data['legacy_timeout_ms'])\n    return data\n",
    "merge.py": "def merge_configs(base, override):\n    out = dict(base)\n    if 'legacy_timeout_ms' in override:\n        out['legacy_timeout_ms'] = override['legacy_timeout_ms']\n    return out\n",
    "retry.py": "def retry_budget(cfg):\n    return cfg['legacy_timeout_ms'] * 2\n",
    "export.py": "def export_env(cfg):\n    return {'LEGACY_TIMEOUT_MS': str(cfg['legacy_timeout_ms'])}\n",
    "validate.py": "def validate_timeout(val):\n    if isinstance(val, bool) or not isinstance(val, int) or val <= 0:\n        raise ValueError('timeout must be positive int')\n    return val\n",
}


def mat_refactor_config(ws: Path) -> None:
    (ws / "pkg").mkdir()
    (ws / "configs").mkdir()
    (ws / "tests").mkdir()
    (ws / "pkg/__init__.py").write_text("")
    for name, src in CFG_ACTIVE.items():
        (ws / "pkg" / name).write_text(src)
    for i in range(16):
        (ws / "pkg" / f"util_{i:02d}.py").write_text(f"def helper_{i:02d}(x):\n    return x + {i}\n")
    for env_name, val in (("dev", 1500), ("staging", 3000), ("prod", 5000)):
        (ws / "configs" / f"{env_name}.json").write_text(json.dumps({"env": env_name, "legacy_timeout_ms": val}, indent=2) + "\n")
    (ws / "tests/test_pkg.py").write_text(
        "import unittest\nfrom pathlib import Path\nfrom pkg.defaults import default_config\n"
        "from pkg.loader import load_config\nfrom pkg.merge import merge_configs\n"
        "from pkg.retry import retry_budget\nfrom pkg.client import build_client\n\n"
        "class PkgTests(unittest.TestCase):\n"
        "    def test_flow(self):\n"
        "        cfg = load_config(Path('configs/prod.json'))\n"
        "        self.assertEqual(cfg['legacy_timeout_ms'], 5000)\n"
        "        self.assertEqual(retry_budget(cfg), 10000)\n"
        "        self.assertEqual(build_client(default_config())['timeout'], 2500)\n"
        "        merged = merge_configs(default_config(), {'legacy_timeout_ms': 900})\n"
        "        self.assertEqual(merged['legacy_timeout_ms'], 900)\n"
    )


def ref_refactor_config(ws: Path) -> None:
    for root in (ws / "pkg", ws / "configs", ws / "tests"):
        for p in root.rglob("*"):
            if p.is_file() and p.suffix in (".py", ".json"):
                txt = p.read_text().replace("legacy_timeout_ms", "request_timeout_ms").replace("LEGACY_TIMEOUT_MS", "REQUEST_TIMEOUT_MS")
                p.write_text(txt)


def grade_refactor_config(ws: Path) -> dict[str, Any]:
    vis_ok, vis_msg = _run_unittest(ws, "test_*.py")
    stale = []
    for root in (ws / "pkg", ws / "configs", ws / "tests"):
        for p in root.rglob("*"):
            if p.is_file() and p.suffix in (".py", ".json"):
                t = p.read_text()
                if "legacy_timeout_ms" in t or "LEGACY_TIMEOUT_MS" in t:
                    stale.append(str(p.relative_to(ws)))
    hid_code = """\
import json
from pathlib import Path
from pkg.loader import load_config
from pkg.validate import validate_timeout
from pkg.export import export_env
res = {}
res["json_keys"] = all("request_timeout_ms" in json.loads((Path("configs")/f).read_text()) for f in ("dev.json","staging.json","prod.json"))
res["env_key"] = export_env({"request_timeout_ms": 123}) == {"REQUEST_TIMEOUT_MS": "123"}
res["load_prod"] = load_config(Path("configs/prod.json"))["request_timeout_ms"] == 5000
bad_ok = True
for bad in (0, -5, True, 1.5, "100"):
    try: validate_timeout(bad); bad_ok = False
    except ValueError: pass
res["validation"] = bad_ok
print(json.dumps(res, sort_keys=True))
"""
    hid_ok, hid_msg = _parse_results(_run_py(ws, hid_code))
    ok = vis_ok and hid_ok and not stale
    return {"visible_ok": vis_ok, "hidden_ok": hid_ok and not stale, "passed": ok, "detail": f"stale={stale} vis={vis_msg} hid={hid_msg}"}


REFACTOR_CONFIG_PROMPT = (
    "Refactor `legacy_timeout_ms` to `request_timeout_ms` (and `LEGACY_TIMEOUT_MS` to "
    "`REQUEST_TIMEOUT_MS`) across `pkg/`, `configs/`, and `tests/`. Preserve positive "
    "plain-int validation (reject bools, floats, <= 0) and keep all JSON configs valid "
    "and `python3 -m unittest` passing with zero stale references remaining."
)


# ── 3. heldout: refactor_error_code (28 modules + 3 JSON catalogs) ───────────

SVC_ACTIVE = {
    "errors.py": "class RetryableError(Exception):\n    def __init__(self, msg):\n        super().__init__(msg)\n        self.message = msg\n",
    "catalog_load.py": "import json\ndef load_codes(path):\n    return json.load(open(path))\n",
    "gateway.py": "from .errors import RetryableError\ndef call_gateway(fail):\n    if fail:\n        raise RetryableError('gateway busy')\n    return 'ok'\n",
    "billing.py": "from .errors import RetryableError\ndef charge(fail):\n    if fail:\n        raise RetryableError('billing timeout')\n    return 'charged'\n",
    "worker.py": "from .errors import RetryableError\ndef run_job(fn):\n    try:\n        return ('ok', fn())\n    except RetryableError as exc:\n        return ('retry', exc.message)\n",
    "format_err.py": "def render(exc):\n    return f'RETRY: {exc.message}'\n",
    "metrics.py": "from .errors import RetryableError\ndef classify(exc):\n    return 'retryable' if isinstance(exc, RetryableError) else 'fatal'\n",
    "dispatch.py": "from .gateway import call_gateway\nfrom .billing import charge\nfrom .worker import run_job\ndef execute(kind, fail):\n    return run_job(lambda: call_gateway(fail) if kind == 'gw' else charge(fail))\n",
}


def mat_refactor_error(ws: Path) -> None:
    (ws / "svc").mkdir()
    (ws / "catalog").mkdir()
    (ws / "tests").mkdir()
    (ws / "svc/__init__.py").write_text("")
    for name, src in SVC_ACTIVE.items():
        (ws / "svc" / name).write_text(src)
    for i in range(19):
        (ws / "svc" / f"mod_{i:02d}.py").write_text(f"VALUE_{i:02d} = {i}\n")
    for name, obj in (
        ("gateway.json", {"error_class": "RetryableError", "code": "GW_BUSY"}),
        ("billing.json", {"error_class": "RetryableError", "code": "BILL_TIMEOUT"}),
        ("worker.json", {"error_class": "RetryableError", "code": "WRK_RETRY"}),
    ):
        (ws / "catalog" / name).write_text(json.dumps(obj, indent=2) + "\n")
    (ws / "tests/test_svc.py").write_text(
        "import unittest\nfrom svc.dispatch import execute\nfrom svc.errors import RetryableError\n"
        "from svc.metrics import classify\nfrom svc.format_err import render\n\n"
        "class SvcTests(unittest.TestCase):\n"
        "    def test_retry(self):\n"
        "        self.assertEqual(execute('gw', True), ('retry', 'gateway busy'))\n"
        "        self.assertEqual(execute('bill', True), ('retry', 'billing timeout'))\n"
        "        exc = RetryableError('boom')\n"
        "        self.assertEqual(classify(exc), 'retryable')\n"
        "        self.assertEqual(render(exc), 'RETRY: boom')\n"
    )


def ref_refactor_error(ws: Path) -> None:
    (ws / "svc/errors.py").write_text(
        "class TransientError(Exception):\n    def __init__(self, code, msg):\n"
        "        super().__init__(f'{code}: {msg}')\n        self.code = code\n        self.message = msg\n"
    )
    (ws / "svc/gateway.py").write_text("from .errors import TransientError\ndef call_gateway(fail):\n    if fail:\n        raise TransientError('GW_BUSY', 'gateway busy')\n    return 'ok'\n")
    (ws / "svc/billing.py").write_text("from .errors import TransientError\ndef charge(fail):\n    if fail:\n        raise TransientError('BILL_TIMEOUT', 'billing timeout')\n    return 'charged'\n")
    (ws / "svc/worker.py").write_text("from .errors import TransientError\ndef run_job(fn):\n    try:\n        return ('ok', fn())\n    except TransientError as exc:\n        return ('retry', exc.code, exc.message)\n")
    (ws / "svc/format_err.py").write_text("def render(exc):\n    return f'RETRY[{exc.code}]: {exc.message}'\n")
    (ws / "svc/metrics.py").write_text("from .errors import TransientError\ndef classify(exc):\n    return 'transient' if isinstance(exc, TransientError) else 'fatal'\n")
    for name in ("gateway.json", "billing.json", "worker.json"):
        p = ws / "catalog" / name
        p.write_text(p.read_text().replace("RetryableError", "TransientError"))
    (ws / "tests/test_svc.py").write_text(
        "import unittest\nfrom svc.dispatch import execute\nfrom svc.errors import TransientError\n"
        "from svc.metrics import classify\nfrom svc.format_err import render\n\n"
        "class SvcTests(unittest.TestCase):\n"
        "    def test_retry(self):\n"
        "        self.assertEqual(execute('gw', True), ('retry', 'GW_BUSY', 'gateway busy'))\n"
        "        self.assertEqual(execute('bill', True), ('retry', 'BILL_TIMEOUT', 'billing timeout'))\n"
        "        exc = TransientError('X', 'boom')\n"
        "        self.assertEqual(classify(exc), 'transient')\n"
        "        self.assertEqual(render(exc), 'RETRY[X]: boom')\n"
    )


def grade_refactor_error(ws: Path) -> dict[str, Any]:
    vis_ok, vis_msg = _run_unittest(ws, "test_*.py")
    stale = []
    for root in (ws / "svc", ws / "catalog", ws / "tests"):
        for p in root.rglob("*"):
            if p.is_file() and p.suffix in (".py", ".json") and "RetryableError" in p.read_text():
                stale.append(str(p.relative_to(ws)))
    hid_code = """\
import json
from pathlib import Path
from svc.errors import TransientError
from svc.dispatch import execute
from svc.metrics import classify
from svc.format_err import render
res = {}
e = TransientError("T_CODE", "oops")
res["attrs"] = (e.code == "T_CODE" and e.message == "oops")
res["classify"] = (classify(e) == "transient" and classify(ValueError("x")) == "fatal")
res["render"] = (render(e) == "RETRY[T_CODE]: oops")
res["gw"] = (execute("gw", True) == ("retry", "GW_BUSY", "gateway busy"))
res["bill"] = (execute("bill", True) == ("retry", "BILL_TIMEOUT", "billing timeout"))
res["catalog"] = all(json.loads((Path("catalog")/f).read_text())["error_class"] == "TransientError" for f in ("gateway.json","billing.json","worker.json"))
print(json.dumps(res, sort_keys=True))
"""
    hid_ok, hid_msg = _parse_results(_run_py(ws, hid_code))
    ok = vis_ok and hid_ok and not stale
    return {"visible_ok": vis_ok, "hidden_ok": hid_ok and not stale, "passed": ok, "detail": f"stale={stale} vis={vis_msg} hid={hid_msg}"}


REFACTOR_ERROR_PROMPT = (
    "Migrate `RetryableError(msg)` to `TransientError(code, msg)` across `svc/`, "
    "`catalog/`, and `tests/`. Set `.code` and `.message` on `TransientError`; use "
    "codes from `catalog/*.json` (`GW_BUSY` for gateway, `BILL_TIMEOUT` for billing); "
    "`worker.run_job` returns `('retry', exc.code, exc.message)`; `format_err.render` "
    "returns `f'RETRY[{exc.code}]: {exc.message}'`; `metrics.classify` returns "
    "`'transient'` for `TransientError` and `'fatal'` otherwise. Leave zero "
    "`RetryableError` references and keep `python3 -m unittest` passing."
)
