# 0401. Idle worktrees lose their build output; new Zig worktrees share one cache

Status: accepted 2026-12-08

## Context

graff keeps a worktree it created when the tree is dirty or holds commits
nothing else references (ADR 0147, #112, #1118, `worktreeKeepReason`). That
retention is right, but each kept tree also keeps its regenerable build
output: `target/`, `.zig-cache/`, `zig-out/`, `node_modules/`, `.next/`.
Across many kept agent and session trees this adds up to tens of gigabytes,
and nothing reclaimed it short of removing the tree, which retention
correctly refuses. Every new Zig worktree also started its own local cache
from nothing (or a copy-on-write clone of the parent's), so the same
artifacts were rebuilt and stored once per tree.

## Decision

### Build-output sweep

A graff-managed worktree (a linked worktree whose parent directory is
`.graff/worktrees/`, not the main checkout) that has been idle for N days
has its build-output directories deleted. Source, commits, uncommitted
edits and untracked files that are not build output are never touched.

- **Build output** is exactly five directory names: `target`,
  `.zig-cache`, `zig-out`, `node_modules`, `.next`
  (`worktree_cache_walk.build_output_dirs`), at any depth
  outside `.graff/` and nested repositories. A match is removed only if it
  is a real directory (never a symlink; links are never followed or
  deleted through), `git check-ignore` reports it ignored, and
  `git ls-files` finds no tracked file inside it. A path with glob,
  quoting or control characters is not handed to git and is kept.
- **Idle** means all of: not the sweeping process's own cwd or checkout;
  not locked; no live or unverifiable auto-isolate session pid; no live or
  unverifiable owner in the presence registry (the checks `prune
  older-than` uses); nothing outside build output, `.git` and nested
  graff trees modified within N days; no direct write inside a
  build-output directory (its own mtime and its entries') within N days;
  and the tree's own git state (`HEAD`, `index`, `logs/HEAD` in its git
  dir) not written within N days. Anything that cannot be read or
  verified keeps the tree.
- **Removal** renames the directory into `<main>/.graff/sweep-trash/` (one
  atomic rename on the same volume) and deletes it there; the next sweep
  clears anything an interrupted one left. If the rename fails it is
  deleted in place. Right before acting, the sweep re-checks that the path
  is still a real directory and that the process has not moved into the
  tree.
- **N** defaults to 3 days; `GRAFF_CACHE_SWEEP_DAYS=<days>` changes it.

Manual: `graff worktree prune --caches [--older-than <days>] [--dry-run]`
prints each kept tree and why, each removed directory and its size, the
shared Zig cache's outcome, and the total reclaimed. The workspace tool's
`gc` action (what a "free disk" request unfolds) runs the same sweep and
adds one sentence when it reclaimed anything.

Automatic: at most once a day per repository, recorded in
`<main>/.graff/cache-sweep.stamp`. Boot decides the policy where it
already reaps orphan session trees (`session_start`) and does no work
there: interactive REPL and ACP sessions arm it; `-p` one-shots and
`--json` runs never do, because they exit before a background sweep could
finish (the orphan reap is synchronous, so it runs everywhere; this is
not). Once the session is ready for input (the REPL has loaded its input
history; ACP `session/new` has settled the cwd), an in-process precheck
with no spawn resolves the repository, looks for
`<main>/.graff/worktrees`, and reads the stamp; only then does a detached
thread wait two seconds, claim the stamp, and sweep. When git_dirs defers
the precheck, the thread resolves the repository with git itself. Boot
marks and boot spawn counts are unchanged (ADR 0381). A sweep that
reclaimed something queues one dim notice for the next root request.

`GRAFF_CACHE_SWEEP=off` (also `0`, `false`, `no`) turns off the automatic
sweep and the shared cache below; the manual command still works.

### Shared Zig cache

When graff creates a worktree (task workspaces, `-w`, auto-isolate
session trees, the workspace tool's `create`, isolated subagents and
workflows, experiment pools) and the new tree has a `build.zig` at its
root, `.zig-cache` is git-ignored there and does not exist yet, graff
creates a real `<tree>/.zig-cache` directory. Only `c/`, `h/`, `o/` and
`z/` link to matching real directories under
`<main checkout>/.graff/zig-cache-shared`. Zig 0.17 needs the cached build
configuration (`c/`) alongside the other reusable artifacts. Linking the
whole root would place `std.testing.tmpDir` (`.zig-cache/tmp`) outside the
worktree and correctly trigger symlink confinement (#2049, #1748). Scratch,
unknown cache entries and `zig-out` stay local. Existing trees are not
converted; Windows is skipped silently. Eligibility is unchanged: git must
ignore `.zig-cache` even when absent, so a trailing-slash-only pattern
does not opt a repository into sharing.
`GRAFF_SHARED_ZIG_CACHE=off` turns off only this part. An isolated
subagent's tree is linked before its warm caches are seeded, so the
`.zig-cache` clone is skipped for it.

In a linked cache the worktree sweep reclaims only the real local `tmp/`
under the verified cache root, leaving the links in place. It never deletes
through a link. The shared cache has its own bound, applied after the trees
are swept: the artifact directories are emptied in place, never leaving
dangling links, when every worktree with even one artifact link or a legacy
whole-cache link is idle by the rules above (no live or unverifiable owner,
nothing modified within N days) and nothing in the cache (its top two
levels) changed within N days. There is no size cap: a cache in use is
never emptied under a build.

## Consequences

- Kept trees stop holding build output once idle; the first build after
  returning to such a tree is a cold build.
- The size figures are apparent sizes (sum of file sizes), not blocks.
- Commands that refresh a tree's index (a plain `git status` may write
  it) make that tree look active; tools that only read should pass
  `--no-optional-locks`, as the sweep itself does.
- A tree's own activity is judged by mtimes. A build that reads a cache
  without writing anything, or a reader subagent that edits nothing,
  looks idle; the session-pid and presence checks cover live sessions,
  and everything removed is regenerable.
- Builds in different trees of one Zig repository share artifacts, and a
  new tree's first build reuses what another tree already built.
- Revisit if the mtime test proves too weak (for example, trees used only
  by tools that never write), or if the shared cache needs a finer,
  per-artifact bound than emptying it whole.
