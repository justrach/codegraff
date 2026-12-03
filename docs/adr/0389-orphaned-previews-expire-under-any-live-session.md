# 0389. Orphaned previews expire under any live session

Status: accepted 2026-12-03

## Context

The preview-consumer grace (ADR 0062, ADR 0379) is evaluated in the job pump
of the session that started the job. When that session ends while the job
still listens, the job is handed off (kept because nobody could vouch for
its consumers) or simply outlives a session that died without its defers.
From then on no process evaluates the grace. The job stays in
`graff servers` as running with its owner gone, and `graff doctor` warns
about it, but closing the last tab that showed it never stops it (#941).

## Decision

- **Every live session sweeps the ownership records.** A root session (line
  REPL, `-p`, `--json`, ACP) starts one detached thread that walks
  `~/.codegraff/jobs` at start and once a minute after
  (`src/job_orphan_preview.zig`).
- **A record is considered only when** its leader still carries the recorded
  start identity, its owner pid is recorded and provably gone (an owner the
  OS will not identify counts as alive), and it is not pinned. A job
  retained with reason `unverified_consumers` is included; `user_pin` and
  legacy retained records with no reason are not.
- **The stop rule is the recorded-zero rule, unchanged.** The snapshot is
  read, the group's listeners are probed, the snapshot is read again, and
  `previewZero` must give a zero time for every listening port (after the
  job started, not in the future, within the ttl, no writer showing or
  holding the port). The grace runs from that time on the wall clock. A job
  with no listening port is not a preview and is left alone.
- **The stop is the same graceful request.** `terminatePreview` rechecks
  the process group and start identity and sends TERM. The record stays
  until the process is gone and `graff servers prune` drops it.
- The refreshing-publisher path (`Grace`, clocked on a fresh mtime) is not
  applied to orphans: it needs consecutive observations, and the only
  publisher that exists records zero times.

## Consequences

A preview whose session exited stops about a minute plus the grace after the
last tab that showed it closes, provided some graff session is running.
Without a publisher (a plain terminal, a browser the app cannot see) nothing
changes: unknown visibility still keeps the job, listed by `graff servers`
with an explicit `stop`. Several live sessions may send the same TERM to the
same verified group, which is harmless. `GRAFF_PREVIEW_GRACE_SECS=0`
disables this path with the rest of the preview grace.

## Not decided

Applying the two-hour idle stop to orphans. Silence cannot be observed once
the owner's pipes are gone, and a listener with unknown consumers is
protected (ADR 0098), so there is no evidence to act on.
