# 0433. Request-scoped working guidance and low default effort for Nib models

Status: accepted 2027-01-02

## Context

`nib-*` prose-tuned models (`nib-0.1`, `nib-small-0.1`) on the Chat Completions
wire receive `graff`'s coding-agent prompt and default `.medium` session effort.
Without model-specific prose guidance, conversational drafting turns add chat
preambles, em-dashes, unrequested edit commentary, and lowercase input mimicry.
At the same time, sending explicit `reasoning_effort: "medium"` adds latency
and over-planning on routine turns (and bypasses server-side omission defaults),
while `max`/`ultra` exceed the model's `xhigh` ceiling.

## Decision

- Compose request-scoped `# Nib working guidance` in `prompt_guidance.append`
  (`src/prompt_nib.zig`, following [ADR 0172](0172-model-guidance-is-request-scoped.md))
  for bare and vendor-prefixed `nib` and `nib-*` aliases, while leaving
  workspace tool calls unchanged.
- Expose `low | medium | high | xhigh` (`hidesMax = true`) for `nib` family
  models in `src/effort_route.zig`, preventing saved `.ultra` settings from
  auto-enabling `ultracodeActive`.
- Wire default `medium` effort to `low` and fold `max`/`ultra` to `xhigh` in
  `src/effort_route.zig` and `src/meta_wire.zig`.
- Skip the unattended lean `-p` `fake_done` tool-less bounce for `nib` family
  models in `src/agent_empty_completion.zig` so inline prose `write`,
  `rewrite`, and `draft` requests finish in a single call while retaining
  empty-completion and reasoning-only retries.

## Consequences

Cached system prefixes stay stable within a Nib model across turns and clear
cleanly when switching to another model. Interactive prose and workspace turns
run at `low` by default, while explicit `/effort high` and `/effort xhigh`
remain available. Headless `-p` prose rewrites return in one API call without
an unintended tool-less bounce.
