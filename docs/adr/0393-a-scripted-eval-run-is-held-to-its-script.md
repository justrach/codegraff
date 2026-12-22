# 0393. A scripted eval run is held to its script

Status: accepted 2026-12-05

## Context

A tier 2 case scripts the model's replies and asserts on what the harness did
with them. Past the end of a script the mock model answers `done`, so that a
run which takes more turns than its author expected still ends.

That kindness hid three things:

- A harness change that adds a model call to a run (a reminder, a retry, a
  side request) changed no case's result. The extra call got `done`.
- A case whose setup step was refused ended early or wandered, and its
  assertions about absence still held. Writing the case for ADR 0391 hit this:
  a scripted `write_file` was refused, the run never reached the state under
  test, and the only assertions that failed were the positive ones.
- A case with only negative assertions passed against a run that did nothing.

An audit of the set found 22 of 221 cases whose run made a different number of
model calls than the case scripted. One of them had been red on the default
branch for some time: it asserted a reminder that a later decision removed.

## Decision

- **A scripted run must make exactly as many model calls as the script has
  replies.** More means some calls were answered by the filler; fewer means
  scripted replies were never requested. Either fails the case.
- **A case that means to differ pins the number** with the existing
  `{"request_count": N}` assertion: a trap reply that must never be requested,
  a run that dies on purpose, a reconciliation call left to the filler.
- The rule does not apply to cases answered by a custom model, or to runs
  against a live provider, which record no requests.
- **A failure report names the usual causes**: scripted tool calls that came
  back as errors, and model calls that ran past the script.

## Consequences

Adding a model call to the harness's ordinary turn now fails every scripted
case it touches. That is the point: the count is a cost, and the fix is to
script the call or to pin the new number where it is intended.

The 13 cases that differed without saying so now pin the count they have
today. Pinning records what is, not that it is right; a pinned count is a
place to look when the number moves.

Evidence: `scripts/eval/test_tier2_outcomes.py`.

## Addendum: workers, and the whole set in CI

- Background workers call the model beside the root, so their requests arrive
  in no fixed order, and a headless root that leaves them running is woken once
  per group that happens to finish together. A case like that has no exact
  count. A reply marked `{"worker": "<text from its brief>"}` is kept for that
  worker, so the root can be scripted to collect them all with one
  `agent_output` call. Such a script fails when a call got the filler reply,
  even if the total matches. A range of allowed counts was rejected: it would
  let an added model call through.
- CI ran 4 of the cases, so cases went red across releases unseen. It now runs
  every case, as one copy because they share the default local model port.
