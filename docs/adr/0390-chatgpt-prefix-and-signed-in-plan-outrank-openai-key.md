# 0390. `chatgpt/` is the ChatGPT plan; a signed-in plan outranks an OpenAI API key

Status: accepted 2026-12-03

## Context

A bare GPT model id is catalogued on both the ChatGPT subscription
(`chatgpt-new`, `codex`) and the OpenAI API-key route (`openai`). `openai`
precedes those plan seats in the provider table, so `--model gpt-6.2-sol`
and `graff route gpt-6.2-sol` seated the stored API key even when the user
was signed in to ChatGPT. A rejected key then failed the turn. `chatgpt/`
was not a provider prefix (`specFor("chatgpt")` missed), while `codex/`
and `chatgpt-new/` already named the plan. Login names (`chatgpt`,
`openai`, `gpt`) must not be reused as model prefixes: `openai/` stays the
API-key route.

## Decision

- `chatgpt` is a provider-id alias for `chatgpt-new` in `specFor`,
  `Keys.get`/`set`/`source`, `--model`, `/model`, `graff route`, and every
  other `provider/model` parse. `openai/` is not an alias.
- For a **bare** model id served by both the ChatGPT plan and `openai`,
  `Keys.providerFor` prefers a `.login` seat on `chatgpt-new`, then
  `codex`. No ChatGPT sign-in keeps the API-key route. Explicit `openai/`
  stays the API-key route.
- `graff route` uses the same resolution. A 401 from a stored OpenAI key
  does not auto-failover onto the plan; name `chatgpt/` or drop the key.

## Consequences

`--model gpt-6.2-sol` with a ChatGPT sign-in bills the plan. Users who
want the API key write `openai/gpt-6.2-sol`. Revisit if a rejected API
key should fall through to the plan without an explicit prefix.
