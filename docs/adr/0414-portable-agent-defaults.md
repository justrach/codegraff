# 0414. Share execution evidence across protocols, keep suggestions advisory

Status: accepted 2026-12-16

## Context

The same native tool can produce a structured failure in Messages but plain text with no failure signal in Responses or Interactions. Treating that text as a successful read risks pruning the wrong history. Similarly, a project manifest, a worker catalog and a saved transcript describe possible next steps, not permission or proof that they happened.

## Decision

Use the engine's observed result, not model names, to carry errors to each protocol. Use a text prefix where there is no error field. For small repeated reads on the two function-result protocols, require a local success marker that is omitted from provider requests. Retain the existing cold-history, range, equality and savings checks (ADR 0413). Do not infer success from old unmarked function results.

Suggest fixed check names from bounded local manifest reads after an eligible native edit. Never copy script bodies, launch those checks or satisfy `--eval` through discovery. Offer task-specific worker tiers only where the worker route permits them; do not change dispatch, user pins or consent. On resume, surface repaired gaps or an existing interrupted checkpoint once on a human turn. Neither inspecting nor dismissing a notice replays work.

## Consequences

Unsupported projects, uncertain histories and ambiguous routes may get fewer hints or less pruning. This is preferable to executing repository text, switching accounts, or losing evidence. [Offline protocol fixtures](../../src/agent_compat_tests.zig) exercise dispatch and serialization; the `advisory-project-checks` [behavior case](../../evals/harness_behavior.jsonl) verifies discovery without execution. These checks do not require credentials or certify live services.
