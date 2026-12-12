# 0317. A seat change expands opaque compaction state

Status: accepted 2026-11-08; orchestrator seat switches amended 2026-12-06

## Context

A server compaction item is ciphertext. It decrypts for the backend that
minted it, and nothing in the item lets us tell whether the next seat can read
it. A provider or model switch used to keep that item and replay it, so a
valid conversation could be rejected with `invalid_encrypted_content` purely
because the ciphertext belonged to the previous seat. The history was never
wrong; only its provenance had moved.

The switch path already handled the wire-format case: translate the history,
or clear it. A same-format switch — another provider speaking Responses, or a
different model on the same one — walked through untouched, which is the case
that broke.

## Decision

Before a switch reaches the new seat, expand the newest opaque item back into
the exact input it was compacted from (the checkpoint 0316 already retains)
and drop the window fingerprint so it cannot be replayed.

Same-seat switching is untouched. A history with no opaque item is untouched.
A session with no checkpoint is left exactly as it is — the bounded recovery
path reports the blocked state rather than guessing.

One switch is exempt: the orchestrator's own seat switch between two models
of one provider on one wire and one credential (same provider id, wire format,
URL, credential source and account, or the same key when there is no account
id; `orchestrator_mode.sharesCompactionState`). The opaque item stays as it is,
so a compaction minted during an Auto hand-off's executor pass is the
planner's history too, and the hand-off neither expands it nor compacts the
same history again on the planner. A provider that does reject the carried
item goes through the request path's bounded recovery: an item that cut
history is restored from its checkpoint, and an in-stream item that never cut
history is dropped, since the exact input it summarizes is still in history
before it, unless the rejection names another item. Every other switch,
including a user's `/model` or provider switch and the orchestrator's switch
between seats that differ in any of those, expands exactly as above. An
executor pass on such a seat compacts into plain text instead (#1906); the
seat is judged at each request, so a pass that falls back to another provider
mid-turn takes that path too.

This reaches the end state codex arrives at by stamping a compaction with the
producing model and re-compacting when that hash changes; it matches the rule
`subagent_history_copy` already enforces for forks, where a changed seat
refuses to carry an opaque window.

## Consequences

A switch after compaction costs a re-expansion of history the checkpoint
already holds: local disk read plus parse, no extra model call. The turn that
follows sees real messages, so the new seat can compact again in its own
terms, and the switch notice says the context was expanded rather than kept.

The protection is only as good as the checkpoint. State predating 0316, or a
checkpoint that is missing or corrupt, still fails closed: one rejected
request, history unchanged, and an explanation. That is the honest outcome —
nothing here can make a blob decrypt that the backend will not accept, and
dropping an item that cut history would silently destroy the conversation it
*is*. Only an in-stream item that never cut history is dropped on rejection:
everything it summarizes is still in front of it. A rejection that names
another item (an encrypted reasoning item) leaves it in place.

Revisit if a provider exposes a way to identify the encryption scope of an
opaque item, which would let the expansion be skipped when the seat did not
actually change.
