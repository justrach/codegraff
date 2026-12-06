#!/usr/bin/env python3
"""Capture what real test runners print, for the eval tally parser (ADR 0391).

src/eval_tally.zig reads a runner's own summary to decide whether an exit-0
eval ran its tests. A recogniser written from memory of a format is a guess,
so this script runs each runner that is installed on this machine over the
same small suite in four states and records exactly what it printed:

  red    five tests, one fails (and prints noise that looks like a summary)
  fixed  five tests, all pass
  skip   the failing test is skipped instead of repaired
  empty  no tests at all

The result is one bundle, src/testdata/runner_output.txt, which
src/eval_tally_fixture_test.zig replays. Each case header carries the truth
(how many tests really executed), so the test checks the parser against what
happened, not against what the parser says.

  python3 scripts/eval/capture-runner-output.py            rewrite the bundle
  python3 scripts/eval/capture-runner-output.py --out FILE  write elsewhere

A runner that is not installed is skipped and its existing cases are kept, so
the bundle only grows more complete from machine to machine. Paths and the
user name are scrubbed: the bundle is committed to a public repository.
"""
from __future__ import annotations

import argparse
import getpass
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
BUNDLE = ROOT / "src" / "testdata" / "runner_output.txt"
STATES = ("red", "fixed", "skip", "empty")
# What really executed in each state: (passed, failed).
TRUTH = {"red": (4, 1), "fixed": (5, 0), "skip": (4, 0), "empty": (0, 0)}
# node:test reports a test file that defines no tests as one passing test.
TRUTH_FOR = {("node", "empty"): (1, 0)}
NOISE = "batch finished: 40 passed, 2 failed"


def py_suite(state: str) -> dict[str, str]:
    if state == "empty":
        return {"test_suite.py": "# no tests here\n"}
    bug = {
        "red": f"    print({NOISE!r})\n    assert 3 == 4, '3 passed is not 4 passed'\n",
        "fixed": "    assert 4 == 4\n",
        "skip": "    pytest.skip('later')\n",
    }[state]
    return {"test_suite.py": (
        "import pytest\n\n"
        "def test_one():\n    assert True\n\n"
        "def test_two():\n    assert True\n\n"
        "@pytest.mark.parametrize('score', [1, 2])\n"
        "def test_param(score):\n    assert score\n\n"
        "def test_bug():\n" + bug)}


def unittest_suite(state: str) -> dict[str, str]:
    if state == "empty":
        return {"test_suite.py": "import unittest\n"}
    bug = {
        "red": f"        print({NOISE!r})\n        self.assertEqual(3, 4, '3 passed is not 4 passed')\n",
        "fixed": "        self.assertEqual(4, 4)\n",
        "skip": "        self.skipTest('later')\n",
    }[state]
    body = "".join(f"    def test_{n}(self):\n        self.assertTrue(True)\n\n" for n in ("one", "two", "three", "four"))
    return {"test_suite.py": "import unittest\n\nclass Suite(unittest.TestCase):\n" + body + "    def test_bug(self):\n" + bug}


def cargo_suite(state: str) -> dict[str, str]:
    files = {"Cargo.toml": '[package]\nname = "suite"\nversion = "0.1.0"\nedition = "2021"\n'}
    if state == "empty":
        files["src/lib.rs"] = "pub fn two() -> u32 { 2 }\n"
        return files
    bug = {
        "red": f'    #[test]\n    fn bug() {{ println!("{NOISE}"); assert_eq!(3, 4, "3 passed is not 4 passed"); }}\n',
        "fixed": "    #[test]\n    fn bug() { assert_eq!(4, 4); }\n",
        "skip": "    #[test]\n    #[ignore]\n    fn bug() { assert_eq!(3, 4); }\n",
    }[state]
    ok = "".join(f"    #[test]\n    fn {n}() {{ assert_eq!(super::two(), 2); }}\n" for n in ("one", "two", "three", "four"))
    files["src/lib.rs"] = "pub fn two() -> u32 { 2 }\n\n#[cfg(test)]\nmod tests {\n" + ok + bug + "}\n"
    return files


