#!/usr/bin/env python3
"""Tier-1 boot ratchet (ADR 0381): counts, never wall time.

Runs the built graff once per entry point in a throwaway HOME and cwd, with
`GRAFF_BOOT_DEBUG=1` and PATH shims that log every `security` and `git` it
spawns. No model call is made (no prompt is ever sent) and no network host is
contacted beyond whatever answers on the lmstudio loopback port.

Two checks:
  1. The boot marks printed are exactly the entry's critical list in
     src/test_fixtures/boot_plan.txt (the table the Lean model proves safe),
     in order, and graff never reports an out-of-plan-order mark.
  2. Per case, marks and spawns are at or below `boot_baseline` in
     scripts/eval/tier1-manifest.json. The baseline may only go down: a lower
     count prints a note asking to lower it; a higher count fails.

  scripts/check-boot-plan.py [--graff zig-out/bin/graff] [--print]
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "src/test_fixtures/boot_plan.txt"
MANIFEST = ROOT / "scripts/eval/tier1-manifest.json"
BOOT_LINE = re.compile(r"^\[boot \+\d+ms, phase \d+ms\] (.+)$")
INIT = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}}

# case: (entry in the plan, argv tail, credential in env, ACP session/new too)
CASES = {
    "version": ("version", ["--version"], False, None),
    "help": ("help", ["--help"], False, None),
    "repl": ("repl", ["--model", "lmstudio"], True, None),
    "json": ("json", ["--json", "--model", "lmstudio"], True, None),
    "acp": ("acp", ["acp", "--model", "lmstudio"], True, True),
    # No --model and no saved model: startup looks for every stored key.
    "acp_no_model": ("acp", ["acp"], True, True),
    "acp_pre_auth": ("acp_pre_auth", ["acp"], False, False),
}


def load_plan():
    marks, critical = {}, {}
    for line in FIXTURE.read_text(encoding="utf-8").splitlines():
        if line.startswith("phase "):
            name = line.split()[1]
            if " mark=" in line:
                marks[name] = line.split(" mark=", 1)[1]
        elif line.startswith("entry "):
            fields = dict(f.split("=", 1) for f in line.split()[2:])
            crit = fields["critical"]
            critical[line.split()[1]] = [] if crit == "-" else crit.split(",")
    return marks, critical


def stdin_for(acp_session, work):
    if acp_session is None:
        return b""
    lines = [INIT]
    if acp_session:
        lines.append({"jsonrpc": "2.0", "id": 2, "method": "session/new",
                      "params": {"cwd": str(work), "mcpServers": []}})
    return b"".join(json.dumps(m).encode() + b"\n" for m in lines)


def write_exe(path, text):
    path.write_text(text, encoding="utf-8")
    path.chmod(0o755)


def run_case(graff, root, name, argv, keyed, acp_session):
    home, work, shim = root / name / "home", root / name / "work", root / name / "shim"
    for d in (home, work, shim):
        d.mkdir(parents=True)
    log = root / name / "spawns.log"
    git = shutil.which("git") or "/usr/bin/git"
    # Never reach the real Keychain: answer "not found" like an empty one.
    write_exe(shim / "security", f'#!/bin/sh\nprintf "%s\\n" "security $*" >> "{log}"\nexit 44\n')
    write_exe(shim / "git", f'#!/bin/sh\nprintf "%s\\n" "git $*" >> "{log}"\nexec "{git}" "$@"\n')
    env = {"PATH": f"{shim}:/usr/bin:/bin", "HOME": str(home), "TMPDIR": os.environ.get("TMPDIR", "/tmp"),
           "GRAFF_BOOT_DEBUG": "1", "GRAFF_NO_TELEMETRY": "1", "GRAFF_NO_UPDATE_CHECK": "1",
           "GRAFF_AUTO_ISOLATE": "off", "GRAFF_FLEET": "off", "GRAFF_NO_SMOLIFY": "1",
           "GRAFF_LEARN_AUTO": "off", "NO_COLOR": "1"}
    if keyed:
        env["LMSTUDIO_API_KEY"] = "boot-plan-check"
    proc = subprocess.run([graff] + argv, input=stdin_for(acp_session, work), capture_output=True,
                          cwd=work, env=env, timeout=60)
    stderr = proc.stderr.decode(errors="replace")
    marks = [m.group(1) for m in map(BOOT_LINE.match, stderr.splitlines()) if m]
    spawned = log.read_text(encoding="utf-8", errors="replace").splitlines() if log.exists() else []
    return {
        "rc": proc.returncode,
        "marks": marks,
        "out_of_order": [l for l in stderr.splitlines() if "out of plan order" in l],
        "security": sum(1 for l in spawned if l.startswith("security ")),
        "git": sum(1 for l in spawned if l.startswith("git ")),
        "stderr_tail": stderr[-800:],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--graff", default=str(ROOT / "zig-out/bin/graff"))
    parser.add_argument("--print", action="store_true", help="print the measured counts as a baseline")
    args = parser.parse_args()
    graff = os.path.realpath(args.graff)
    if not os.access(graff, os.X_OK):
        print(f"check-boot-plan: no graff binary at {args.graff}", file=sys.stderr)
        return 2
    labels, critical = load_plan()
    baseline = json.loads(MANIFEST.read_text(encoding="utf-8")).get("boot_baseline", {})
    failures, notes, measured = [], [], {}
    root = Path(tempfile.mkdtemp(prefix="graff-boot-plan-")).resolve()
    try:
        for name, (entry, argv, keyed, acp_session) in CASES.items():
            got = run_case(graff, root, name, argv, keyed, acp_session)
            want = [labels[p] for p in critical[entry]]
            counts = {"marks": len(got["marks"]), "security": got["security"], "git": got["git"]}
            measured[name] = counts
            if got["marks"] != want:
                failures.append(f"{name}: boot marks {got['marks']} are not the plan's critical list {want}"
                                f" (rc={got['rc']})\n{got['stderr_tail']}")
            if got["out_of_order"]:
                failures.append(f"{name}: {got['out_of_order'][0]}")
            for metric, value in counts.items():
                floor = baseline.get(name, {}).get(metric)
                if floor is None:
                    failures.append(f"{name}: no boot_baseline.{name}.{metric} in the tier-1 manifest (measured {value})")
                elif value > floor:
                    failures.append(f"{name}: {metric} {value} > baseline {floor} (the baseline may only go down)")
                elif value < floor and (metric != "security" or sys.platform == "darwin"):
                    # The baseline is the macOS count; elsewhere graff has no Keychain to ask.
                    notes.append(f"{name}: {metric} {value} < baseline {floor}; lower boot_baseline to ratchet it")
    finally:
        shutil.rmtree(root, ignore_errors=True)
    for name, counts in measured.items():
        print(f"  {name:14s} marks={counts['marks']:2d} security={counts['security']:2d} git={counts['git']:2d}")
    if args.print:
        print(json.dumps(measured, indent=1))
    for note in notes:
        print(f"  note: {note}")
    for failure in failures:
        print(f"  FAIL {failure}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
