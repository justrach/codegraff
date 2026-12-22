# 0420. Adopt server compaction at a step boundary

Status: accepted 2026-12-22

## Context

An automatic compaction item can arrive with usage already below the trigger.
Waiting for a high meter to prune keeps the old prefix. Conversely, pruning
zeroes the meter before the next request is built. A hold started only on the
following step cannot stop that request from compacting again. The opaque item
can also become the only remaining record of the live human request.

## Decision

- After calls and results land, process a pending automatic item before the
  next request. Retain the current unresolved user prompt alongside the blob,
  not a later harness notification. Keep image and tool-pair safeguards. A
  completed answer ends the search. Explicit manual compaction still installs
  just the server result.
- Checkpoint the complete replacement, including any carried prompt, so
  reversing it restores the prompt exactly once (ADR 0316).
- Arm the retry hold on installation, before clearing the counters. A fresh
  usage sample demonstrating real headroom releases it; a missing count or a
  small dip at the trigger does not. Growth and the near-limit gate still win.
- After checkpoint expansion, the original tool announcement and its later
  replacement can overlap. Filter duplicate names on the Responses wire only.
  Keep new tools from mixed announcements, the stored history, and every item
  in a canonical standalone window (ADR 0089).

## Consequences

An in-flight prompt costs space even when the server remembered it. A held
request can grow beyond the ordinary trigger, but the hold cannot postpone
near-limit recovery. The checkpoint, server-route and additional-tools tests
exercise these boundaries with synthetic responses.
