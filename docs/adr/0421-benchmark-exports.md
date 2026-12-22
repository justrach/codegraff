# 0421. Configure each evaluation in the launcher and export live tool results

Status: accepted 2026-12-22

## Context

A benchmark runs each task in an unfamiliar repository and supplies its own
metered route. A model name alone cannot tell us the serving limits. Saved
sessions can include earlier tasks, and the live conversation can lose steps
during compaction. Neither is a reliable way to reconstruct an evaluation.

## Decision

An explicit absolute `GRAFF_ROUTER_CONFIG` selects the launcher's router file.
An invalid override fails startup. The configured context and output limits
apply to its default model, even when an asynchronous catalog refresh reports
different limits. Other models keep their usual settings. The launcher can
set startup effort with `GRAFF_REASONING_EFFORT` and request only standard
effort fields with `reasoning_effort_only`. The task follows `-p --` or comes
from redirected input with [`-p --prompt-stdin`](0423-evaluation-input-and-reasoning.md)
so command names and leading dashes stay in the prompt.

`GRAFF_ATIF_PATH` opts into a separate ATIF v1.7 file. The shared engine
records the live task, visible replies and normalized tool calls with their
observations. Child turns get separate embedded step sequences. The first
snapshot requires a fresh destination. Later steps replace it atomically,
so a killed process leaves a readable prefix. The operator explicitly
requesting this export should see write failures.

## Consequences

Enabled runs retain encoded steps in memory and rewrite the file at each
step. The output can contain source code and arbitrary tool output. Use a
clean sandbox and an output directory outside the task. No upload is part
of this feature. See the [offline check](../../graff-evals/leaderboard/README.md).
