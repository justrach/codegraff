# 0415. Adapt to the route without probing accounts or replaying actions

Status: accepted

## Context

A catalog entry identifies the request format, not which optional fields a particular endpoint will accept. A tool call can also be invalid before its arguments reach the tool. Replacing invalid input with an empty object for both execution and history can run an unintended action. Switching formats then used to discard results that explained why work was still pending.

## Decision

- `doctor --compat` reports local request policy before credential resolution. Absence of a saved selection means a list of defaults, not a prediction about billing or availability. Explicit model selections do not trigger catalog downloads. A live check is a separate, opt-in operation.
- A Responses rejection that identifies an unsupported parallel-call or reasoning option can rebuild without that option once, with the existing attempt ceiling and no resend after asynchronous tools start. The resulting preference is local to the active selection. Keep the tool list and completion policy. Never route to another account to fix a bad parameter.
- Distinguish invalid inputs from completed no-argument calls. Return a paired refusal and normalize only the history copy. Do not infer arguments, execute partial input or retry successful sibling actions. Interactions receives a requested final schema in its formatting instructions (ADR 0001), not a claim of native enforcement.
- On a kept cross-format switch, carry bounded historical tool notices rather than synthesizing calls. Preserve unresolved verification as an obligation, not authority to complete. Do not translate opaque reasoning into visible text. A context-clearing switch must not insert notices.
- On small windows scale only the net savings floor for duplicate reads (ADR 0413): 1–4 KiB at 90% of the configured compaction point, twice that at 80%. Keep cache, recency, success and exact-content checks. Separate duplicate candidates at workspace tool switches. A relative path is not a file identity across checkouts: require identical bytes even if there is no recorded switch. Only complete reads at the same absolute path can supersede different bytes under high pressure.

## Consequences

Compatibility is not a live certification. The local catalog can be stale. A provider can still reject required settings. History translation is lossy, and a kept conversation can carry project data across a provider boundary. A user who does not want that should disable cross-format context retention or start a fresh session.
