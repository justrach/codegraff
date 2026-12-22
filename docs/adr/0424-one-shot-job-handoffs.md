# 0424. Let one-shot launchers wait for a finite job before a handoff

Status: accepted 2026-12-23

## Context

A one-shot process has no next interactive turn. A model that calls
`yield_turn` to wait for a build can therefore exit with unfinished work
before seeing the build result. This can also happen after a foreground
command exceeds its wait and moves into the background.

## Decision

Enable the wait only for `-p` with `GRAFF_WAIT_ON_YIELD=1`. Check for
finite jobs tracked in this turn before publishing a handoff. Use the same
job selection as the completion gate. A pending exit notice counts even
if the job finished during model generation. Return a tool result first
and let the normal inbox deliver the notice exactly once.

Each wait can return a progress message after a minute of polling.
After three quiet waits, allow a further handoff. Tracking a new job or
observing an exit in the gate resets this count. Honor cancellation and
request budgets. Ignore persistent, pinned, detached and listening
services and standalone sleeps.

## Consequences

A request for human input may be delayed while a finite job is pending.
Ordinary handoffs keep their existing behavior with no outstanding work.
The [offline regression](../../graff-evals/runta/check_progress.py) checks
both kinds of background job, single execution, and a no-job handoff.
