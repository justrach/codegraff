# 0408. Steering quiet turns and closing the last-frame race

Status: accepted

## Context

Checking follow-ups only after a provider event leaves the user waiting during silence. When the only remaining event is completion, the turn can even return after acknowledging input it never answered (#2044).

## Decision

The turn owner snapshots eligibility for each blocking read. The existing watchdog checks the locked soft queue without reading mutable agent state. A supersedable request unwinds to the request builder. Early tools, forced input, commands and queue mode keep their existing boundaries. Automatic compaction retains its separate headroom check (ADR 0407).

For a live response with native steering, race only a non-consuming socket peek. Join the reader before sending on the same connection. Do not cancel a partially decoded frame and then reuse the decoder.

At a normal ACP final, join in-flight pump callbacks and check for waiting input while holding the inbox mutex. If input won, continue the same turn at the next step. Otherwise close inline steering so later prompts take the dispatch path. Cancellation, errors and explicit handoffs still checkpoint unconsumed input without starting another request.

## Consequences

Superseding an HTTP reply can require another upload. Native steering between frames keeps the live response; a partial frame must finish or time out. The offline replay checks provider input, session history and the resulting answer, not just the ACP acknowledgement.
