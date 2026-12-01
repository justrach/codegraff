# 0378. Cut per-shell-call overhead without weakening crash safety

Status: accepted 2026-11-26

## Context

A 30-call instant-model loop spent ~9 ms per shell on waiting to notice exit
and on durable writes. The first foreground poll step was 5 ms, and the
shell-id counter and session journal each fsynced on every spawn.

## Decision

- `pollStepMs` uses 1 ms for the first five ticks (then 10/20/65/100).
  Foreground waiters sleep on `Jobs.progress`, which `finish` broadcasts under
  the jobs mutex when a pump sets `done`, so a finished job is noticed at once
  on every platform. A canceled wait still promotes immediately. Pulse
  alignment at 100 ms is unchanged.
- Shell IDs reserve a durable block of 64 per high-water rewrite (ADR 0179).
  The in-memory block is filled only after the new high-water is synced.
  In-process issues stay consecutive; cross-process blocks do not overlap.
- `.graff/.gitignore` is checked before its exclusive create.
- Session WAL still syncs the journal before publish, the directory after
  journal rename, the snapshot file, and the directory after journal unlink.
  The extra directory sync after the in-place snapshot pwrite is omitted: that
  write creates no directory entry, and `file.sync` covers the inode.

## Not adopted

- Skipping the `jobs/<pid>.json` ownership record for quiet foreground jobs.
  The record is what `graff servers` uses to find and stop a tree after graff
  dies without its defers (#199); a crash during a foreground command would
  have left a tree nothing tracks. The record is not fsynced, so it is cheap.
- Keeping the HTTP/1 model socket after the SSE terminal event. The next model
  call usually follows a tool run, long enough for the server to close the idle
  socket; reusing it fails the request, which costs a flake retry, and fails
  the turn outright under `--no-model-resends`. The H1 path has no free
  stale-socket redial like the H2 path.
- A Linux pidfd wake. The condition broadcast already wakes on `done`, and a
  pidfd stays readable while an exited leader's pipes are still held open.

## Consequences

Short foreground commands return closer to process exit. A process that dies
after reserving a block skips unused IDs in that block. Rerun `bench/shell/`
after changing any of these paths.
