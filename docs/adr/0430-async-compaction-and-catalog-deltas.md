# 0430: Preemptive background compaction and cache-friendly catalog deltas

## Context

Synchronous compaction stalls the active turn once occupancy reaches `compactAt()`. Meanwhile, mid-session MCP changes (`notifications/tools/list_changed`, deferred joins, namespace withdrawals and restores) and skill changes can either stay hidden until restart or rewrite the `tools` array / system prompt prefix and invalidate provider prompt caches.

## Decision

### 1. Opt-in preemptive background compaction (`async_compact.zig`)

- Enabled via `--async-compact`, `GRAFF_ASYNC_COMPACT=1`, or `.harness/settings.json` `"async_compaction": true` (default off; root-only). Trigger percent defaults to `85`% of `compactAt()` (`GRAFF_ASYNC_COMPACT_PCT` / `"async_compaction_pct"`, clamped `50..98`).
- `maybeStart()` builds the complete HTTP request synchronously on the owner thread from an isolated stack copy of `Agent`, spawns a worker thread that performs the HTTP call and parses strictly into its own allocations (never mutating live `Agent` state), and stores raw result bytes keyed by `Agent` pointer without adding fields to `Agent`.
- Provider-specific cache-preserving modes:
  - `.standalone_responses`: `openai` / `codegraff` GPT-5.6+ `/responses/compact` (or `serverCompactUrl()`), never touching `codex_ws`.
  - `.instream_responses`: `codex` / `chatgpt-new` stateless HTTP SSE POST (`store: false`, no `previous_response_id`, identical prefix, `tool_choice: "none"`, `compact_threshold: 1000`).
  - `.fork_summary`: Anthropic Claude API and OpenAI Chat routes with `cache_fork` active. `serde.writeAnthropicMessages` suppresses `cache_control` on the appended synthetic summary message while keeping the live conversation breakpoints; OpenAI Chat keeps session reasoning effort via `async_compact.keepPrefixEffort()`.
  - `.plain_summary`: xAI Responses `.local` (keeping session effort and prefix), Google Interactions (stateless), and non-Claude Anthropic (no cache breakpoints).
- `tryAdopt()` validates `history_rewrites`, provider identity, snapshot fingerprint, pin state, and delta-tail pairing before installing atomically with any concurrent delta tail preserved. Stale/invalid jobs are discarded cleanly so synchronous compaction remains the fallback.

### 2. Cache-friendly MCP and skill catalog deltas (`catalog_deltas.zig`, `skill_deltas.zig`)

- Once the root session sends its first model request with `g_stable_catalog` enabled, `catalog_deltas.pinAfterRequest()` freezes `load_tool_schemas`'s description and records the live MCP tool snapshot.
- Subsequent joins, `notifications/tools/list_changed` refreshes, namespace withdrawals, and unchanged restores emit compact `<context key="mcp/catalog_delta">` notices via `hot_context.retyped` instead of rebuilding `tools`. Modified or removed tools evict their cached entry via `mcp_schema_gate.evict`, and `additional_tools.sync` re-announces updated tool JSON when its latest definition changed.
- `skill_deltas.zig` emits compact `<context key="core/skills_delta">` notices when skill directory signatures or `/skills add|remove` change without mutating `skill_docs.g_skills`, bounded by a cumulative byte budget per compaction epoch.
- Companion opt-in controls: `GRAFF_OMIT_SKILL_DESCRIPTIONS=1` / `"omit_skill_descriptions": true` omits descriptions in catalogs and deltas; `GRAFF_PATHLESS_HOST_SKILLS=1` / `"pathless_host_skills": true` omits host filesystem paths from `skill` load footers and deltas.
- On compaction (`hot_context.afterCompact`), both modules unpin/reset their budgets and fold the live MCP and skill inventory into the fresh prefix.
- Opt-outs: `GRAFF_CATALOG_DELTAS=0` disables both delta paths; `GRAFF_SKILL_CATALOG_DELTAS=0` disables skill deltas only.

## Consequences

- Active turns avoid blocking on compaction when occupancy grows smoothly between `trigger_pct` and `compactAt()`, while keeping full prompt-cache alignment across Anthropic, OpenAI Chat, OpenAI Responses, Codex, and xAI.
- Mid-session MCP tool changes and skill edits reach the model with zero `tools` or system-prefix busts on both REPL and ACP.
- Adds one optional background thread per root compaction prewarm (cancelled and joined on teardown, `/new`, `/clear`, provider switches, and history rewrites).
