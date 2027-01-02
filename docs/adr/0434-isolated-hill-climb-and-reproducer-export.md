# 0434. Isolated multi-agent hill-climb runs and reproducer export

Status: accepted 2027-01-02

## Context

Running multiple agents against the same bug or performance target needs
per-agent branch and environment isolation, independent verification against a
clean base commit, durable resume within the original shared budget, and a way
to turn even failed attempts into a minimal reproducible issue without writing
to GitHub unprompted.

## Decision

1. **Per-agent isolation (`src/climb_sandbox.zig`).** Each agent runs in its own
   git worktree under `.graff/worktrees/climb-<run-id>-<agent-id>` with private
   writable `tmp`/`cache`/`home`/`state` directories, a dedicated port window,
   scrubbed publisher credentials, and a POSIX process group so cancelling one
   agent terminates only its process tree. When OS sandboxing tools are absent,
   the manifest records `isolation_mode: "worktree_only"` explicitly.
2. **Independent verification (`src/climb_verify.zig`).** Candidates are replayed
   from a clean detached checkout of `base_sha`. Edits outside `allowed_paths`,
   edits to `scorer_paths`, deleted test assertions, timeouts, primary check
   regressions, and held-out check failures are rejected. Metric runs execute
   serially with recorded mean and variance; ties and all-fail runs leave
   `winner_agent_id` null.
3. **Resumable budget & reproducer preservation (`src/climb_runner.zig`).**
   Durable state lives under `.graff/climb/<run-id>/` (`manifest.json`,
   `history.jsonl`, `summary.json`, `reproducers/`). Resuming resets incomplete
   worktrees to `verified_sha` and keeps `budget.spent_*` intact. Smaller
   failing reproducers are kept even when the candidate fix fails.
4. **Headless replay & gated export (`src/climb_export.zig`).** `graff climb replay`
   runs without a model or chat history. `graff climb export` produces a
   redacted, fingerprint-deduplicated preview (`issue` or `draft-pr`) and makes
   no remote writes unless both `--publish` and `--approve-remote` are given.
5. **Shared CLI, ACP, and SDK schema (`src/climb_history.zig`, `src/acp_climb.zig`, `sdk/ts/climb.ts`).**
   CLI `--json`, ACP `graff/climb`, and the TypeScript SDK read and write the
   same `codegraff.climb.v1` JSON schema so terminal and desktop display the
   same rejected attempts, skipped checks, metrics, and stop reasons.