def go_suite(state: str) -> dict[str, str]:
    files = {"go.mod": "module example.com/suite\n\ngo 1.21\n", "suite.go": "package suite\n\nfunc Two() int { return 2 }\n"}
    if state == "empty":
        return files
    bug = {
        "red": f'func TestBug(t *testing.T) {{\n\tt.Log("{NOISE}")\n\tt.Fatal("3 passed is not 4 passed")\n}}\n',
        "fixed": "func TestBug(t *testing.T) {\n\tif Two() != 2 {\n\t\tt.Fatal()\n\t}\n}\n",
        "skip": 'func TestBug(t *testing.T) {\n\tt.Skip("later")\n}\n',
    }[state]
    ok = "".join(f"func Test{n}(t *testing.T) {{\n\tif Two() != 2 {{\n\t\tt.Fatal()\n\t}}\n}}\n\n" for n in ("One", "Two", "Three", "Four"))
    files["suite_test.go"] = 'package suite\n\nimport "testing"\n\n' + ok + bug
    return files


def node_suite(state: str) -> dict[str, str]:
    if state == "empty":
        return {"suite.test.js": "// no tests here\n"}
    bug = {
        "red": f"test('bug', () => {{ console.log({NOISE!r}); assert.strictEqual(3, 4, '3 passed is not 4 passed'); }});\n",
        "fixed": "test('bug', () => { assert.strictEqual(4, 4); });\n",
        "skip": "test('bug', { skip: 'later' }, () => { assert.strictEqual(3, 4); });\n",
    }[state]
    ok = "".join(f"test('{n}', () => {{ assert.ok(true); }});\n" for n in ("one", "two", "three", "four"))
    return {"suite.test.js": "const test = require('node:test');\nconst assert = require('node:assert');\n\n" + ok + bug}


def bun_suite(state: str) -> dict[str, str]:
    if state == "empty":
        return {"suite.test.js": "// no tests here\n"}
    bug = {
        "red": f"test('bug', () => {{ console.log({NOISE!r}); expect(3).toBe(4); }});\n",
        "fixed": "test('bug', () => { expect(4).toBe(4); });\n",
        "skip": "test.skip('bug', () => { expect(3).toBe(4); });\n",
    }[state]
    ok = "".join(f"test('{n}', () => {{ expect(2).toBe(2); }});\n" for n in ("one", "two", "three", "four"))
    return {"suite.test.js": "import { test, expect } from 'bun:test';\n\n" + ok + bug}


def zig_suite(state: str, red: str | None = None) -> dict[str, str]:
    if state == "empty":
        return {"suite.zig": "pub fn two() u32 {\n    return 2;\n}\n"}
    bug = {
        "red": red or f'test "bug" {{\n    std.debug.print("{NOISE}\\n", .{{}});\n    try std.testing.expectEqual(4, 3);\n}}\n',
        "fixed": 'test "bug" {\n    try std.testing.expectEqual(4, 4);\n}\n',
        "skip": 'test "bug" {\n    return error.SkipZigTest;\n}\n',
    }[state]
    ok = "".join(f'test "{n}" {{\n    try std.testing.expect(true);\n}}\n\n' for n in ("one", "two", "three", "four"))
    return {"suite.zig": 'const std = @import("std");\n\n' + ok + bug}


def zig_summary_text_suite(state: str) -> dict[str, str]:
    """The trap: the failing test compares a tool's own summary text, so the
    runner prints lines that are exactly a count ("4 passed") before its own."""
    return zig_suite(state, 'test "bug" {\n    try std.testing.expectEqualStrings("4 passed", "3 passed");\n}\n')


def minitest_suite(state: str) -> dict[str, str]:
    if state == "empty":
        return {"suite_test.rb": "require 'minitest/autorun'\n"}
    bug = {
        "red": f"  def test_bug\n    puts {NOISE!r}\n    assert_equal 4, 3, '3 passed is not 4 passed'\n  end\n",
        "fixed": "  def test_bug\n    assert_equal 4, 4\n  end\n",
        "skip": "  def test_bug\n    skip 'later'\n  end\n",
    }[state]
    ok = "".join(f"  def test_{n}\n    assert true\n  end\n\n" for n in ("one", "two", "three", "four"))
    return {"suite_test.rb": "require 'minitest/autorun'\n\nclass SuiteTest < Minitest::Test\n" + ok + bug + "end\n"}


