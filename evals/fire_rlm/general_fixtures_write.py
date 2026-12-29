"""Greenfield CLI/library writing fixtures (SPEC.md -> code + tests)."""
from __future__ import annotations

from pathlib import Path
from typing import Any

from general_fixtures_code import _parse_results, _run_py, _run_unittest


# ── 4. dev: write_cli_diff_tool (greenfield) ─────────────────────────────────

DIFF_SPEC = """\
# JSONL Diff Tool Specification

Create two files:
1. `jsonl_diff.py` implementing:
   - `diff_jsonl(old_path, new_path, key) -> dict` returning
     `{"added": [...], "removed": [...], "changed": [...]}` where each list holds
     sorted unique stringified keys (`str(record[key])`). Compare records by JSON
     value equality (including nested dicts/lists). Raise `ValueError` on malformed
     JSON lines, non-object JSON lines, or missing/duplicate `key`. Ignore blank lines.
   - CLI: `python3 jsonl_diff.py <old.jsonl> <new.jsonl> --key <field>` prints the
     JSON result to stdout (exit 0) or prints an error to stderr and exits 2 on invalid input.
2. `test_jsonl_diff.py` using `unittest` covering added/removed/changed, nested
   equality, malformed JSON, missing key, and CLI execution.
"""

DIFF_REF = """\
import argparse
import json
import sys
from pathlib import Path


def _load(path, key):
    items = {}
    for idx, raw in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError as exc:
            raise ValueError(f"{path}:{idx}: invalid JSON: {exc}") from exc
        if not isinstance(obj, dict):
            raise ValueError(f"{path}:{idx}: expected JSON object")
        if key not in obj:
            raise ValueError(f"{path}:{idx}: missing key {key!r}")
        k = str(obj[key])
        if k in items:
            raise ValueError(f"{path}:{idx}: duplicate key {k!r}")
        items[k] = obj
    return items


def diff_jsonl(old_path, new_path, key):
    old = _load(old_path, key)
    new = _load(new_path, key)
    added = sorted(k for k in new if k not in old)
    removed = sorted(k for k in old if k not in new)
    changed = sorted(k for k in old if k in new and old[k] != new[k])
    return {"added": added, "removed": removed, "changed": changed}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("old_path")
    p.add_argument("new_path")
    p.add_argument("--key", required=True)
    args = p.parse_args()
    try:
        out = diff_jsonl(args.old_path, args.new_path, args.key)
    except (ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        return 2
    print(json.dumps(out, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
"""

DIFF_TEST_REF = """\
import json, subprocess, sys, tempfile, unittest
from pathlib import Path
from jsonl_diff import diff_jsonl

class DiffTests(unittest.TestCase):
    def test_diff_and_cli(self):
        with tempfile.TemporaryDirectory() as td:
            a, b = Path(td)/"a.jsonl", Path(td)/"b.jsonl"
            a.write_text('{"id":1,"meta":{"x":1}}\\n{"id":2,"v":"old"}\\n\\n')
            b.write_text('{"id":1,"meta":{"x":1}}\\n{"id":2,"v":"new"}\\n{"id":3}\\n')
            self.assertEqual(diff_jsonl(a, b, "id"), {"added":["3"],"removed":[],"changed":["2"]})
            r = subprocess.run([sys.executable, "jsonl_diff.py", str(a), str(b), "--key", "id"], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0)
            self.assertEqual(json.loads(r.stdout), {"added":["3"],"removed":[],"changed":["2"]})
"""

