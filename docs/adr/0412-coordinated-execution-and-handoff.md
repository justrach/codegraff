# 0412 — Separate worker scheduling, write freshness and execution evidence

Status: Accepted

## Context

Serializing file writes cannot protect a worker's earlier read. A batch checkpoint cannot tell whether an interrupted tool ran, and a session transcript may contain secrets. Control requests and observations must remain useful even when tools run in parallel and completions arrive out of order.

## Decision

Coordinate shared workers with optional literal write sets and explicit, earlier foreground prerequisites. Independent jobs may run together. A declared scope excludes unknown shared writers. Two unscoped workers must remain concurrent for early findings and handoffs; native file freshness still applies. An overlapping assignment waits; an equivalent duplicate is rejected. Isolation remains explicit; never silently share a failed worktree. A scheduling declaration is not an authorization grant. Native files use independent per-worker observations under canonical path stripes; stale writers must read again.

Pause only at safe root boundaries; a request is not a confirmed pause. Keep cancellation on the existing path. Record bounded task health separately from messages, invalidate historical verification on restore, and advise rather than driving retries from a heuristic.

An optional exclusive per-invocation journal records typed transitions, relative time, worker aliases and verification summaries. Persist `started` before dispatch. Distinguish an observed outcome from collection by its owner, which is **not** a durable conversation save. Never retry from replay. A lost acknowledgement of a mutation requires reconciliation, not an assumption of failure. Provide a read-only local report and a separate, fixed-vocabulary draft for public filing.

## Consequences

Opting into durable tool evidence adds synchronous I/O; the default does not create a journal. Journal failures block subsequent instrumented dispatches. Scheduling avoids blocking independent work but does not police external programs. Checkouts, permissions, transcript recovery, explicit goal checks and approval gates remain authoritative. See [execution handoff](../execution-handoff.md) for field semantics and coverage limits.
