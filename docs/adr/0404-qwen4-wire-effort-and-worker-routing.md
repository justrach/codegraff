# 0404. Qwen4 wire, effort, cache, and worker routing

Status: accepted 2026-12-10

## Context

Multi-turn sessions and controlled live probes on Codegraff gateway Qwen4 seats (`qwen4-coding` and `qwen4-35b-a3b`) revealed six harness mismatches:

1. Gateway SSE streams emit identical text under both `delta.reasoning` and `delta.reasoning_content`. Storing and replaying both keys doubled reasoning bytes in history and inflated the local `req_bytes / 4` context meter.
2. `qwen4-coding` does not currently hit upstream KV prefix caching on the gateway and re-prefills replayed `reasoning_content` even across completed user turns.
3. Both Qwen4 gateway seats accept `reasoning_effort: "none"` (0 reasoning tokens), whereas `thinking.type` and `budget_tokens` are ignored. At `ultra`/`max`, `qwen4-coding` frequently stalls in multi-minute reasoning loops, and a saved `effort: ultra` also activated `ULTRACODE MODE` on a `hidesMax` seat.
4. Bare `--model qwen4-35b-a3b` matched the baked `nanoattention` local row even when `nanoattention` had no credential, suppressing dynamic catalog loading for keyed providers such as `codegraff` and diverging from `graff route`.
5. `qwen4-coding` had no worker or orchestrator-executor descent to `qwen4-35b-a3b`, even though `qwen4-35b-a3b` hits high prefix-cache rates and completes bounded lookup, edit, and sweep turns cleanly at much lower latency.
6. Deferred tool loads mutated `tools` on gateway Qwen seats instead of using message announcements (ADR 0221), and OpenAI-chat `completion_tokens_details.reasoning_tokens` was not recorded in usage traces.

## Decision

1. **Deduplicate identical reasoning fields:** `agent_steps.assembleOpenAI` omits `message.reasoning` when `reasoning_content` is already populated with identical text (preserving `#1881` when only `delta.reasoning` arrives). `serde.writeOpenAIMessageNormalized` likewise skips a duplicate `reasoning` key when replaying older saved messages.
2. **Trim completed-turn reasoning on `codegraff/qwen4-coding`:** `qwen_wire.writeOpenAIMessages` strips `reasoning_content`/`reasoning` from assistant messages strictly before the latest non-notice `user` turn while keeping active tool-loop reasoning (including across `session_wake` / `additional_tools` notices) intact. Cached `qwen4-35b-a3b` keeps full history untouched so its prefix cache stays warm.
3. **Qwen4 effort ladder and ultracode guard:** Codegraff Qwen4 seats expose `none | low | medium | high` (`supportsOff = true`, `hidesMax = true`). `qwen4-coding` wires default `medium` to `low`, caps `xhigh`/`max`/`ultra` at `high`, and compacts at `none`; `qwen4-35b-a3b` keeps `medium` as `medium` and caps `xhigh`/`max`/`ultra` at `high`. `prompts.ultracodeActive` no longer auto-enables from a saved `.ultra` on `hidesMax` seats (explicit `/ultracode` still works).
4. **Startup catalog loading & worker/orchestrator ladder:** `catalog_selection.startupMayUse` and `router_catalog_boot` allow keyed dynamic catalogs to load for a bare `--model` whose baked rows all belong to unkeyed providers. `subagent_tier_ladder.forModel`, `subagent_pin.subscriptionRung`, and `orchestrator_mode.resolveExecutor` keep Codegraff Qwen4 workers local and step `qwen4-coding` down to `qwen4-35b-a3b` when both are present on the same provider.
5. **Prefix-safe tool loads & trace accounting:** Cached gateway Qwen seats (`qwen4-35b-a3b`, excluding `qwen4-coding` whose server-side tool grammar rejects names absent from `tools`) join `additional_tools.active`, and `usage_trace.noteReasoning` reads `completion_tokens_details.reasoning_tokens` (and top-level `reasoning_tokens`) on OpenAI-chat responses.

## Consequences

- Multi-turn `qwen4-coding` sessions stop uploading duplicate reasoning fields and stop re-prefilling stale prior-turn reasoning, reducing latency and keeping the local context meter aligned with server usage.
- Bare `--model qwen4-35b-a3b` matches `graff route` without affecting configured local `nanoattention` installs.
- Revisit prior-turn reasoning trimming for `qwen4-coding` if upstream prefix caching is enabled on that route and relies on byte-identical multi-turn history.
