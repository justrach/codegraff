# 0407. Steering during automatic compaction

Status: accepted

## Context

An acknowledged follow-up (ADR 0321) could wait behind a tools-off preflight. Rebuilding that request would still discard the reply, and cancelling the turn could strand the text in a process-local queue (#2043).

## Decision

Only a root pre-send pass with an in-stream directive on the following answer request can yield. Check the queued soft prefix against remaining context, charging a token per byte plus framing and reserving 4096 tokens. Check while waiting for headers and body bytes as well as between events. Never apply a partial compaction. Close its ACP progress as cancelled, restore the request settings, and drain follow-ups before the real request. A required pass still runs to completion. Explicit compaction, standalone endpoints and the failed-transport rule (ADR 0361) are unchanged.

When the ACP turn ends, close steering and join any acknowledgement in flight. Save unconsumed text in order as steer messages in this session, not as a reason to restart a cancelled turn.

## Consequences

A near-limit request can pay for a second upload to act on a follow-up. The server can still compact during that request. Larger additions wait for space; a process killed before it can checkpoint is not covered.
