# 0381. Boot runs a declared plan, proved safe to optimise

Status: accepted 2026-12-01

## Context

Startup had been tuned piece by piece (ADRs 0306, 0337-0340): catalogs never
hold boot, ACP answers `initialize` early, the companion handshake overlaps
the rest of boot. What was missing was a statement of what boot *is*: which
work blocks the first prompt, what may run beside it, and what each entry
point needs. Without one, a new synchronous step on the critical path is
invisible in review, and a later optimisation has nothing to be checked
against.

Microsecond probes over a hermetic boot (fresh HOME, loopback model, no
network) found most of a session's in-process boot time in three places:

- `nanocua_default.find` asked the directory service for the account's real
  home (`getpwuid`) whenever the app was not under `$HOME/Applications`. That
  one lookup cost more than the rest of boot together when the process was
  cold, and its answer only matters when an ancestor of HOME, `/Applications`
  or graff's own folder holds the app.
- `shell_tool.withPython` rewrote the shell tool's description inside the
  rendered root catalog with `std.mem.replaceOwned`, which compares the needle
  at every byte, twice. On the catalog it rewrites that was about as long as
  rendering the whole catalog twenty times.
- A launch that looks for every stored key (no credential at all, or no
  `--model` and no saved model) started one `security find-generic-password`
  per provider. Each is a process and a Keychain query; about two dozen of
  them run concurrently on every such boot, also when nothing is stored.

## Decision

- **The plan is data.** `src/boot_plan.zig` lists the boot phases, the state
  each reads and writes, the concurrent phases with their start and join
  points, and per entry point (`--version`, `--help`, REPL, `--json`, ACP,
  credential-free ACP, `-p`) the blocking list and its goal. Boot marks take a
  `boot_plan.Phase`, so the `GRAFF_BOOT_DEBUG` labels come from the table, and
  a mark out of plan order is reported. A `session` mark now closes the tail
  between the root agent and the loop (behaviour trace, first save, resume
  restore), the line REPL and `--json` mark `history` after loading the input
  history (the REPL edits it; `--json` rewrites it at exit, so it cannot be
  skipped there), and the credential-free ACP path marks `credentials` before
  it serves.
- **Lean proves the plan.** `lean-proofs/Graff/BootPlan.lean` holds the same
  table and proves, for every entry point: every read comes after every
  writer of that state, and after any concurrent writer that started earlier
  was joined (a detached phase has no reader before ready); the blocking list
  is exactly the phases the goal needs through the read/write graph; the list
  follows mark order; no phase writes what a live concurrent phase reads or
  touches what it writes, and two live concurrent phases share no written
  state; `--version`, `--help` and the credential-free ACP loop start nothing
  concurrent, and the first two block on `args` only. Both sides render
  `src/test_fixtures/boot_plan.txt`: a Zig unit test compares the Zig table to
  it, `scripts/eval-spec.sh --lean` compares Lean's output to it. Footprints
  are declared by hand from the code each row names; that they are complete
  is assumed, not proved.
- **A count ratchet guards it in tier 1.** `scripts/check-boot-plan.py` (the
  `boot` check) runs the built binary per entry point with
  `GRAFF_BOOT_DEBUG=1` and PATH shims, requires the printed marks to be the
  entry's blocking list, and compares mark and `security`/`git` spawn counts
  with `boot_baseline` in `scripts/eval/tier1-manifest.json`. Counts may go
  down, never up. No wall-clock assertion runs in CI.
- **The account lookup runs only when it can change the answer.** `find`
  first checks every place the lookup could lead to: each proper ancestor of
  HOME (every string `within` accepts), `/Applications`, and the folder graff
  runs from. If none holds the app, it returns null, as the lookup would have.
  Otherwise it does exactly what it did before.
- **The catalog rewrite is linear.** `withPython` uses a replace that finds
  occurrences with `std.mem.findPos`; its output is byte-identical to
  `replaceOwned` (unit-tested), so the first request and the cached prompt
  prefix are unchanged.
