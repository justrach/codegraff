# 0400. `codex` is an alias for the ChatGPT sign-in, and the plan is seated before the OpenAI key

Status: accepted 2026-12-08

## Context

graff carried two routes to a ChatGPT plan. `chatgpt-new` is the sign-in
(ADR 0221) and has been the only way to log in since ADR 0229. `codex`
stayed as a passive route: it was seated only when a Codex CLI credential
file already existed, and it used that file's token on a separate
endpoint with its own model list. Two routes to one plan meant two model
lists, a same-plan failover between them, and saved sessions and
settings that named a route nobody could log in to.

Separately, with no model named, table order seated a stored OpenAI API
key ahead of a signed-in plan, although a bare model id already
preferred the plan (ADR 0396).

## Decision

- `codex` is an alias for `chatgpt-new` (`provider.canonicalId`). A
  `codex/<model>` prefix, `--model codex`, a saved session, a saved
  default model, a fallback allowlist entry, `--subagent-provider codex`
  and an ACP `set_model` naming `codex` all resolve to the sign-in, with
  no consent prompt and no error. `graff login codex` and a bare
  `graff login --refresh` run the sign-in.
- The `codex` row leaves the provider table and its rows leave the baked
  model table, so no provider is ever built on the old endpoint. graff
  no longer seats a Codex CLI credential as a route, no longer fetches
  the old model list, and no longer lists that login under plan usage.
  The same-plan failover between the two routes is gone.
- Where table order would seat the OpenAI API key (the startup default
  with no model named, and the next fallback provider), a signed-in
  ChatGPT plan is seated first (`Keys.planBeforeKey`). Only a `.login`
  credential counts. Naming `openai` explicitly, as `openai/<model>` or
  `--model openai`, still means the API key (ADR 0396).
- The code that served the old route stays in the tree for now, without
  a way to reach it, and is deleted in a later release. The ACP auth
  method `graff-login-codex` is still advertised for the same period and
  runs the same sign-in.

## Consequences

- Old sessions, pins and scripts that say `codex` keep working on the
  plan the person is signed in to.
- What the old route had and the sign-in does not, until each is added
  there: hosted tool search, hosted web search, per-model effort and
  verbosity defaults read from the model list, the per-account cache
  key, the private worker WebSocket, and token renewal through the Codex
  CLI's own login.
- Everything about the Codex CLI as a tool is unchanged: image
  generation through it, its plugin, skill and agent folders, and the
  transport switches that carry its name.
- The provider table's mirrors (Lean, the Python and JSON specs, the
  generated SDKs) lose the row in the same change.

## GPT-6.3 Astra addendum (2026-12-11)

Ship GPT-6.3 Astra in the built-in ChatGPT and OpenAI model catalogs, and
make it the default for new sessions on the signed-in plan. The authenticated
model-list response can lag a model release, so keep the built-in Astra row
when activating a live or cached plan catalog that omits it. Do not raise the
catalog's client-version query solely to make this known model selectable. A
live Astra row, when present, remains authoritative. Subscription context
stays capped by the existing conservative subscription policy. The OpenAI API
row uses the model's published API context and does not alter the sign-in
route's window, pricing, or feature behavior.
