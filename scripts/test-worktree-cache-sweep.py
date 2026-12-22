#!/usr/bin/env python3
"""Offline end-to-end check of ADR 0401 with the built graff.

Builds a throwaway repository with a build.zig, creates a task workspace with
`graff worktree create` (local .zig-cache/tmp, shared artifact directories),
fills it with build output, ages every file, then runs
`graff worktree prune --caches --dry-run` (nothing may change) and the real
sweep (only ignored, untracked build output goes; source, edits, the links
and their targets stay). No network, no model, nothing outside the
scratch directory.

  scripts/test-worktree-cache-sweep.py [graff] [--root <scratch dir>]
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time

TEN_DAYS = 10 * 24 * 3600


def run(argv, cwd, env, check=True):
    p = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=120)
    if check and p.returncode != 0:
        raise AssertionError(f"{argv} exited {p.returncode}\n{p.stdout}\n{p.stderr}")
    return p


def age_tree(path, seconds):
    when = time.time() - seconds
    for dirpath, dirnames, filenames in os.walk(path, followlinks=False):
        for name in dirnames + filenames:
            os.utime(os.path.join(dirpath, name), (when, when), follow_symlinks=False)
    os.utime(path, (when, when))


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("graff", nargs="?", default="zig-out/bin/graff")
    ap.add_argument("--root", default=None, help="scratch parent directory (default: system temp)")
    args = ap.parse_args()
    graff = os.path.abspath(args.graff)
    base = os.path.realpath(tempfile.mkdtemp(prefix="graff-cache-sweep-", dir=args.root))
    try:
        repo, home = os.path.join(base, "repo"), os.path.join(base, "home")
        os.makedirs(home)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "NO_COLOR": "1",
               "GRAFF_NO_TELEMETRY": "1", "GRAFF_NO_UPDATE_CHECK": "1", "GIT_CONFIG_NOSYSTEM": "1",
               "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t", "TMPDIR": base}
        run(["git", "init", "-q", "-b", "main", repo], base, env)
        write(os.path.join(repo, ".gitignore"), ".zig-cache\nzig-out/\nnode_modules/\n")
        write(os.path.join(repo, "build.zig"), "// fixture\n")
        write(os.path.join(repo, "src/main.zig"), "pub fn main() void {}\n")
        run(["git", "add", "-A"], repo, env)
        run(["git", "commit", "-q", "-m", "base"], repo, env)

        out = run([graff, "worktree", "create", "task-a"], repo, env).stdout
        tree = os.path.join(repo, ".graff/worktrees/task-a")
        assert os.path.isdir(tree), out
        cache = os.path.join(tree, ".zig-cache")
        shared = os.path.join(repo, ".graff/zig-cache-shared")
        assert os.path.isdir(cache) and not os.path.islink(cache), out
        links = [os.path.join(cache, name) for name in ("c", "h", "o", "z")]
        for link in links:
            assert os.path.islink(link) and os.path.isdir(link), link
            assert os.path.realpath(link) == os.path.join(shared, os.path.basename(link)), link
        scratch = os.path.join(cache, "tmp/test/fixture")
        write(scratch, "local\n")
        assert os.path.realpath(scratch) == scratch, "test scratch escapes the worktree"
        assert run(["git", "status", "--porcelain"], tree, env).stdout == "", "cache must be ignored"

        off_env = dict(env, GRAFF_SHARED_ZIG_CACHE="off")
        run([graff, "worktree", "create", "task-b"], repo, off_env)
        assert not os.path.lexists(os.path.join(repo, ".graff/worktrees/task-b/.zig-cache")), "opt-out ignored"

        write(os.path.join(shared, "o/abc/artifact.o"), "object\n")
        write(os.path.join(tree, "node_modules/pkg/index.js"), "module.exports = 1;\n")
        write(os.path.join(tree, "zig-out/bin/app"), "binary\n")
        write(os.path.join(tree, "src/main.zig"), "pub fn main() void { _ = 1; }\n")  # uncommitted edit
        write(os.path.join(tree, "notes.txt"), "untracked, keep\n")
        for t in ("task-a", "task-b"):
            wt = os.path.join(repo, ".graff/worktrees", t)
            age_tree(wt, TEN_DAYS)
            # The tree's own git state (HEAD, index, logs) counts as activity too.
            git_dir = run(["git", "rev-parse", "--absolute-git-dir"], wt, env).stdout.strip()
            age_tree(git_dir, TEN_DAYS)
        age_tree(shared, TEN_DAYS)

        dry = run([graff, "worktree", "prune", "--caches", "--dry-run"], repo, env)
        assert "would remove" in dry.stdout and "dry run" in dry.stdout, dry.stdout
        assert os.path.exists(os.path.join(tree, "node_modules/pkg/index.js")), "dry run deleted"
        assert os.path.exists(os.path.join(shared, "o/abc/artifact.o")), "dry run emptied the shared cache"
        assert os.path.exists(scratch), "dry run deleted local test scratch"

        real = run([graff, "worktree", "prune", "--caches"], repo, env)
        assert "reclaimed" in real.stdout, real.stdout
        assert not os.path.exists(os.path.join(tree, "node_modules")), real.stdout
        assert not os.path.exists(os.path.join(tree, "zig-out")), real.stdout
        assert not os.path.exists(scratch), "idle local test scratch kept"
        assert all(os.path.islink(link) and os.path.isdir(link) for link in links), "link or target lost"
        assert not os.path.exists(os.path.join(shared, "o/abc")), "idle shared cache kept"
        with open(os.path.join(tree, "src/main.zig"), encoding="utf-8") as fh:
            assert "_ = 1" in fh.read(), "uncommitted edit lost"
        assert os.path.exists(os.path.join(tree, "notes.txt")), "untracked user file lost"

        # A fresh edit makes the tree active again: nothing more is touched.
        write(os.path.join(tree, "node_modules/again.js"), "x\n")
        again = run([graff, "worktree", "prune", "--caches"], repo, env)
        assert "modified within" in again.stdout, again.stdout
        assert os.path.exists(os.path.join(tree, "node_modules/again.js"))
        print("worktree cache sweep: ok")
        return 0
    finally:
        shutil.rmtree(base, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
