# 0413. Use execution evidence at the boundary it actually proves

Status: accepted. Extends [0411](0411-progress-and-checkpoints.md) and [0412](0412-coordinated-execution-and-handoff.md).

## Context

A passing eval can outlive an external edit. Plain replies can skip the completion tool. Two failing actions can alternate without tripping the identical-call limit. A worker waiting for the whole previous wave can block the very task needed to unblock a slow sibling. Neither a saved result nor a proposed schedule proves what ran after a crash.

## Decision

- Keep a local pre-eval fingerprint for green as well as red. A mismatch at completion invalidates a green; only red can suppress a recheck. A plain final cannot turn an unverified `--eval` run into a successful one-shot. Give one budgeted reminder, never manufacture a pass.
- Keep `recover` a read-only projection over the existing journal. Preserve delivered outcomes separately from effects needing reconciliation. On session load count only newly repaired gaps, not placeholder-like content. On the next ordinary request remind the agent once; neither recovery path executes actions.
- Keep health heuristics advisory. Only a repeated pair of exact single-call failures can withhold the next matching dispatch. Give the agent a chance to switch strategy, then stop if it insists. No timer, additional model call or synthetic success.
- On cold local history with error-aware read receipts, aggregate smaller exact duplicates by literal path, range and bytes. At 80%/90% of the threshold require 8/4 KiB of net savings, respectively. Preserve the newest evidence, active turn and protected tail. Never bypass a live read.
- For parallel foreground worker batches refill slots on actual terminal results. A dependency requires success; a write overlap requires ordering only. Keep joins, output ownership and result order with the dispatcher. Do not treat a detached registration as success or relax mixed-batch ordering.

## Consequences

A bounded Git probe adds work at completion and does not cover ignored files or replace tool invalidation. Historical evidence does not authorize retries. Read folding saves no provider work on a warm prefix. A planned wave remains a diagnostic, not a clock. See [offline checks](../execution-handoff.md#offline-checks) and the `plain-final-needs-current-eval` and `alternating-failure-replan` scripted cases.
