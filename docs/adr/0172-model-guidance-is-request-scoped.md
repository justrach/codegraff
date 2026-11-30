# 0172 — Model guidance is request-scoped

Behavioral guidance is composed when building a request, using the currently
selected model. It is not persisted into conversation history or appended to a
mutable system prompt. Repeated requests therefore contain one stable block,
and changing models cannot leave the previous model's instructions behind.

The current family guidance covers interpreting intent, proportionate
clarification and verification, concise communication, and bounded delegation.
Delegation guidance is added only for a root agent with that capability. Tool
gates and system/developer instructions remain authoritative. Prompt text must
not claim API capabilities that the wire layer does not implement.

Regression tests inspect emitted request bodies across repeated requests and
model switches, including unchanged reasoning defaults. Live task evaluations
measure quality and efficiency separately; shorter instructions alone do not
establish lower total task cost or latency.

## Addendum (2026-12-01): guided tiers match by family

The family guidance was keyed to an exact list of model names, so a newer
dotted release of a guided tier received only the base prompt until someone
added its name. Selection now matches the tier across the GPT-6 generation:
`[vendor/]gpt-6[.N]-astra` and `gpt-6[.N]-sol`, with or without a dated
snapshot suffix. The heading names the version (`# GPT-6.2 Sol working
guidance`); `gpt-6-astra` keeps its original `# Astra working guidance` heading
so its prompt is unchanged. Luna, mini, and other tiers remain on the base
prompt, and a new major generation is a separate decision rather than an
automatic match.
