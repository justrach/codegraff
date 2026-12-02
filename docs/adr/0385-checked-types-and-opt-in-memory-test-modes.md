# 0385. Checked types in the tree; guard pages and ThreadSanitizer are opt-in test modes

Status: accepted 2026-12-01

## Context

Zig's safe build modes check bounds, overflow and union tags, but a pointer
that outlives its memory, a write past the end of a heap buffer, a pointer
held across a reallocation, and a data race between threads are undefined
behaviour that usually passes the unit tests silently. `std.testing.allocator`
only notices a corrupted trailer or a leak, and only when the memory is freed.

Graff shares state between threads in several places (the turn inbox,
steering, subagents and background agents, MCP teardown and the MCP cache,
the line-REPL stdout writer), so both kinds of bug are worth catching by
construction where new code can, and looking for on purpose everywhere else.
Everything has to build on Linux, macOS and Windows CI without a dependency
outside the repository, and must not change the shipped binary unless product
code opts in.

## Decision

- **Checked types live in `src/checked.zig`** (with `checked_*.zig`
  siblings, each under the 600-line ceiling). They are the primary
  mechanism for new code:
  - `checked.Heap` hands out handles (`Box`, `Ref`, `Buf`, `BufRef`,
    `Region` with `RegionRef` / `RegionSlice`) whose every access is checked
    against a generation, with borrow guards (`Shared`, `Mut`) and `try`
    twins returning `checked.Violation`. It has no thread support and, in safe
    builds, reports use from a second thread.
  - `checked.threaded` is the same API with thread support (`transfer` /
    `claim`, `share`, `Arc`).
  - `Mutex(T)` / `RwLock(T)` own the value they protect and check every
    guard use. They spin then yield and never park: tiny critical sections
    with no I/O only.
  - `Locked(T)` is the same over `std.Io.Mutex`: waiters park, so it may
    be held across I/O or an allocation, and `Guard.wait` pairs it with a
    condition. Use it for anything held across I/O or waited on.
  - `spawn`, `isSend`, `isSync`, `AssumeSend` check thread arguments at
    compile time. Thread arguments in graff carry an `Allocator` and an `Io`,
    so existing spawns are not converted (they would be `AssumeSend`
    everywhere).
  Their tests run in the ordinary unit suite on all three platforms, and
  `zig build test` also compiles each snippet in
  `scripts/checked_compile_fail` and checks the refusal message
  (`zig build checked-compile-errors` runs only that).
- **Adopted so far** (small module states that several agents' threads read
  and write): the experiment pool's seat counter and the parked credential
  table are `checked.Mutex(State)`; the MCP config watcher is
  `checked.Locked(State)`, because recording a new server name allocates.
  Word-sized flags shared between the input thread, the streaming thread and
  pool threads are `std.atomic.Value` (`main.g_force_interrupt`,
  `g_thinking_fold_request`, `g_thinking_open`, `rlm_spec.run_host`,
  `rlm_spec.available`). The heap types are not adopted in product code:
  graff's allocators are already thread-safe.
- **Not adopted: stdout.** Writes to the shared stdout writer
  (`main.g_out`) are not serialized in the line REPL. `main.g_gui_mu` covers
  --json and ACP output only; tool pulses from pool threads
  (`tool_pulse.emitNotice`), the steering echo, the spinner and the root's
  stream still write the terminal writer without a common lock. A partial
  conversion to a locked console was tried and dropped: it held the lock
  across waits that already exist (the spinner join, MCP progress under the
  registry mutex, the foreground-bash interrupt check) and still left the
  root's direct writes unlocked. ADR 0388 closes this race.
- **`-Dguard-tests`** swaps the unit tests' runner for the guard-page runner
  in `scripts/guard_runner/`. It routes `std.testing.allocator` through an
  allocator that gives each allocation its own pages between inaccessible
  guard pages and keeps freed pages inaccessible in a quarantine, so overruns
  and use after free fault on the faulting line, and a fault handler names
  the allocation before the stack trace. A test runner cannot share a source
  file with the module it tests, so the guard allocator lives beside the
  runner, outside `src/`; its own tests run in `zig build test` on POSIX
  targets.
- **`-Dsanitize-thread`** turns on ThreadSanitizer for the unit-test module
  and for test-only copies of the modules it imports (`accord`, `http_zig`,
  `models_rank`, `slash_suggest`). The copies keep the exe built in the same
  invocation uninstrumented.
- Both modes default to off. With both off, the unit-test compile is what it
  was (no runner override, `sanitize_thread` unset). Neither mode runs in CI.
  Windows targets reject either at build time with a message (no
  `mmap`/`mprotect`; no ThreadSanitizer) instead of failing inside the
  compiler.

## Consequences

- Only memory from `std.testing.allocator` is guarded. Tests that allocate
  from `std.heap.page_allocator`, `std.heap.smp_allocator`, a private
  `DebugAllocator`, or C code are not covered by `-Dguard-tests`. Under it,
  the checked-type tests run on both layers at once (handles over guarded
  pages).
- The testing allocator's own trailer sits between an allocation and its
  guard page, so small overruns into that gap are reported at free time, not
  at the faulting write.
- ThreadSanitizer finds races only on code paths the unit tests run. Most
  concurrency in graff runs over live model streams and subprocesses that the
  unit suite fakes or skips.
- Not covered by the checked types: pointers taken from `get()`, `peek()` or a
  guard and kept past the call; globals and memory not reached through a
  handle or lock; `checked_send` / `checked_sync` / `AssumeSend`
  declarations, which are trusted.
- Revisit if either test mode becomes cheap enough to run in CI.
