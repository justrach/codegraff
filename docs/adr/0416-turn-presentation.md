# 0416. Show observed turn progress without granting it authority

**Status:** Accepted

## Context

A proposed edit can fail or be cancelled. A background launch can outlive the
turn. A reply after a retry says nothing about whether a previous command ran.
Counting proposals or treating idle time as a result would mislead both the
terminal user and a reconnecting client.

## Decision

Use the existing turn watchdog for volatile counts of native outcomes and
retry state. Read results in call order and retain counts, not tool bodies.
Only a returned root response signals recovery. Sample the task's current
verification evidence at settlement. A successful shell result alone is not a
passing eval. The report never satisfies a gate or changes the journal.

The line terminal renders immutable samples, dropping optional details first
on narrow screens. Group only eligible successful lookups and keep their raw
results individually inspectable. ACP adds optional fields to existing frames;
clients can ignore them. Label estimated context separately from measured
bytes, and keep connection totals distinct from per-turn work.

## Consequences

The live display is not durable recovery state. After reconnect, compare the
tracked turn with `graff/status` and use its checkpoint for review. Do not
reconstruct missing counts, repeat a prompt or issue a control action based on
a stale display. Ordinary chat need not print a receipt.
