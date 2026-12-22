#!/usr/bin/env python3
"""web_qa's browser start-up and one real render (ADR 0422). Offline.

The fake browsers pin when the sandbox may be given up. The real render runs
where Chrome or Chromium is installed; --require-browser makes that mandatory.
"""
import argparse
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("web_qa_driver", ROOT / "src" / "web_qa_driver.py")
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)

ROOT_REFUSAL = "Running as root without --no-sandbox is not supported. See https://crbug.com/638180."
NO_NAMESPACES = "[1:1:FATAL:zygote_host_impl_linux.cc(130)] No usable sandbox! If you want an immediate workaround, use --no-sandbox."
PAGE = """<!doctype html><html lang="en"><head><title>Render check</title>
<meta name="viewport" content="width=device-width"></head>
<body style="margin:0;background:#fff"><main><h1>Render check</h1>
<p style="color:#ccc">Too faint to read</p>
<button onclick="document.title='clicked'">Go</button></main></body></html>"""


def launches(tmp: Path, refusal: str, trace: int = 0):
    """Start a fake browser that never comes up; return each launch's argv and the error."""
    log = tmp / "launches.txt"
    log.write_text("")
    fake = tmp / "fake-chrome"
    fake.write_text(
        f"#!{sys.executable}\nimport sys\n"
        f"open({str(log)!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
        f"print('port in use' if '--no-sandbox' in sys.argv else {refusal!r}, file=sys.stderr)\n"
        f"for i in range({trace}): print(f'#{{i}} 0x55d0c0de', file=sys.stderr)\n"
        "sys.exit(1)\n"
    )
    fake.chmod(0o755)
    try:
        driver._launch_chrome(str(fake), str(tmp), time.monotonic() + 20)
    except driver.ChromeExited as exc:
        return log.read_text().splitlines(), str(exc)
    raise AssertionError("the fake browser cannot start")


def check_sandbox_policy(tmp: Path) -> None:
    for name, refusal, trace in (("root", ROOT_REFUSAL, 0), ("no namespaces", NO_NAMESPACES, 0), ("crash trace", NO_NAMESPACES, 12)):
        runs, error = launches(tmp, refusal, trace)
        assert len(runs) == 2, (name, runs)
        assert "--no-sandbox" not in runs[0].split(), f"{name}: the sandbox must be tried first"
        assert "--no-sandbox" in runs[1].split(), (name, runs[1])
        assert trace or "port in use" in error, f"{name}: the last failure is the one to report: {error}"
    runs, error = launches(tmp, "error while loading shared libraries: libnss3.so")
    assert len(runs) == 1 and "--no-sandbox" not in runs[0].split(), f"an unrelated exit must keep the sandbox: {runs}"
    assert "libnss3.so" in error, error


def check_render(tmp: Path) -> bool:
    if driver.find_chrome() is None:
        return False
    page = tmp / "page.html"
    page.write_text(PAGE)
    out = driver.run({
        "target_kind": "file", "target": str(page), "viewports": [[1440, 900], [390, 844]],
        "selectors": ["h1"], "click": ["button"], "wait_ms": 0, "timeout_ms": 45000, "full_page": True,
        "shot_dir": str(tmp), "audit_js": (ROOT / "src" / "web_qa_audit.js").read_text(),
    })
    assert out.get("ok"), out.get("error")
    assert [v["viewport"] for v in out["viewports"]] == ["1440x900", "390x844"], out
    for view in out["viewports"]:
        assert view["audit"]["title"] == "clicked", view["audit"].get("title")
        assert "Too faint to read" in str(view["audit"]), "the contrast check found nothing"
        assert view["screenshots"] and all(Path(s).stat().st_size > 1000 for s in view["screenshots"]), view
    if sys.platform.startswith("linux") and os.geteuid() == 0:
        assert out["sandboxed"] is False, "Chrome has no sandbox as root; the report must say so"
    print(f"rendered with {'its' if out['sandboxed'] else 'no'} sandbox")
    return True


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--require-browser", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="graff-web-qa-", ignore_cleanup_errors=True) as raw:
        tmp = Path(raw).resolve()
        if os.name != "nt":
            check_sandbox_policy(tmp)
        rendered = check_render(tmp)
    if not rendered:
        print("no Chrome or Chromium here: the render check did not run")
        return 1 if args.require_browser else 0
    print("web_qa browser checks: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