DIFF_GRADER = """\
import json, subprocess, sys, tempfile
from pathlib import Path
from jsonl_diff import diff_jsonl

res = {}
with tempfile.TemporaryDirectory() as td:
    t = Path(td)
    a, b = t/"a.jsonl", t/"b.jsonl"
    a.write_text('{"id":"1","n":{"a":1,"b":2}}\\n{"id":"2","x":1}\\n{"id":"3","x":1}\\n\\n')
    b.write_text('{"id":"1","n":{"b":2,"a":1}}\\n{"id":"2","x":2}\\n{"id":"4","x":9}\\n')
    res["api"] = (diff_jsonl(a, b, "id") == {"added":["4"],"removed":["3"],"changed":["2"]})
    p = subprocess.run([sys.executable, "jsonl_diff.py", str(a), str(b), "--key", "id"], capture_output=True, text=True)
    res["cli_ok"] = (p.returncode == 0 and json.loads(p.stdout) == {"added":["4"],"removed":["3"],"changed":["2"]})
    bad = t/"bad.jsonl"; bad.write_text("{oops}\\n")
    try: diff_jsonl(bad, b, "id"); res["bad_json"] = False
    except ValueError: res["bad_json"] = True
    pb = subprocess.run([sys.executable, "jsonl_diff.py", str(bad), str(b), "--key", "id"], capture_output=True, text=True)
    res["cli_bad"] = (pb.returncode == 2)
    miss = t/"miss.jsonl"; miss.write_text('{"other":1}\\n')
    try: diff_jsonl(miss, b, "id"); res["missing_key"] = False
    except ValueError: res["missing_key"] = True
    dup = t/"dup.jsonl"; dup.write_text('{"id":"1"}\\n{"id":"1"}\\n')
    try: diff_jsonl(dup, b, "id"); res["dup_key"] = False
    except ValueError: res["dup_key"] = True
print(json.dumps(res, sort_keys=True))
"""


def mat_cli_diff(ws: Path) -> None:
    (ws / "SPEC.md").write_text(DIFF_SPEC)


def ref_cli_diff(ws: Path) -> None:
    (ws / "jsonl_diff.py").write_text(DIFF_REF)
    (ws / "test_jsonl_diff.py").write_text(DIFF_TEST_REF)


def grade_cli_diff(ws: Path) -> dict[str, Any]:
    vis_ok = (ws / "jsonl_diff.py").exists() and (ws / "test_jsonl_diff.py").exists()
    ut_ok, ut_msg = _run_unittest(ws, "test_jsonl_diff.py") if vis_ok else (False, "missing files")
    hid_ok, hid_msg = _parse_results(_run_py(ws, DIFF_GRADER)) if (ws / "jsonl_diff.py").exists() else (False, "missing jsonl_diff.py")
    return {"visible_ok": vis_ok and ut_ok, "hidden_ok": hid_ok, "passed": vis_ok and ut_ok and hid_ok, "detail": f"ut={ut_msg} hid={hid_msg}"}


# ── 5. heldout: write_markdown_toc (greenfield) ──────────────────────────────

TOC_SPEC = """\
# Markdown TOC Generator Specification

Create two files:
1. `md_toc.py` implementing:
   - `generate_toc(text: str) -> str` returning a nested Markdown bullet list
     (`  ` indentation per heading level starting at the minimum level present)
     for ATX headings `#` through `######`. Ignore headings inside fenced code
     blocks (```` ``` ```` or `~~~`). Build GitHub-style slug anchors (lowercase,
     strip punctuation except `-`/`_` and spaces, spaces to `-`, collapse repeated
     `-`, strip leading/trailing `-`) with `-1`, `-2` suffixes for duplicate slugs.
     Return `""` when there are no headings.
   - `inject_toc(text: str) -> str` replacing everything between `<!-- TOC -->`
     and `<!-- /TOC -->` markers with the generated TOC (each marker on its own line).
     Raise `ValueError` if either marker is missing or out of order.
   - CLI: `python3 md_toc.py <file.md> [--inject]` prints the TOC (or updates the
     file in place when `--inject` is passed). Exit 2 on error.
2. `test_md_toc.py` using `unittest` covering nesting, fenced blocks, duplicate
   slugs, marker injection, and CLI execution.
"""

