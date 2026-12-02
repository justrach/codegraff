# 0386. Agents that hit a plan cap follow the one promotion

Status: accepted 2026-12-01

## Context

When a flat-rate plan and a metered key are both configured for a provider,
the plan is seated and the metered key is parked (`credential_failover`,
#471). A quota cap on the plan promotes the parked key for the rest of the
session, once, and `handOffExhaustedPlan` retries the request on it.

A parent and its subagents (or sibling subagents) share the plan, run on
separate threads, and hit its cap together. Only the first agent to reach
`promote` got the key. Every other agent got null, which meant "nothing to
promote", and failed its turn with the quota error although a working
credential was now active. With `promote` a locked single-winner
check-and-set (ADR 0385), that happened every time several agents hit the cap.

## Decision

- **`credential_failover.handOver(provider, current_key)`** replaces
  `promote` in `handOffExhaustedPlan`. Under the table's lock it returns the
  parked credential, promoting it if no agent has yet (`first = true`), or
  the already-promoted one (`first = false`). It returns null when nothing is
  parked, or when `current_key` already is that credential.
- **An agent's own seat is the record of what its request was built on.** A
  quota cap on a plan seat (`billing.forProvider == .sub`) while the provider
  has a promoted key means that agent's credential was replaced since its
  request was built: it moves onto the promoted key and retries. An agent
  already holding the promoted key is not handed it again. A per-request
  generation number was considered; it needs a new field on every agent and
  would refuse a subagent seated on the spent plan after the promotion, which
  should also move.
- **Exactly one promotion per parked credential.** The `promoted` flag stays
  one-way until a new credential is parked; `promotions` counts them.
  `promote` remains as the single-winner form for existing callers.
- **Each agent announces its own switch** with the existing notice text, since
  each one's billing changes. A single agent's path, notice and trace note are
  unchanged; a follower's trace note says it followed another agent.
- **No new retry budget.** The retry after a handover goes back through the
  request loop's attempt gate (`--max-model-attempts`) like any other send, so
  each agent retries at most once per promotion and the ceilings still count.

## Consequences

- Subagents and their parent finish their turns on the fallback credential
  instead of N-1 of them failing on a cap that was already handled.
- If the promoted credential is also capped, each agent fails once with the
  same quota error a metered seat gets; nobody loops, because the second
  handover is refused by the key comparison (needed for providers whose
  metered key bills like the plan, where the billing gate alone would pass).
- A subagent spawned after the promotion can still be seated on the spent
  plan (a routing pin chosen from the startup keys, for example); its first
  cap moves it, at the cost of one rejected request. Steering spawns away
  from a promoted plan is not part of this decision.
