# 0373. Every compaction input leaves harness bookkeeping out

Status: accepted 2026-12-01

## Context

The local handoff summary reads history through `compaction_input.zig`
(ADR 0371). That builder leaves out peer injects (ADR 0004) and
orchestrator notices, so neither is planted into the next context.

Hosted compaction (ADR 0252) built its transcript from the raw history.
Peer injects and orchestrator directives, reviews and retirement markers
went to the endpoint. In hybrid mode the endpoint's summary is written into
the new history, so their wording could come back as if it were still in
force. The Clef decision transcript sent the same text, although that path
only returns keep/drop decisions on tool messages.

The `GRAFF_COMPACT_MIX` extract pass appended its prompt, pruned prior-turn
reasoning in place, made its request, and then shrank the list to its old
length. The prune had already moved the list, so the old length was stale.
With two or more reasoning items pruned the shrink asserted. With one, the
extract prompt stayed in the history that the synthesis pass summarized.

## Decision

- **One predicate.** `compaction_input.summaryDrops` says what the local
  summary input leaves out when it is not a cache fork. The hosted
  transcript (`gateway_compact_wire.transcript`) and the Clef decision
  transcript (`translateHistory`) use the same predicate.
- **Hidden, not removed.** A hosted transcript message still covers a
  contiguous range of native items. A dropped item joins its neighbour's
  range and adds no text. The reply is applied by range, so the item is kept
  or summarized away together with that neighbour, exactly as the local
  path keeps or discards it.
- **Pairing first.** An item that carries a tool call or result is never
  hidden, so the transcript keeps every pair it describes.
- **Side calls work on a copy.** A compaction side call that adds
  scaffolding to the summary window (the mixture's extract pass) runs on its
  own copy of the list. Afterwards it restores the window it was handed. It
  never shrinks the list to a saved length.

## Consequences

- Hosted and local compaction now leave the same text out, so whether a
  directive survives a compaction no longer depends on which path ran.
- An orchestrator notice or peer inject in the newest messages stays in the
  live history after a hosted compaction. It is only kept out of what the
  endpoint reads.
- The extract pass copies the summary window's containers once. Leaf
  strings are shared. This happens only with the experimental mixture arm
  on.
- Revisit if a new kind of harness notice is added: it belongs in
  `summaryDrops`, not in a path-local rule.
