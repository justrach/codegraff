# 0423. Keep task text out of process arguments and distinguish long reasoning from repetition

## Context

A task can mention the path of a service the agent needs to restart.
Matching full command lines for that path can select the harness itself.
Separately, long reasoning between tool calls can trigger a size limit
before the next tool arrives. An interrupted response never becomes a
completed trajectory step, which makes these failures hard to diagnose.

## Decision

Use `-p --prompt-stdin` for literal, redirected UTF-8 input up to 1 MiB.
Read through EOF before dispatch. Reject blank, invalid or ambiguous input.
Keep the existing positional form for callers that need it.

An explicit router may set `raw_reasoning_limit_bytes` for its default
model. Its value must be a positive integer up to 524288. The pre-tool
limit defaults to 32768 bytes. The shared stream guard still checks
repetition independently and keeps separate limits for text and summaries.
The setting does not change the token limit sent to the provider.

In JSON runs with trajectory export, write a fixed label to stderr when
a stream guard fires. The launcher saves only known labels and counts
from the final attempt alongside the [trajectory](0421-benchmark-exports.md).

## Consequences

Long reasoning can consume more time and tokens. Genuine loops and
terminations still fail. Restarting a partially completed run could
duplicate tool effects, so the launcher does not replay these failures.
The signal sender may be unavailable if the sender has already exited.
