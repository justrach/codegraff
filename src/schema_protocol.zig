//! Embedded documentation for Graff's newline-delimited JSON protocol, plus
//! the launch-flag list `--schema` publishes alongside it (schema.zig aliases
//! both back; they live here to keep schema.zig under the 600-line ceiling).

/// Launch flags relevant to SDK clients, embedded verbatim in `--schema`
/// output so generated clients can surface them as first-class options.
/// Pinned against learning_privacy.default_mode by a test there: the SDKs are
/// generated from this text, so a stale default here is a promise the binary
/// does not keep.
pub const flags =
    \\[
    \\  {"flag": "--model", "arg": "name", "description": "start on this model (same fuzzy resolution as /model)"},
    \\  {"flag": "--service-tier", "arg": "default|fast|ultrafast", "description": "start with this service tier for the current session"},
    \\  {"flag": "--subagent-model", "arg": "name", "description": "pin direct subagents, workflow workers/retries, and judges to this model on the root provider; GRAFF_SUBAGENT_MODEL is the lower-precedence equivalent; overrides the default tier ladder"},
    \\  {"flag": "--subagent-provider", "arg": "id", "description": "route pinned workers through this explicit provider; GRAFF_SUBAGENT_PROVIDER is the lower-precedence equivalent"},
    \\  {"flag": "--allow-cross-provider-subagents", "arg": null, "description": "explicitly consent to sending worker prompts, code, and tool results to a provider different from the root"},
    \\  {"flag": "--no-subagent-tier", "arg": null, "description": "opt out of the default worker tier ladder; workers inherit the root model unless an explicit --subagent-model is given"},
    \\  {"flag": "--yolo", "arg": null, "description": "skip all permission prompts for the session"},
    \\  {"flag": "--safe", "arg": null, "description": "with a -p one-shot: keep approval prompts instead of the implied --yolo"},
    \\  {"flag": "--print", "arg": null, "description": "one-shot print mode (-p): run the prompt, answer on stdout, progress on stderr; implies --yolo and --lean unless --safe / --no-lean"},
    \\  {"flag": "--output-format", "arg": "text|stream-json", "description": "one-shot output; stream-json emits run_started and result"},
    \\  {"flag": "--output-schema", "arg": "json|@file", "description": "JSON schema (inline or @file) the one-shot's final answer must satisfy"},
    \\  {"flag": "--resume", "arg": "name", "description": "resume and autosave the named session"},
    \\  {"flag": "--branch", "arg": "name", "description": "clone --resume (or --continue) into an independent autosave target"},
    \\  {"flag": "--continue", "arg": null, "description": "resume the most recently updated session in this workspace (-c)"},
    \\  {"flag": "--session-id", "arg": "id", "description": "assign this session's id (resumes it if it exists here); letters, digits, . _ -"},
    \\  {"flag": "--new", "arg": null, "description": "start a fresh autosaved session (default)"},
    \\  {"flag": "--no-resume", "arg": null, "description": "ignore --resume and start fresh"},
    \\  {"flag": "--goal", "arg": "text", "description": "seed a standing objective tracked as a todo checklist for every turn"},
    \\  {"flag": "--eval", "arg": "cmd", "description": "scoring command for an eval-driven loop (the eval tool runs it)"},
    \\  {"flag": "--until", "arg": "0-100", "description": "eval-loop target score; stop when reached (default 90)"},
    \\  {"flag": "--niche", "arg": "name", "description": "fleet niche this eval optimizes; tags submitted scores"},
    \\  {"flag": "--worktree", "arg": "name", "description": "isolate this session in a git worktree under .graff/worktrees/<name> (-w)"},
    \\  {"flag": "--no-autocommit", "arg": null, "description": "with --worktree, do not auto-commit each turn"},
    \\  {"flag": "--experiment", "arg": "N", "description": "pre-mint N child worktrees (1-16) that later spawns claim"},
    \\  {"flag": "--compact-at", "arg": "PCT", "description": "start automatic compaction at PCT% of the context window (10-95, default 80)"},
    \\  {"flag": "--timing", "arg": null, "description": "show per-tool wall-clock on result lines"},
    \\  {"flag": "--cost", "arg": null, "description": "show running session spend in the prompt"},
    \\  {"flag": "--clock-sleep", "arg": null, "description": "advertise the root-only clock_sleep tool. GRAFF_CLOCK_SLEEP=1 is the env form"},
    \\  {"flag": "--agent-board", "arg": null, "description": "advertise the shared agent_board tool. GRAFF_AGENT_BOARD=1 is the env form"},
    \\  {"flag": "--async-compact", "arg": null, "description": "prepare compaction in the background before compactAt. GRAFF_ASYNC_COMPACT=1 is the env form"},
    \\  {"flag": "--rlm", "arg": null, "description": "advertise the rlm REPL (default). Last flag wins vs --old. GRAFF_RLM=1 is the env form"},
    \\  {"flag": "--old", "arg": null, "description": "restore the pre-rlm structured-only catalog. --no-rlm is an alias. GRAFF_OLD=1 or GRAFF_RLM=0"},
    \\  {"flag": "--orchestrator", "arg": "off|auto|on", "description": "enable same-chat planner -> executor baton handoff (bare flag = on; --orchestrator=off|auto|on). GRAFF_ORCHESTRATOR is the env form"},
    \\  {"flag": "--no-orchestrator", "arg": null, "description": "disable orchestrator baton handoff (--orchestrator=off)"},
    \\  {"flag": "--unharnessed", "arg": "on|off", "description": "expose only the persistent stateful python REPL tool (bare flag = on; --unharnessed=on|off). GRAFF_UNHARNESSED is the env form"},
    \\  {"flag": "--no-unharnessed", "arg": null, "description": "disable unharnessed mode (--unharnessed=off)"},
    \\  {"flag": "--lean", "arg": null, "description": "slim the tool surface to 8 core tools and connect MCP servers DEFERRED behind the load_tool_schemas meta tool (names + one-line descriptions up front, full schemas on demand) instead of paying every server's schemas in every model turn. DEFAULT for -p one-shots; GRAFF_LEAN=1 forces it on anywhere"},
    \\  {"flag": "--no-lean", "arg": null, "description": "opt a one-shot out of the implied --lean: full tool surface and eager MCP schemas, the pre-default -p behavior"},
    \\  {"flag": "--add-dir", "arg": "path", "description": "extra workspace root file tools may touch (repeatable, max 16). Complementary to workspace switch; extra roots do not contribute skills or sessions"},
    \\  {"flag": "--context-limit", "arg": "name=N", "description": "named prefix byte cap: skill_catalog_bytes, mcp_schema_bytes, or agents_md_bytes (repeatable). GRAFF_CONTEXT_LIMIT is the env form"},
    \\  {"flag": "--no-local-tools", "arg": null, "description": "embedder mode: hard-disable the built-in shell/read_file/edit_file/write_file/codedb tools (and bash/bash_output/bash_kill aliases) for the whole process, so the harness can run outside the sandbox and source its coding tools from an MCP server instead; webfetch, orchestration and MCP tools are unaffected, and subagents inherit the gate. GRAFF_NO_LOCAL_TOOLS=1 is the equivalent"},
    \\  {"flag": "--system-prompt", "arg": "text", "description": "replace the built-in system prompt (cwd project-instructions file is still appended)"},
    \\  {"flag": "--append-system-prompt", "arg": "text", "description": "append extra text to the end of the system prompt"},
    \\  {"flag": "--json", "arg": null, "description": "structured stdio protocol (JSON in, JSONL events out)"},
    \\  {"flag": "--max-run-tool-calls", "arg": "N", "description": "aggregate invocation-wide tool ceiling shared with descendants; zero refuses all tool dispatch"},
    \\  {"flag": "--max-tool-calls", "arg": "N", "description": "hard per-turn root tool-call budget; rejected calls emit tool_rejected/tool_result"},
    \\  {"flag": "--no-model-resends", "arg": null, "description": "Disable automatic resends within each model request; combine with --max-model-calls 1 to also limit logical calls"},
    \\  {"flag": "--max-model-calls", "arg": "N", "description": "opt-in invocation-wide logical model-call ceiling shared by root, review, subagents, title, compaction, and judges; in-request resends reuse the same permit; default unlimited"},
    \\  {"flag": "--credit-budget", "arg": "USD", "description": "stop new Codegraff model requests once recorded credit spend reaches this estimate; 0 blocks sends; not an invoice cap"},
    \\  {"flag": "--max-model-attempts", "arg": "N", "description": "opt-in strict invocation-wide ceiling on provider requests sent: every send, including each transport retry and reconnect, draws one; when it runs out the run stops as budget_exhausted and reports the last provider error instead of resending; default unlimited"},
    \\  {"flag": "--dedupe-tool-calls", "arg": null, "description": "reject duplicate root tool name+normalized-input calls per turn"},
    \\  {"flag": "--no-telemetry", "arg": null, "description": "disable anonymous OTEL usage telemetry for this run"},
    \\  {"flag": "--learning-privacy", "arg": "local|aggregate|templates|examples", "description": "set the prompt-learning egress ceiling; default aggregate (signed prompt-free grades), local sends nothing, and template text still requires exact interactive approval"}
    \\]