TOC_REF = """\
import argparse
import re
import sys
from pathlib import Path


def _slug(title):
    s = title.strip().lower()
    s = re.sub(r"[^a-z0-9\\s_-]", "", s)
    s = re.sub(r"\\s+", "-", s)
    s = re.sub(r"-+", "-", s).strip("-")
    return s


def _headings(text):
    items = []
    fence = None
    for line in text.splitlines():
        st = line.lstrip()
        if st.startswith("```") or st.startswith("~~~"):
            tok = st[:3]
            if fence is None:
                fence = tok
            elif fence == tok:
                fence = None
            continue
        if fence is not None:
            continue
        m = re.match(r"^(#{1,6})\\s+(.+?)\\s*#*\\s*$", line)
        if m:
            items.append((len(m.group(1)), m.group(2).strip()))
    return items


def generate_toc(text):
    items = _headings(text)
    if not items:
        return ""
    min_lvl = min(lvl for lvl, _ in items)
    seen = {}
    lines = []
    for lvl, title in items:
        base = _slug(title)
        n = seen.get(base, 0)
        seen[base] = n + 1
        slug = base if n == 0 else f"{base}-{n}"
        indent = "  " * (lvl - min_lvl)
        lines.append(f"{indent}- [{title}](#{slug})")
    return "\\n".join(lines)


def inject_toc(text):
    start_tag, end_tag = "<!-- TOC -->", "<!-- /TOC -->"
    i = text.find(start_tag)
    j = text.find(end_tag)
    if i < 0 or j < 0 or j < i:
        raise ValueError("missing or out-of-order TOC markers")
    toc = generate_toc(text)
    before = text[: i + len(start_tag)]
    after = text[j:]
    return f"{before}\\n{toc}\\n{after}" if toc else f"{before}\\n{after}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("path")
    p.add_argument("--inject", action="store_true")
    args = p.parse_args()
    try:
        path = Path(args.path)
        text = path.read_text(encoding="utf-8")
        if args.inject:
            path.write_text(inject_toc(text), encoding="utf-8")
        else:
            toc = generate_toc(text)
            if toc:
                print(toc)
    except (ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
"""

TOC_TEST_REF = """\
import unittest
from md_toc import generate_toc, inject_toc

class TocTests(unittest.TestCase):
    def test_basic(self):
        doc = "<!-- TOC -->\\nold\\n<!-- /TOC -->\\n# Top\\n```\\n# Skip\\n```\\n## Sub\\n## Sub\\n"
        out = inject_toc(doc)
        self.assertIn("- [Top](#top)", out)
        self.assertIn("  - [Sub](#sub)", out)
        self.assertIn("  - [Sub](#sub-1)", out)
        self.assertNotIn("Skip", generate_toc(doc))
"""

TOC_GRADER = """\
import json, subprocess, sys, tempfile
from pathlib import Path
from md_toc import generate_toc, inject_toc

doc = "<!-- TOC -->\\nold\\n<!-- /TOC -->\\n# Intro\\n```md\\n# NotHeading\\n```\\n~~~\\n## AlsoSkip\\n~~~\\n## Setup\\n### macOS & Linux\\n## Setup\\n"
toc = generate_toc(doc)
res = {
    "no_fence": ("NotHeading" not in toc and "AlsoSkip" not in toc),
    "slug_punct": ("(#macos-linux)" in toc),
    "dup_slug": ("- [Setup](#setup)" in toc and "  - [Setup](#setup-1)" in toc),
    "indent": ("  - [Setup](#setup)" in toc and "    - [macOS & Linux](#macos-linux)" in toc),
    "empty": (generate_toc("plain text\\n") == ""),
}
upd = inject_toc(doc)
res["inject"] = ("<!-- TOC -->" in upd and "<!-- /TOC -->" in upd and "old" not in upd and "  - [Setup](#setup-1)" in upd)
try: inject_toc("# No markers"); res["missing_markers"] = False
except ValueError: res["missing_markers"] = True
with tempfile.TemporaryDirectory() as td:
    f = Path(td)/"README.md"; f.write_text(doc)
    r = subprocess.run([sys.executable, "md_toc.py", str(f), "--inject"], capture_output=True, text=True)
    res["cli_inject"] = (r.returncode == 0 and "- [Intro](#intro)" in f.read_text())
print(json.dumps(res, sort_keys=True))
"""


def mat_md_toc(ws: Path) -> None:
    (ws / "SPEC.md").write_text(TOC_SPEC)


def ref_md_toc(ws: Path) -> None:
    (ws / "md_toc.py").write_text(TOC_REF)
    (ws / "test_md_toc.py").write_text(TOC_TEST_REF)


def grade_md_toc(ws: Path) -> dict[str, Any]:
    vis_ok = (ws / "md_toc.py").exists() and (ws / "test_md_toc.py").exists()
    ut_ok, ut_msg = _run_unittest(ws, "test_md_toc.py") if vis_ok else (False, "missing files")
    hid_ok, hid_msg = _parse_results(_run_py(ws, TOC_GRADER)) if (ws / "md_toc.py").exists() else (False, "missing md_toc.py")
    return {"visible_ok": vis_ok and ut_ok, "hidden_ok": hid_ok, "passed": vis_ok and ut_ok and hid_ok, "detail": f"ut={ut_msg} hid={hid_msg}"}
