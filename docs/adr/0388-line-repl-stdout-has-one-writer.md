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

(b) for the writer, with one lock below it for the file. `src/console.zig`:

- **The root's writer keeps its buffer** and is written only by the root's
  turn (`main.g_out` is `console.Stdout`): the root thread, or a tool of the
  root's parallel batch asking for approval while the root awaits the batch
  (serialized by the agent's host-gate mutex). Its `drain` is the only path
  from that buffer to the file, so every root write site is covered by
  construction, not by a list.
- **`term`** (`checked.Locked`, parking) guards the file writer (its mode and
  position are the terminal's one cursor) and the cursor state: at a row
  start, steering row on screen, spinner frame on the row. It is held for one
  write to the file and never across an await, join, sleep or subprocess
  wait. The root's `drain`, the spinner's frames and the drainer take it.
- **Producers queue, never write.** `console.notice` (pulses, MCP progress,
  retry chrome) and `console.rawBytes` (steering echo, `/debug` bash output)
  copy into fixed rings under `pending`, a spin lock around a memcpy, then
  wake the drainer. A producer cannot wait on the terminal, whatever thread
  it runs on and whatever lock it holds.
- **Notices land between whole rows.** They are written only while the
  cursor is at a row start. When the root's flush crosses a newline, queued
  notices go in at the last newline in it. Raw bytes are written in order as
  soon as the terminal is free. A full ring drops the oldest notice and the
  next write says how many were dropped.
- **A drainer thread** (a detached `std.Thread`, started on the first
  enqueue) delivers queued output while the root is idle, so a pulse still
  appears during a long call.
- **The spinner draws under `term`, not `steerLock`.** Echo items carry
  whether the steering row is on screen once they land; the spinner reads
  that under the same lock, so a hop-up frame never lands mid-echo (#845).
  `steerLock` is no longer held across any write.
- The foreground-bash loop checks Esc and its deadline before the pulse.

Lock order. New edges only: anything → `pending`; the root's held locks,
`g_gui_mu` (--json) and the ACP output lock → `term` (via the writer's
`drain`); `term` → `pending`. Nothing is acquired under `pending`, and only
`pending` under `term`, so neither can be part of a cycle with
`steer_input_state` → `steerLock`, `g_jobs.mutex`, `g_agent_jobs`,
`activity.mu`, the MCP locks or the tracer and tool-sink mutexes. A same-thread
relock of `term` is a `checked` panic; nothing under it writes `g_out`.

## Consequences

- With one thread, output bytes are unchanged; syscall boundaries may differ.
- A notice queued while the cursor is mid-row (the root mid-line, the prompt
  waiting for input, an open steering row) waits for the next row start
  instead of splitting the row. A notice queued while the root has written
  bytes it has not flushed can reach the terminal before them, at a row
  start. More than 64 notices held at once drop the oldest, counted.
- `--json` and ACP keep `g_gui_mu` and their own sinks; their stdout bytes
  pass the same `drain` and are unchanged.
- Not routed: code that opens a writer of its own on stdout (sign-in flows,
  subcommand reports) writes the file directly, as before. It shares no
  memory with `g_out`, but its bytes are not ordered against queued notices.
- Revisit if the root's writer gains another cross-thread user, or if a
  hosted frontend needs the same queue (it has its own sink today).
