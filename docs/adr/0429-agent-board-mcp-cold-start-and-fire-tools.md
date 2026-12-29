# 0429: Opt-in `agent_board`, MCP cold-start optimizations, and direct Fire tools

Status: accepted

## Context

Two bottlenecks showed up together in engine startup and multi-agent coordination:

1. **Always-on peer messaging overhead:** Every root session unconditionally opened an Accord Unix listener socket, swept sibling sockets, carried peer inbox/room cursors through session serialization and compaction, and loaded `peer_message` schema and prompt guidance even when a single session ran alone.
2. **Cold MCP server startup:** Cached MCP tool listings lived in a single shared JSON file rewritten on every server refresh, stdio cache misses read the cache twice and probed legacy servers with `server/discover`, HTTP MCP clients rescanned system CA certificates instead of reusing the prewarmed bundle, and waking a dormant stdio server went through a CLI subprocess instead of dialing a shared broker socket directly.

## Decision

1. **MCP cold-start optimizations**
   - Store per-server MCP tool-list cache entries as atomic shards keyed by Wyhash (`mcp-cache/<hash>.json`), falling back to the legacy combined file via streaming JSON extraction when a shard is absent, and deleting both on `forget`.
   - Clone the prewarmed process HTTP CA bundle (`http_warm.seedClientCa`) into new HTTP MCP clients under the shared read-write lock instead of rescanning system trust stores.
   - Return cache-lookup era metadata from `dormantFromCacheWithEra` so stdio misses reuse the single cache read and skip `server/discover` when the cached entry is already known to be legacy.
   - Connect shared stdio MCP servers directly over a Unix domain socket transport (`mcp_stream.zig` + `mcp_share.zig`) with stepped connect backoff (`2 / 5 / 20 / 50 ms`) and a 600 s default broker idle TTL (`GRAFF_MCP_SHARED_IDLE_S`).
   - Isolate concurrent wake allocations in per-wake `WakeArena` instances and allow speculative background wakes (`mcp_wake.zig`) joined on registry teardown.

2. **Retire legacy peer messaging and add opt-in `agent_board`**
   - Remove the always-on `peer_message` / `daddy` / `presence_accord` / `presence_chan` / `session_peer` stack, `/tell`, `/daddy`, `/peek`, the `graff peer` subcommand, and the `accord` module dependency from `build.zig`.
   - Keep lightweight worktree presence and collision detection (`startup_claim`, `worktree_lease`, stripped `presence.zig`), `acp_room.zig`, and `artifact_claim.zig`.
   - Extract root busy/settled/waiting-for-input latches into `turn_idle.zig`, and preserve legacy saved-session prefix recognition in `session_wake.zig` so historical transcripts still load and compact cleanly.
   - Keep `graff/agents` inspection (`list`, `children`, `activity`, `cancel`, `steer`) returning empty `messages`; return JSON-RPC `-32601` for legacy `action="send"`.
   - Add an opt-in `agent_board` tool (off by default; enabled via `--agent-board`, `GRAFF_AGENT_BOARD=1`, or `.harness/settings.json` `"agent_board": true`). When off, it performs zero startup I/O, adds zero prompt/tool tokens, and runs zero step-boundary hooks. When enabled, it backs `list`, `post`, `read`, `search`, `subscribe`, `unsubscribe` with a pure-Zig `flock`-guarded JSONL store under the repository's common `.graff/board` directory (or home-scoped board hash), delegates `claim` / `release` / `handoff` / `status` to `artifact_claim.zig`, and surfaces subscribed updates strictly as advisory notices on active turns without waking idle roots.
   - Keep `agent_board` outside the 64-cell `tool_catalog` cube (matching other opt-in overlays), remove `peer_message` from `ToolCatalog.lean`, `spec/ref/tool_catalog.py`, and `spec/kernels/tool_catalog.json`, and remove peer-mail wake rules from `PeerAcp.lean` while preserving ACP terminal-update theorems.

3. **Direct Fire tool availability and read-only approvals**
   - When `GRAFF_FIRE_TOOLS` matches the exact expected verified path for the embedded bundle (`fire_install.expectedPath`), re-verify and activate it instead of treating an inherited path as an opt-out; arbitrary overrides and `GRAFF_FIRE_TOOLS=0` remain opt-outs.
   - Keep read-only direct Fire tools (`fgrep`, `ffd`, `fdu`, `fjq`) available and advertised in plan mode, Orchestrator Phase 1, `--lean` one-shots, and subagents, while keeping `fawk` restricted to unrestricted root sessions.
   - Validate read-only Fire calls directly from their structured `args` array (rejecting `--pre` on `fgrep` and `-x`/`--exec`/`--exec-batch` on `ffd`) so in-cwd searches with regex `|` or quoted strings auto-approve without shell-parsing ambiguity, and external paths follow the existing read-only approval flow.
   - Invalidate root tool catalogs when `/plan` toggles so `fawk` appears and disappears cleanly.

## Consequences

- Default sessions pay zero Accord socket setup, zero peer-inbox cursor persistence, and zero `peer_message` tool tokens, while keeping worktree collision warnings and repository-scoped artifact claims intact.
- Multi-agent sessions that opt in via `--agent-board` share durable threaded coordination across root, subagents, and sibling sessions on both REPL and ACP without unsolicited idle wakeups.
- Cold MCP server discovery and wake paths avoid duplicate cache reads, system CA rescans, legacy probes, and extra CLI wrapper processes.
- Revisiting default-on coordination would require demonstrating zero idle-session cost and preserving the pull-only non-waking contract.
