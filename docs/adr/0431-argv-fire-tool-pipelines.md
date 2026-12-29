# 0431. Argv-only Fire tool pipelines (`fire_pipe`)

Status: accepted

## Context

[0419](0419-direct-fire-tools.md) and [0429](0429-agent-board-mcp-cold-start-and-fire-tools.md)
exposed individual bundled Fire utilities (`fgrep`, `ffd`, `fdu`, `fjq`, `fawk`)
with literal argument vectors. Multi-file filtering and aggregation still pushed
models toward either repeated read/grep turns or shell pipelines that lose
per-stage argv safety and shell-free argument passing.

## Decision

Expose `fire_pipe` as the single default advertised Fire tool (1 schema instead
of 6) in `fire_call.read_only_specs` and `fire_call.specs` so REPL, ACP, plan
mode, subagents, `--lean`, `--no-local-tools`, SDK generation, and `rlm` share
one definition and gate. Legacy standalone Fire tool names (`fgrep`, `ffd`,
`fdu`, `fjq`, `fawk`) remain recognized for runtime dispatch, policy checks, and
session replay compatibility, but are no longer advertised in the default tool
catalog.

- Cuts per-call schema overhead on models that pick `shell` and steers tool
  callers toward single-call pipelines instead of multi-turn standalone Fire
  tool sprawl.
- Keeps the native `firelang` (`fire`/`firec`) compiler kit and `codedb` up to
  date on every `graff update` (stable, up-to-date companion refresh, and
  `--beta`, skipping the external companion suite via `HARNESS_NO_SUITE=1` while
  honoring `HARNESS_NO_GRAFF=1`, `HARNESS_NO_CODEDB=1`, and `HARNESS_NO_FIRE=1`)
  alongside the embedded `fire-tools` GF02 bundle.

- Accepts 1 to 8 `{tool, args}` stages using only bundled Fire tools
  (`fgrep`, `ffd`, `fdu`, `fjq`, `fawk`), with 1 to 128 non-control argument
  strings per stage (allowing `\t` for `fawk -F '\t'`), optional `glob_ext`
  (`[A-Za-z0-9._-]`, 1 to 32 chars, no leading `-`), and optional `dir`
  (requires `glob_ext`, 1 to 512 chars, no leading `-`, no control chars).
- When `glob_ext` is set, runs bundled `ffd -e <glob_ext> <dir|.>` first (sorted,
  capped at 4 MiB / 2,048 paths) and appends the discovered relative paths to
  stage 0's argv. Stage 0 may not be `ffd` when `glob_ext` is set (preventing
  filename streams from being piped into `fjq`/`fawk`/`fgrep`).
- Chains intermediate stage stdout through private `0o600` temp files passed via
  `stdin_file` (8 MiB intermediate cap, `bash_stdout_cap` + `keep_tail` on the
  final stage) so large outputs cannot deadlock pipes.
- Treats an intermediate `fgrep` exit code 1 with empty stderr as empty stdin to
  the next stage; preserves `fire_call.formatResult` for the final stage.
- Enforces the same restriction model as ADR 0429: any pipeline containing
  `fawk` is refused in plan mode, Orchestrator Phase 1, subagents, and
  read-only shell contexts. `readOnlyArgCheck` also rejects `fgrep --pre` and
  `ffd -x/--exec/--exec-batch` before `--`, and marks any flagged external path
  as an external read.
- Checks approvals, `codedbGuard`, pre-hooks, and post-hooks against a rendered
  `" | "` display command (never parsed or executed by a shell).
- Allows read-only Fire tools (including `fire_pipe`) inside `worker_policy`
  subagent `rlm` batches while keeping `fawk` blocked via `from_sub`.

## Consequences

Multi-file filtering and aggregation collapse to a single zero-shell tool call
across REPL, ACP, subagents, and `rlm` without introducing shell quoting bugs or
pipe deadlocks. Adding `fire_pipe` adds one small schema to the Fire catalog.