# name -> (program that must be on PATH, suite builder, argv).
RUNNERS = {
    "pytest": ("pytest", py_suite, ["pytest"]),
    "pytest -q": ("pytest", py_suite, ["pytest", "-q"]),
    "pytest -v": ("pytest", py_suite, ["pytest", "-v"]),
    "pytest -q --color=yes": ("pytest", py_suite, ["pytest", "-q", "--color=yes"]),
    "python -m unittest": ("python3", unittest_suite, ["python3", "-m", "unittest"]),
    "python -m unittest -v": ("python3", unittest_suite, ["python3", "-m", "unittest", "-v"]),
    "cargo test": ("cargo", cargo_suite, ["cargo", "test", "--offline"]),
    "cargo test -q": ("cargo", cargo_suite, ["cargo", "test", "--offline", "-q"]),
    "go test": ("go", go_suite, ["go", "test", "-count=1", "./..."]),
    "go test -v": ("go", go_suite, ["go", "test", "-count=1", "-v", "./..."]),
    "node --test": ("node", node_suite, ["node", "--test"]),
    "node --test tap": ("node", node_suite, ["node", "--test", "--test-reporter=tap"]),
    "node --test spec": ("node", node_suite, ["node", "--test", "--test-reporter=spec"]),
    "bun test": ("bun", bun_suite, ["bun", "test"]),
    "zig test": ("zig", zig_suite, ["zig", "test", "suite.zig"]),
    "zig test, summary text in a failure": ("zig", zig_summary_text_suite, ["zig", "test", "suite.zig"]),
    "ruby minitest": ("ruby", minitest_suite, ["ruby", "suite_test.rb"]),
}


def scrub(text: str, work: pathlib.Path) -> str:
    # Longest first: on macOS the resolved path is the plain one with a prefix.
    for path in sorted({str(work.resolve()), str(work)}, key=len, reverse=True):
        text = text.replace(path, "/work")
    home = str(pathlib.Path.home())
    text = text.replace(home, "/home/dev")
    user = getpass.getuser()
    if len(user) > 2:
        text = text.replace(user, "dev")
    return text.replace("\r\n", "\n")


def capture(name: str) -> list[str] | None:
    program, suite, argv = RUNNERS[name]
    if shutil.which(program) is None:
        return None
    blocks = []
    for state in STATES:
        with tempfile.TemporaryDirectory(prefix="runner-capture-") as raw:
            work = pathlib.Path(raw)
            for rel, content in suite(state).items():
                target = work / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
            env = dict(os.environ)
            env.update(PYTEST_DISABLE_PLUGIN_AUTOLOAD="1", PYTHONDONTWRITEBYTECODE="1",
                       CARGO_TARGET_DIR=str(work / "target"), CARGO_TERM_COLOR="never",
                       GOFLAGS="-mod=mod", GOCACHE=str(work / ".gocache"))
            for noisy in ("FORCE_COLOR", "CLICOLOR_FORCE", "CI", "PYTEST_ADDOPTS", "NODE_OPTIONS"):
                env.pop(noisy, None)
            try:
                done = subprocess.run(argv, cwd=work, env=env, capture_output=True, text=True, timeout=300)
            except (OSError, subprocess.TimeoutExpired) as problem:
                print(f"  {name} [{state}]: {problem}", file=sys.stderr)
                return None
            passed, failed = TRUTH_FOR.get((program, state), TRUTH[state])
            blocks.append(
                f"@@@ case runner={name}|state={state}|exit={done.returncode}|truth={passed}+{failed}\n"
                f"@@@ stdout\n{scrub(done.stdout, work)}\n@@@ stderr\n{scrub(done.stderr, work)}\n")
    return blocks


def existing(path: pathlib.Path) -> dict[str, list[str]]:
    kept: dict[str, list[str]] = {}
    if not path.exists():
        return kept
    for block in path.read_text().split("@@@ case ")[1:]:
        name = block.split("|", 1)[0].removeprefix("runner=")
        kept.setdefault(name, []).append("@@@ case " + block)
    return kept


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", type=pathlib.Path, default=BUNDLE)
    args = parser.parse_args()
    kept = existing(args.out)
    out = ["Output captured from real test runners by scripts/eval/capture-runner-output.py.\n"
           "Replayed by src/eval_tally_fixture_test.zig. Do not edit by hand: rerun the script.\n\n"]
    for name in RUNNERS:
        blocks = capture(name)
        if blocks is None:
            blocks = kept.get(name, [])
            print(f"  skip  {name}" + ("  (kept the committed capture)" if blocks else "  (not installed)"))
        else:
            print(f"  ok    {name}")
        out.extend(blocks)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("".join(out))
    print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
