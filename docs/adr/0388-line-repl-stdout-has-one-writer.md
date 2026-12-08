# 0388. Line-REPL stdout: the root owns its writer, every other thread queues

Status: accepted 2026-12-02

## Context

In the line REPL the process's stdout `Io.Writer` (`main.g_out`, the same
object as the root agent's `out`) was written with no common lock by the
root's stream and by pool threads: tool pulses and MCP progress
(`tool_pulse.emitNotice`), the steering echo from the watchdog arms, and
`/debug` bash output. ThreadSanitizer on the live binary reported the race
between the root's renderer and the pulses and between two pulses (14 site
pairs in the line REPL; `--json` and ACP are serialized by `main.g_gui_mu`
and were clean). The writer's `end` and buffer were shared, so bytes were
interleaved or lost and a corrupted `end` panics in safe builds and writes
out of bounds in ReleaseFast.

A first fix put every writer behind one lock and was dropped (ADR 0385). It
held the lock while awaiting the spinner, whose task held the steering spin
lock across a flush; an MCP progress line could wait on it under the MCP
registry lock; writerless helpers (title, recap, judge, children) took it on
every engine event; the foreground-bash loop emitted before checking Esc; the
steering echo could not take it without deadlocking against the spinner; and
it covered only some of the root's write sites.

Two shapes were weighed:

- **(a) One lock, done properly.** Every write to the writer takes it. The
  root writes stdout from hundreds of sites (renderer, `say`, slash
  commands, session render, prompts), so coverage means wrapping each one and
  keeping it so; any producer that takes the lock can still wait on a
  terminal that stopped draining, inside an Esc loop or under another lock.
- **(b) Single owner.** Pool threads never touch the writer; they queue lines
  and the root writes them. The root spends most of a long tool call blocked
  (awaiting a parallel batch, a select on an MCP reply or an HTTP read), so
  draining only at the root's own boundaries would hold a "still running"
  pulse until the call it reports on had ended.

## Decision

(b) for the writer, with one lock below it for the file. `src/console.zig`
(`console_bytes.zig` holds the byte-level parts):

- **Interactive line REPL only.** `main.g_out` is `console.Stdout`, a plain
  buffered file writer. `mainloop.run` attaches the console to it
  (`activateLineRepl`) unless `--json`, `-p` or a hosted frontend is active;
  ACP and `-p` never reach the loop. Unattached, the writer is exactly the
  standard one and queued output is dropped, never written.
- **The root's writer keeps its buffer** and is written only by the root's
  turn: the root thread, or a tool of the root's parallel batch asking for
  approval while the root awaits the batch (serialized by the agent's
  host-gate mutex). Once attached, its `drain` is the only path from that
  buffer to the file, so every root write site is covered by construction,
  not by a list. A short write is consumed exactly, so a failing write is
  never repeated.
- **`term`** (`checked.Locked`, parking) guards the file writer (its mode and
  position are the terminal's one cursor) and the cursor state: whether the
  cursor is at a row start (escape sequences, CR and other non-printing bytes
  do not move it off; sequences split across writes are tracked), steering
  row on screen, spinner frame on the row. It is held for one write to the
  file and never across an await, join, sleep or subprocess wait. The root's
  `drain`, the spinner's frames and the drainer take it.
- **Producers queue, never write.** `console.notice` (pulses, MCP progress,
  retry chrome) and `console.rawBytes` (steering echo, `/debug` bash output)
  copy into fixed rings under `pending`, a spin lock around a memcpy, then
  wake the drainer. A producer cannot wait on the terminal, whatever thread
  it runs on and whatever lock it holds. Raw bytes are cut into slots only
  between characters and escape sequences.
- **Where notices land.** Only at a row start, and not while the steering
  row is open or while the prompt editor or the live Thinking block holds
  the rows below the cursor (`setHold`; both draw by relative cursor moves).
  When the root's flush crosses a newline, queued notices go in at the last
  newline in it. At an idle prompt with an empty input row the editor itself
  clears that row, prints the notices and draws a fresh prompt under them, at
  most once every 5 s. Raw bytes are written in order as soon as the terminal
  is free.
- **Full rings drop the oldest item and say so.** The next notice row
  reports how many notices or raw bytes were dropped. A dropped echo item's
  steering-row change is carried, so the row state is never lost. A notice
  always ends in a newline, even if cut.
- **A drainer thread** (a detached `std.Thread`, started on the first
  enqueue; never in single-threaded builds) delivers queued output while the
  root is idle, so a pulse still appears during a long call. When the loop
  ends, `quiesce` stops it and writes what is still queued.
- **The spinner draws under `term`, not `steerLock`.** Echo items carry
  whether the steering row is on screen once they land, and the row is opened
  and closed by single items; the spinner reads that state under the same
  lock, so a hop-up frame never lands mid-echo (#845). `steerLock` is no
  longer held across any write.
- The foreground-bash loop checks Esc and its deadline before the pulse.

Lock order. New edges only: anything → `pending`; the root's held locks
→ `term` (via the writer's `drain`); `term` → `pending`. Nothing is acquired
under `pending`, and only `pending` under `term`, so neither can be part of a
cycle with `steer_input_state` → `steerLock`, `g_gui_mu`, the ACP output
lock, `g_jobs.mutex`, `g_agent_jobs`, `activity.mu`, the MCP locks or the
tracer and tool-sink mutexes. A same-thread relock of `term` is a `checked`
panic; nothing under it writes `g_out`.

## Consequences

- With one thread, output bytes are unchanged; syscall boundaries may differ.
  `--json`, ACP and `-p` use the standard writer, byte for byte.
- A notice can wait: for the next row start when the root is mid-row; for
  Enter while the user has typed part of a line, or while the Thinking block
  or the steering row is open; up to 5 s at an idle prompt after a previous
  delivery. A notice queued while the root has written bytes it has not
  flushed can reach the terminal before them, at a row start. More than 64
  notices, or 32 KiB of raw output, held at once drop the oldest, reported.
- Each idle-prompt delivery leaves the previous prompt's rule and status rows
  in scrollback above the notices.
- Not routed: code that opens a writer of its own on stdout (sign-in flows,
  subcommand reports) writes the file directly, as before. It shares no
  memory with `g_out`, but its bytes are not ordered against queued notices
  and it can move the cursor without the row state seeing it.
- Revisit if the root's writer gains another cross-thread user, another
  relative-cursor drawing region appears, or a hosted frontend needs the
  same queue (it has its own sink today).
