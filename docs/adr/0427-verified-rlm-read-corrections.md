# 0427. Learn a fixed hint from a verified RLM read correction

Status: accepted 2026-12-27

## Context

A positional `read_file(path, start_line, end_line)` used to stop an RLM
batch (#2065). An incomplete range still needs an explicit correction.
Replaying an entire script could repeat edits or shell commands. Capturing
raw arguments or tool output would retain project data and could turn a
file's contents into future instructions.

## Decision

Canonicalize the complete positional window to the named native read.
Keep ambiguous two-argument reads stopped (ADR 0175) and give the caller
the complete syntax. Only ordered evaluation emits typed evidence. The root
tracks a transient fingerprint of the path and first line for that turn.
A matching top-level window in a successful RLM retry on the next request
can teach the project one built-in syntax hint. A sibling call, a stopped
retry or a different window start cannot confirm recovery.

Use the existing learned playbook admission path (ADR 0392), including its
screen, caps, deduplication and retirement checks. Do not persist the
fingerprint, script, path, result, or any proposed text. Do not change the
active prompt mid-request. No policy search, model call or replay is needed.

## Consequences

Later project sessions can see the syntax hint even on builds without
`graff learn`. A missed match costs only a hint. Recording a match grants
no permissions and changes neither the parser nor the result of a call.