- **One Keychain query answers "nothing stored".** When a scan would start
  more than one lookup, `loadMissingStoredKeys` first asks
  `security find-generic-password -s simple-harness` with no account. Exit 44
  (errSecItemNotFound) means every per-provider lookup would miss too, so none
  starts. A hit, or any other outcome, runs the per-provider lookups as before.

## Measured

Hermetic, loopback model, medians, the same machine, alternating builds
(`scripts/bench-startup.py`, 30 rounds, ≥100 samples for `--version`/`--help`):

| Ready point | Change in median |
|---|---|
| `--version`, `--help` exit | none (within noise) |
| REPL loop reached (stdin closed) | −38% |
| REPL first `›` prompt on a PTY | −22% |
| `--json` loop reached | −37% |
| `-p`: first request at the loopback model | −22% |
| ACP `initialize` answered | none (already answered during boot, ADR 0338) |
| ACP `session/new` answered | −35% |
| ACP `session/new`, no `--model`, no saved model | −57% |
| ACP `initialize` answered, no credential | −58% |
| `--resume` of a saved session, REPL loop reached, nothing stored | −61% |

Net of process spawn (a compiled C hello, the benchmark's floor), the REPL
and `session/new` points take about half the time they did. The no-model and
no-credential points spawn one `security` instead of 26 and 27. The benchmark
stubs `security`; a real Keychain query for a missing item measured about
16 ms alone and about 73 ms for 27 at once on the same machine, so on a real
Keychain those two points gain more than the table shows.

Restoring a session always looks for every stored key
(`session_branch.restore` → `Agent.ensureStoredKeys`), so a resume with
nothing stored now spawns one `security` instead of 26. With a key stored it
spawns 27 (one more than before), as any launch that looks for every key does.

In-process (probe build, warm HOME, before the change): the account lookup was
about a third and the catalog rewrite about a fifth of the time from `main` to
the loop; both are gone from that path. After the last mark, on a PTY with a
fresh HOME, the tail is small: behaviour trace, first save, restore and resumed
compaction together, then the history load, loop setup and the first prompt
draw, each well under a millisecond.

## Not adopted

- Rendering the tool catalog concurrently with the presence announce. After
  the linear rewrite the render is a small share of boot, and both use the
  session arena, which is not thread-safe.
- Prefetching the account lookup on a thread for a HOME inside the real home
  (Harness accounts with the app in the real home). Only that layout still
  pays it, and the overlap window before the MCP config load is short.
- Opening the trace and trajectory files lazily. They cost little once the
  workspace's `.graff` exists, and the startup phase receipts are written to
  the trace.
- A key index file to skip the service-wide Keychain query. It can go stale
  when a key is stored outside graff, and a stale "nothing stored" drops a key.
- Loading only the restored model's provider on resume, deferring the other
  stored keys to the surfaces that need them (as a fresh launch with a saved
  model already does). `loadSession` already fills a missing key for the
  session's own provider; the eager call in `restore` predates that. It would
  let a resume with stored keys skip about two dozen Keychain queries, but it
  also changes which keys sub-first worker routing and parked plan handovers
  see right after a resume, and ACP `session/load` pays the scan for its model
  list anyway. Proposed, not done here.
- Moving the first session save off the critical path. It is cheap when
  measured, and its ordering is ADR 0279's durability contract.
- Reusing the merged MCP config for the live-join watcher's baseline instead
  of loading it a second time. Small, and the watcher's snapshot semantics are
  ADR 0197's.

## Consequences

A boot with no app outside HOME no longer waits on the directory service; a
launch that looks for every key and has none stored spawns one `security`
instead of one per provider (a launch with stored keys pays one extra query
first). Adding blocking work to boot now means editing `critical` in Zig,
Lean and the fixture, and the tier-1 counts. Raise `boot_baseline` only with
a reason in the commit; lower it when the check reports a drop.