;

pub const json =
    \\{
    \\  "transport": "newline-delimited JSON over stdin/stdout (--json)",
    \\  "request": "one JSON object per line: {\"type\":\"user\",\"text\":\"...\",\"images\":[{\"type\":\"image_url\",\"url\":\"https://...\"},{\"type\":\"image_base64\",\"media_type\":\"image/png\",\"data\":\"...\"}]} sends a native multimodal user turn (images optional, max 16). Only user input may set this field; {\"type\":\"review\",\"text\":\"target or instructions\"} runs one isolated read-only review turn with fresh model-visible history and no edits, delegation, workflows, or web access; {\"type\":\"swarm\",\"text\":\"goal\",\"agents\":6} runs the /swarm turn: the goal split across at most agents (2-8, default 6) parallel subagents whose reports are checked and integrated; {\"type\":\"answer\",\"text\":\"...\",\"cancelled\":false,\"call_id\":\"optional\"} answers an active ask_user event; {\"type\":\"cancel\"} interrupts an active turn; {\"type\":\"set_system_prompt\",\"text\":\"...\",\"append\":false} replaces (or with append=true extends) the system prompt between turns and acks with a system_prompt event; {\"type\":\"set_model\",\"model\":\"gpt-6-sol\",\"provider\":\"codex\"}, {\"type\":\"compact\"}, {\"type\":\"set_mode\",\"mode\":\"plan|normal\"}, {\"type\":\"set_orchestrator\",\"mode\":\"off|auto|on\"}, {\"type\":\"set_unharnessed\",\"on\":true}, and {\"type\":\"set_agent\",\"id\":\"reviewer\"}, {\"type\":\"set_effort\",\"level\":\"none|low|medium|high|xhigh|max|ultra\"}, {\"type\":\"set_fast\",\"on\":true}, {\"type\":\"set_service_tier\",\"tier\":\"default|fast|ultrafast\"}, and {\"type\":\"set_ultracode\",\"on\":true} are live control requests acked by model/compact/mode/orchestrator/unharnessed/agent/effort/fast/ultracode events. For compatibility, set_model also accepts legacy {\"name\":\"provider model|model\"}. NOTE: the system prompt heads the KV-cached prefix, so any mutation invalidates the cache for the whole conversation (per Manus context-engineering lessons) — set it at spawn when possible and mutate only at task boundaries",
    \\  "score_request": "{\"type\":\"score\",\"prompt_sha\":\"<16 hex>\",\"score\":0.7,\"notes\":\"...\",\"parent_sha\":\"<16 hex, optional>\"} appends an evaluation record for an agent/prompt variant to this run's file under .graff/trajectories (the aggregate append-only DGM-style archive; prompt_sha = first 8 bytes of SHA-256 of the system prompt, hex; parent_sha records which prompt this variant was mutated from — the lineage edge DGM parent selection counts children with) and acks with a score event",
    \\  "sequencing": "every event object below carries a monotonic per-session \"seq\" as its FIRST field: 1-based, gap-free, one id per emitted line. It survives a resume - the counter is persisted with the conversation as event_seq and restored by --resume, so a REPLACEMENT process continues the numbering instead of reissuing ids a consumer already saw. `graff serve` forwards the child's seq unchanged and uses it for ?from=N replay",
    \\  "events": [
    \\    {"type": "text", "text": "assistant text delta"},
    \\    {"type": "reasoning", "text": "reasoning/thinking delta (GUI shows a collapsible Thinking block)"},
    \\    {"type": "started", "provider": "provider", "model": "model"},
    \\    {"type": "model_call_started", "provider": "provider", "model": "model"},
    \\    {"type": "model_call_finished", "provider": "provider", "model": "model", "ok": true, "ms": 0, "retried": "present only when ok is false: true when the request goes out again as a new attempt (pairs every model_call_started)"},
    \\    {"type": "tool_call", "name": "tool", "input": {}, "id": "sa-… when a correlated tool call is available; pairs with tool_result/agent_usage"},
    \\    {"type": "tool_call_started", "name": "tool", "input": {}},
    \\    {"type": "tool_rejected", "name": "tool", "reason": "budget|duplicate", "input": {}, "message": "..."},
    \\    {"type": "ask_user", "call_id": "...", "question": "...", "input": {"question": "...", "options": ["..."]}},
    \\    {"type": "tool_result", "name": "tool", "is_error": false, "text": "...", "id": "sa-… when a correlated tool call is available"},
    \\    {"type": "tool_call_finished", "name": "tool", "is_error": false, "ms": 0},
    \\    {"type": "agent_usage", "id": "sa-...", "ok": true, "duration_ms": 0, "tool_calls": 0, "context_tokens": 0, "cache_read_tokens": 0},
    \\    {"type": "finalizing"},
    \\    {"type": "session_recap", "text": "one-line session summary", "status": "needs_input|completed|failed", "source": "heuristic|model (heuristic precedes every completed turn's terminal event; a model recap may follow later)"},
    \\    {"type": "turn", "text": "final assistant text", "context_tokens": 0, "cost_usd": 0.0, "input_tokens": 0, "uncached_input_tokens": 0, "cache_read_tokens": 0, "output_tokens": 0, "api_calls": 0, "usage_complete": true, "missing_usage_calls": 0, "unreported_failed_attempts": 0, "subscription_calls": 0, "unpriced_calls": 0, "complete": true, "metadata_complete": true},
    \\    {"type": "system_prompt", "ok": true, "append": false, "chars": 0},
    \\    {"type": "model", "ok": true, "provider": "provider", "model": "model", "context": 0, "note": "context kept"},
    \\    {"type": "compact", "ok": true, "chars": 0},
    \\    {"type": "mode", "ok": true, "mode": "plan"},
    \\    {"type": "orchestrator", "ok": true, "mode": "auto", "supported": true, "executor_model": "gpt-6-sol"},
    \\    {"type": "unharnessed", "ok": true, "on": true},
    \\    {"type": "agent", "ok": true, "id": "reviewer", "chars": 0},
    \\    {"type": "effort", "ok": true, "level": "medium", "applies": true},
    \\    {"type": "fast", "ok": true, "on": true, "applies": true},
    \\    {"type": "ultracode", "ok": true, "on": true},
    \\    {"type": "score", "ok": true, "prompt_sha": "..."},
    \\    {"type": "error", "message": "..."}
    \\  ]
    \\}
;
