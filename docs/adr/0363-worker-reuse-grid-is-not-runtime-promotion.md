# 0363. Ship the worker grid independently of the learning engine

Status: accepted

## Context

A retained reader might save a repeated file read, or cost another model turn. A correct final answer alone does not distinguish those behaviors. The release profile intentionally omits the policy-learning engine.

## Decision

Ship a standalone `graff learn roster-grid` in non-minimal builds. Its default search runs locally without credentials, writing a configuration, or changing an agent. Index cells by the observed follow-up actor and repeated reads, separately by task, source, binary and tier. Only correct, attributable training attempts may occupy cells. Live comparisons are explicit; a promotion recommendation also requires matched controls and held-out evidence. Nothing is promoted automatically.

An optional roster shows up to four current, owned and unlocked retained workers before a human follow-up. It shows short labels and IDs, not transcripts, and confers no new permissions. It is off by default. The full learning engine remains an independent build option.

## Consequences

A release can be used to replay a saved comparison while keeping normal sessions, minimal builds and policy learning unchanged. Omitted evidence leaves a cell empty. A fast example in one cell is not a reason to enable a reminder for every session.
