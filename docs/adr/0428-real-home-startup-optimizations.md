# 0428. Eliminate real-HOME and real-repo startup bottlenecks

Status: accepted 2026-12-28

## Context

In hermetic startup benchmarks (fresh `HOME`, empty non-git directory), `graff`
already matched or beat comparable native coding agents across `--version`,
`--help`, PTY prompt draw, ACP `initialize`, and one-shot first POST. On a real
`HOME` inside a linked git worktree, however, startup regressed noticeably
across every session entry point:

1. `git_config_check.zig` rejected `[extensions] worktreeConfig = true`, causing
   `git_dirs.resolve` to spawn `git rev-parse` even for standard worktree-config
   repositories.
2. `acp_workspace.info` called `worktree_base.read`, spawning
   `git -C <root> config --get branch.<branch>.graff-base` on every ACP
   `session/new` inside a linked worktree.
3. `session_start.initRegistryConsent` called `mcp_watch.arm`, which ran
   `mcp_config.load` a second time immediately after boot loaded it, and
   `plugins.ingest` DOM-parsed large foreign harness config files into
   `std.json.Value` when only `mcpServers` and `projects[cwd].mcpServers` are
   read.
4. `presence_accord.listen` synchronously swept stale sockets in the live
   presence directory immediately after `presence.announce` already scanned it,
   expired `startup-*.claim` files accumulated indefinitely, and
   `buildRootAgent` called `presence.noteLabelsFrom` right after `announce`,
   rewriting the same record file twice.
5. `repo_map.build` walked `max_depth` allocating and sorting nodes even after
   the entry budget filled and ran serially inside the `system prompt` phase;
   `skill_docs.readHead` allocated an 8 KiB arena buffer per skill file;
   `fleet.loadAgentDir` opened and iterated each agents directory twice.
6. `http_warm.prewarmCaBundle` scanned the host root CA store twice (once for
   the HTTP client and once for the shared WSS bundle).

## Decision

- **In-process `extensions.worktreeConfig` and `graff-base`.**
  `git_config_check.repoFileOk` permits boolean `extensions.worktreeConfig` in
  `<common>/config` and validates `<git_dir>/config.worktree` when present;
  other repository format extensions still fall back to `git`.
  `worktree_base.read` checks global/system/XDG configs conservatively and reads
  `[branch "<name>"] graff-base` from `<common>/config` and
  `<git_dir>/config.worktree` in-process, falling back to `git config --get` on
  includes, bare keys, global overrides, or unmodelled syntax.
- **Reuse the merged MCP config and stream-parse foreign configs.**
  `mcp_watch.armWithMerged` seeds the live-join watcher from the config
  `initRegistryConsent` already loaded. `plugin_mcp_json.ingest` validates the
  full JSON document with `std.json.Scanner` while materializing only
  `mcpServers` and matching `projects[cwd].mcpServers` entries.
- **Move presence sweeping off the critical path and skip the duplicate write.**
  `presence_accord.listen` defers `sweepDead` to the background `acceptLoop`
  and also calls `startup_claim.sweepExpired` to remove expired dead claim
  files. `presence.announce` initializes `g_session_base`, and
  `presence.noteLabels` returns early when title and session base are unchanged.
- **Overlap `repo_map` with boot (ADR 0381) and trim allocation overhead.**
  `repo_map_prewarm` is added to the boot plan (`src/boot_plan.zig`,
  `lean-proofs/Graff/BootPlan.lean`, `src/test_fixtures/boot_plan.txt`) as a
  joined concurrent phase starting after `workspace` and joining at `prompt`
  for `repl`, `json`, `acp`, and `oneshot`. `repo_map.build` skips node
  allocation/sorting at `max_depth` when the entry budget is exhausted while
  preserving exact omitted counts. `skill_docs` reads skill headers into a
  stack buffer via relative `dir.readFile` and dupes only accepted metadata.
  `fleet.loadAgentDir` iterates each directory once while preserving `.toml`
  precedence over `.md`.
- **Single host CA scan.** `http_warm.prewarmCaBundle` clones the populated
  HTTP client CA bundle into the process-wide WSS bundle instead of rescanning
  the operating system certificate store a second time.
- **Event-driven console drainer exit.** `Console.stop` waits on an `Io.Event`
  (with the same 500 ms bound for a wedged terminal) instead of polling
  `drainer_state` with 5 ms sleeps on every line-REPL exit.

## Consequences

- Real-HOME and linked-worktree sessions avoid spawning `git` for
  `rev-parse` and `graff-base` on standard `worktreeConfig` repositories,
  avoid a duplicate MCP config load, avoid full-DOM parsing of large foreign
  config files, avoid blocking boot on expired presence/claim cleanup, and
  overlap working-tree mapping with MCP and settings setup.
- All ADR 0381 boot-plan invariants remain proved in Lean and checked by the
  tier-1 `boot` ratchet; the blocking critical phase list is unchanged.
- Non-standard git configs (other extensions, includes in repo config, global
  overrides, or unmodelled syntax) still fall back to `git`.
