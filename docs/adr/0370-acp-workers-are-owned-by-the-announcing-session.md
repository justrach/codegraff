# 0370: ACP Preview workers belong to the announcing session

A parent can finish a foreground turn while workers continue. Reporting all activity as the parent tool call makes a client guess whether a child finished, and which child received a handoff.

On a negotiated v2 connection Graff announces each direct worker on the parent before sending updates scoped to that worker. Detached workers appear in the parent's background snapshots, including when the parent is idle. A targeted cancellation and a worker's final report settle against the same live association. The terminal worker state precedes its removal from the snapshot.

The two observations of a delivered message carry distinct, cross-referenced IDs. A first-ready handoff links the actual source to the consumer only after the selected field enters the consumer's history; it does not copy an entire sibling report. A queued but undelivered instruction is not a message in the child's history.

These are live observations, not permission to control other sessions or a promise to restore detached workers after process exit. ACP v1 remains the default and retains its existing worker progress format.
