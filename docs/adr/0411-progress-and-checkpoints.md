# 0411. Observe quiet turns and recover execution without replay

Status: accepted. Extends [0410](0410-acp-turn-receipts.md) and supersedes
[0326](0326-phase1-tool-prune-and-crash-tail-repair.md)'s assumption that
position in a tool batch proves which calls have not started.

## Decision

Keep progress separate from execution. Use monotonic phase and activity clocks.
Do not count protocol heartbeats, status queries or elapsed time as evidence of
model progress. A quiet tool might be healthy. An approval or a scheduled retry
is not a stall. Only the executing thread samples the conversation; the ACP
timer borrows a live turn under the same lifetime barrier as steering. There is
no watchdog-triggered cancellation, prompt, or request. Terminal notices go
through the existing chrome channel, not machine output.

On cold local histories, at 80% of the compaction threshold preview old
identical reads of at least 8 KiB. At 90%, include 4 KiB reads and previous
versions superseded by another large whole-file read. Preserve the active turn,
unread batches, warm prefixes, and server-managed windows. During client
summarization a bounded worker extracts recent user corrections from the
immutable discarded prefix; join it before freeing history. This spends no
extra model calls. Reject unusable output before replacing the conversation.
Quoted history is not a new instruction; goal and checklist state come from the
harness. Structural validation does not establish semantic accuracy.

For tracked turns, record an entire proposal before any tool can start. Do not
speculate on streamed calls. Mark results saved only after a synchronous
session save. Update the execution ledger in the same private, checksummed,
atomic file as the receipts, including during steering. Keep only known tool
names and outcome categories for the most recent 64 operations, but count all
unconfirmed effects. Never infer non-execution from position in a parallel
batch. Use `not_started` only on positive evidence from dispatch. A cancelled
or background result is not proof that an external effect is complete.

## Consequences

Opting in trades early dispatch and asynchronous saves for a recoverable tool
boundary. A process can still die after a side effect but before confirmation:
inspect the saved session and reconcile external state before proceeding.
Loading, inspection and dismissal never run tools. Dismissal is not rollback.
Legacy receipt files can be read, but cannot prove tool safety. Older engines
will reject the new journal version rather than guess. See the
[client contract](../acp-compatibility.md#opt-in-turn-lifecycle).
