# 0379. Preview grace runs from the recorded zero time

Status: accepted 2026-12-01

## Context

ADR 0062 stops a managed preview that still listens once a publisher of
`~/.codegraff/preview-consumers.json` reports an explicit 0 for every
listening port for the whole grace (`GRAFF_PREVIEW_GRACE_SECS`, 30 s). The
grace was clocked on the file's mtime, and a snapshot counted only while
that mtime was at most ten seconds old, so the publisher had to rewrite the
file at least every ten seconds.

The desktop app's writer does not do that. It rewrites the file only when
what its browser shows changes, under a lock, by atomic rename, and keeps
its own record under the `harness` key: `v` (1), `writers` (each live
writer's pid, start identity, shown ports, held ports and an overflow flag)
and `zeros` (per port, the epoch ms its count reached 0). After the last tab
on a port closes the file is written once and then left alone. The engine
saw one fresh snapshot whose mtime never advanced, so the grace never
elapsed, and ten seconds later the snapshot was stale and the grace was
reset. A closed preview was never stopped.

The shared contract (`src/preview_consumers_vectors.json`, identical to the
app's copy) defines 0 as "a tab that showed the port closed, or its writer
quit or died, and no live writer shows or holds it". A live writer rewrites
on every change, a crashed writer leaves its last counts (not 0) until a
later writer retires it, a port handed to a browser the app cannot see is
held and never 0, and zeros expire after `zero_ttl_ms` (one day).

## Decision

- **A recorded zero has its own clock.** A poll gives recorded-zero
  evidence when the snapshot (read twice around the listener probe, as
  before) has an explicit 0 for every listening port and `harness.zeros`
  holds an integer time for each that is after the job started, not in the
  future and within `zero_ttl_ms`; no recorded writer may show, hold or
  have overflowed the port; `harness.v` must be 1 and `writers` an array.
  The evidence is the latest of those times.
- **`Settled` measures the grace from it.** The job stops when the engine's
  wall clock is at least the grace past the zero time. A listener set that
  changes between polls restarts the grace from the change; a poll without
  evidence (unreadable file, a count above 0, a missing or malformed time,
  unknown listeners, pinned job) clears it. A first look at a zero that is
  already older than the grace may stop at once.
- **The refreshing-publisher path is unchanged.** `Grace` (and its Lean
  model and fixture) still clocks on a fresh mtime for publishers that
  rewrite the file, including legacy flat files with no `harness` record.
  Either path may stop the job.
- Pinning, ownership (`start_id`) checks, the double read and
  `terminatePreview` are unchanged. The listener probe now also runs while
  some explicit 0 has a usable zero time.
- `src/preview_consumers_tests.zig` runs the contract vectors against the
  reader: every reader file and every writer step's `stop` answer, through
  both the count rule and the recorded-zero path.

## Consequences

A preview whose last in-app tab closed stops about the grace later, with the
writer the app actually ships. The writer's liveness is not visible in the
file once it shows nothing, and is not needed: the contract makes an exited
or crashed writer's zero true (its tabs are gone), and a crash leaves a
nonzero count instead of a zero. What the engine cannot see is a live
writer whose rewrite keeps failing (it retries every five seconds); a tab
reopened during such a failure could be stopped once the grace has passed.
A writer heartbeat would close that gap; revisit if the app gains one.
