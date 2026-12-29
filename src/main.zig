//! Agentic loop: native/MCP tools, parallel agents, compaction, and local traces.
const std = @import("std");
const Io = std.Io;
const http_client = @import("http_client.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const mcp = @import("mcp.zig");
const mainloop = @import("mainloop.zig");
const builtin = @import("builtin");
const agent_table = @import("agent_table.zig");
const agent_argstream = @import("agent_argstream.zig");
const agent_render = @import("agent_render.zig");
const agent_steps = @import("agent_steps.zig");
const agent_compact = @import("agent_compact.zig");
const agent_compact_test = @import("agent_compact_test.zig");
const agent_ws_test = @import("agent_ws_test.zig");
const run_budget_mod = @import("run_budget.zig");
const agent_tools = @import("agent_tools.zig");
const agent_request = @import("agent_request.zig");
const agent_interrupt = @import("agent_interrupt.zig");
const agent_stream = @import("agent_stream.zig");
pub const anthropic_version = "2023-06-01";
pub const max_tokens = 16000;
pub const mcp_config_path = ".mcp.json";
// style is a live pointer-alias into ansi.style; main flips it to Style.ansi at startup once stdout is confirmed a color-capable TTY.
const ansi = @import("ansi.zig");
pub var use_color = false; // stdout is a TTY and NO_COLOR unset → enables color + markdown
// Optional displays toggled by CLI flags (--timing, --cost).
pub var show_timing = false;
pub var show_cost = false;
pub var json_mode = false; // --json: structured JSONL events on stdout instead of human text
pub var g_codex_ws = true; // root Codex turns use the WebSocket transport (Responses API over wss) with SSE fallback; GRAFF_CODEX_WS=off|0 forces SSE
pub var g_http2 = true; // HTTPS SSE prefers http-zig HTTP/2; GRAFF_HTTP2=off|0 forces HTTP/1.1
pub var g_clock_sleep: bool = false; // #225: root-only clock_sleep meta tool, off by default; --clock-sleep / GRAFF_CLOCK_SLEEP=1 turns it on (gates advertising in renderRootTools, mirrors g_codex_ws)
pub var g_force_stall_once: bool = false; // #134 test seam (GRAFF_FORCE_STALL_ONCE=1): the next live turn returns error.StreamStalled — proves the stall path is never labeled a user Esc
pub var g_force_drop_once: bool = false; // #132/#133 test seam (GRAFF_FORCE_DROP_ONCE=1): the next live turn returns error.StreamDropped
pub var g_force_stall_always: bool = false; // #56 test seam (GRAFF_FORCE_STALL_ALWAYS=1): EVERY live attempt stalls, so the reconnect budget exhausts and the turn ends as a stall — exercises the give-up path offline
pub var g_force_drop_always: bool = false; // #56 test seam (GRAFF_FORCE_DROP_ALWAYS=1): EVERY live attempt drops
pub var max_tool_calls: ?u64 = null; // --max-tool-calls: hard per-turn root tool budget
pub var max_model_calls: u64 = run_budget_mod.default_max_model_calls; // invocation-wide, shared by root/children/title/judges; 0 = unlimited (default)
pub var dedupe_tool_calls = false; // --dedupe-tool-calls: reject duplicate root calls in a turn
pub var plan_mode = false; // /plan: read-only — mutating tools are denied, the model proposes
pub var unattended = false; // -p one-shot and `graff acp`: no terminal (no line prompt, paint or yield); approvals go to root.permission when bound (ADR 0375)
const pricing = @import("pricing.zig"); // model pricing/catalog + session cost tally
const models_cache = @import("models_cache.zig"); // graff models [refresh]: models.dev metadata cache + runtime overlay
const command_catalog = @import("command_catalog.zig");
const util = @import("util.zig"); // shared JSON ObjectMap getters (strFieldObj/intFieldObj)
const learn_store = @import("learn_store.zig");
const learn_eval = @import("learn_eval.zig");
const learn_cli = @import("learn_cli.zig");
test {
    _ = .{ @import("http2_buffered.zig"), @import("clipboard_native.zig"), @import("clipboard_edge_tests.zig"), @import("clipboard_failure_tests.zig"), @import("process_runner_clipboard_tests.zig") };
    _ = .{ @import("server_orphan.zig"), @import("term_sender.zig"), @import("linux_landlock.zig"), @import("console.zig"), @import("console_bytes.zig"), @import("console_tests.zig"), @import("console_cursor_tests.zig") };
    _ = .{ @import("repo_transaction.zig"), @import("compact_send_gate.zig"), @import("agent_request_budget.zig") };
    _ = .{ @import("pr_command.zig"), @import("pr_evidence.zig"), @import("artifact_repository.zig"), @import("artifact_claim_ledger.zig"), @import("artifact_claim_store.zig"), @import("artifact_claim_stale.zig"), @import("artifact_claim_unresolved.zig"), @import("artifact_claim_inventory.zig") };
    _ = .{ @import("argstream_citation_tests.zig"), @import("acp_reauth_tests.zig"), @import("auth_recovery.zig") }; // unit_tests' root is main.zig only, so reference every split-out module or its tests silently never run
    _ = pricing;
    _ = models_cache;
    _ = .{ ansi, @import("agent_markdown_inline.zig"), @import("terminal_workers_tests.zig") };
    _ = serve;
    _ = .{ @import("json_inbox.zig"), @import("acp_inbox.zig"), @import("cite_markup.zig"), @import("server_diagnostics.zig"), @import("server_discovery.zig"), @import("job_browser_guard.zig"), @import("preview_consumers.zig"), @import("preview_consumers_tests.zig"), @import("plan_usage.zig"), @import("server_port.zig"), @import("job_registry_stop_tests.zig"), @import("job_orphan_preview.zig"), @import("acp_handshake_log.zig") };
    _ = util;
    _ = learn_store;
    _ = learn_eval;
    _ = learn_cli;
    _ = oauth;
    _ = anim;
    _ = approvals_mod;
    _ = hooks;
    _ = schema;
    _ = fleet;
    _ = messages_mod;
    _ = http;
    _ = terminal;
    _ = scoring;
    _ = telemetry;
    _ = trace;
    _ = cards;
    _ = jobs;
    _ = title_mod;
    _ = serde;
    _ = mcp_cli;
    _ = @import("adopt.zig");
    _ = .{ @import("adopt_sessions_tests.zig"), @import("agent_compat_tests.zig") };
    _ = cli;
    _ = @import("version_status.zig");
    _ = prompts;
    _ = .{ session, @import("subagent_spawn_job.zig"), @import("operation_journal.zig"), @import("operation_replay.zig"), @import("operation_recovery.zig"), @import("failure_cycle.zig"), @import("task_health.zig"), @import("live_control.zig") };
    _ = keys_cli;
    _ = repl_glue;
    _ = vision;
    _ = providers;
    _ = pickers;
    _ = skills;
    _ = input_util;
    _ = readline_mod;
    _ = tools_mod;
    _ = subagent;
    _ = workflow;
    _ = exec;
    _ = commands_session;
    _ = commands_model;
    _ = commands_misc;
    _ = @import("doctor.zig");
    _ = @import("doctor_live.zig");
    _ = agent_table;
    _ = agent_argstream;
    _ = agent_render;
    _ = agent_steps;
    _ = agent_compact;
    _ = agent_compact_test;
    _ = agent_ws_test;
    _ = agent_tools;
    _ = agent_request;
    _ = agent_interrupt;
    _ = agent_stream;
    _ = mainloop;
    _ = args;
    _ = startup;
    _ = @import("startup_keys.zig");
    _ = startup_timing;
    _ = session_start;
    _ = session_run;
    _ = @import("obs_cost_test.zig");
    _ = @import("external_tui.zig");
    _ = provider_mod;
    _ = .{ @import("named_work.zig"), @import("task_intent.zig"), @import("update_check_cache.zig"), @import("auto_update.zig") };
}
const prompts = @import("prompts.zig");
const schema = @import("schema.zig");
const provider_mod = @import("provider.zig"); // The provider/keys core (ProviderSpec/provider_specs, Provider, Keys) lives in provider.zig; provider_specs/Keys stay local aliases for main()'s credential setup and tests.
const provider_specs = provider_mod.provider_specs;
pub const Keys = provider_mod.Keys;
// Approvals (command/tool approval gate) + confinedPath/noSymlinkEscape live in approvals.zig; main() constructs one directly for the session.
const approvals_mod = @import("approvals.zig");
const Approvals = approvals_mod.Approvals;
// Operational tracing, per-run behavioral traces, and run-scoped DGM
// trajectory files live in trace.zig.
const trace = @import("trace.zig");
const Tracer = trace.Tracer;
const BehaviorTrace = trace.BehaviorTrace;
const behavior_trace = @import("behavior_trace.zig");
const behavior_upload = @import("behavior_upload.zig");
const learning_privacy = @import("learning_privacy.zig");
const Trajectory = trace.Trajectory;
const behavior_dir = trace.behavior_dir;
const trajectory_path = trace.trajectory_path;
const trace_path = trace.trace_path;
// Agent types / MAP-Elites fleet.
const fleet = @import("fleet.zig");
const joinElites = fleet.joinElites;
const scoring = @import("scoring.zig");
const cards = @import("cards.zig");
const telemetry = @import("telemetry.zig");
/// Fleet master switch; learning privacy is the independent default-local egress gate.
/// General usage telemetry is separate (GRAFF_NO_TELEMETRY).
pub var g_fleet: bool = true;
const unixMs = util.unixMs;
/// Reasoning depth for codex/responses (OpenAI Responses `reasoning.effort`).
pub const ReasoningEffort = enum { low, medium, high, xhigh, max, ultra, none };
pub const repl_commands = command_catalog.names;
// Lifecycle hooks (Hook/Hooks config types + settings loader + per-hook subprocess runner) live in hooks.zig; g_hooks below, dispatch, and the codedb-guard cache stay here.
const hooks = @import("hooks.zig");
pub var g_hooks: hooks.Hooks = .{};
/// Built-in codedb guard (issue #626): blocks a bash command that scans/reads a concrete source file, redirecting to the codedb tool instead —
/// without this, agents reflexively grep/cat and never touch the structural tools. Off when GRAFF_NO_CODEDB_GUARD is set; the tri-state cache
/// records whether `codedb` is actually on PATH (no redirect if it isn't).
pub var g_codedb_guard = true;
pub var g_codedb_present: ?bool = null;
// Codex-style optional skills / companion-server subsystem lives in skills.zig (companionRoute/companionNativeFallback stay in tools.zig); g_path_env/g_skill_disabled/g_companion_disabled stay pub var here, read/written live via main_mod.g_x.
const skills = @import("skills.zig");
const skills_registry = skills.skills_registry;
const companion_servers = skills.companion_servers;
const mcpServerConnected = skills.mcpServerConnected;
const probeLicensed = session_start.probeLicensedPinningEager; // probe + pin: a licensed suite's guard FORCES its tools, so its schemas ride the first catalog — deferral was a measured ~2 discovery round-trips per task
/// PATH captured at startup for skill detection (PATH won't change mid-run).
pub var g_path_env: []const u8 = "";
/// Human-facing current workspace folder shown in the REPL prompt.
pub var g_cwd_display: []const u8 = ".";
pub var g_worktree_branch: ?[]const u8 = null; // -w: the worktree's scratch branch; non-null = auto-commit each turn's edits to it
pub var g_worktree_autocommit: bool = true; // --no-autocommit turns off the per-turn checkpoint commits
/// #124: allocator-level leak telemetry (GRAFF_MEM_DEBUG=1): the process-lifetime
/// session arena, queryable at turn boundaries so a per-turn `mem` event can
/// report its capacity next to the scratch arena's.
pub var g_session_arena: ?*std.heap.ArenaAllocator = null;
pub var g_mem_debug: bool = false;
pub var g_no_browser: bool = false; // GRAFF_NO_BROWSER=1: headless/SSH, /images just lists the URLs
/// Short task label for terminal/TUI headers (mirrors the GUI's first-prompt fallback: the user's first message as a compact tab/session title).
// Session-title + header rendering + provider-response text parsers live in title.zig.
const title_mod = @import("title.zig");
/// Opaque context handed to repl.run so the REPL can run a real agent turn — reuses the root agent's tool set, MCP registry, and system prompt
/// (built in main()); no harness internals leak into repl.zig, it only sees a callback.
// The `graff repl` bridge, steering-note assembly, steering queue drain, and /effort /fast /ultracode persistence live in repl_glue.zig. SteerEntry
// is read from here; the mutable steer/thinking globals stay here, read/written live via `main_mod.g_x` (never aliased — they're `var`s).
const repl_glue = @import("repl_glue.zig");
const fallback_config = @import("fallback_config.zig");
/// Per-skill user opt-out, persisted under "skills" in .harness/settings.json. A disabled skill is treated as not installed
/// anywhere — no system-prompt note, /skills shows it disabled, and webfetch never shells out to it, even when its binaries are on PATH.
pub var g_skill_disabled: [skills_registry.len]bool = @splat(false);
/// Same opt-out, for the metered companion MCP servers (codedb-pro) — they live in companion_servers, NOT skills_registry, so need their own flags.
pub var g_companion_disabled: [companion_servers.len]bool = @splat(false);
/// True when `codedb-pro probe` exits 0 (paid + usable); set once at startup after the companion connects, selecting the licensed vs conservative note.
pub var g_codedbpro_licensed: bool = false; // pub: codedbpro_report's native-tool gate consults it per call
// Thinking animations: spinner animations + color themes (+ settings persistence) live in anim.zig; spinner consumers (Agent.spinnerTask, /animation, /theme) stay here.
const anim = @import("anim.zig");
// Steering (Codex-style): bytes typed while a turn streams are captured (not discarded), echoed live in dim emerald, and queued to run next on Enter —
// follow-ups queue without waiting for the turn to finish. TTY-only (raw-stdin esc-watch is off in --json/GUI mode); watchdog/select arms may
// drain/echo stdin while the stream reader is blocked. g_steer_visible: spinner hops up one line (#845).
pub var g_steer_buf: std.ArrayList(u8) = .empty; // in-progress line (page-alloc)
const SteerEntry = repl_glue.SteerEntry; // struct { text: []const u8, force: bool }
pub var g_steer_queue: std.ArrayList(SteerEntry) = .empty; // completed lines
pub var g_steer_echoed = false; // "↳ steer ›" prefix shown for the current line
pub var g_steer_visible: std.atomic.Value(bool) = .init(false); // visible live steering row; spinner draws on the line above
pub var g_steer_lock: std.atomic.Value(bool) = .init(false); // spin-guards g_steer_queue/g_steer_buf mutations across concurrent drainers (main reader + pool esc-watch/watchdog arms) so one submit never flushes as N entries (#129); acquire via repl_glue.steerLock
pub var g_out: ?*Io.Writer = null; // the root's stdout writer (set in main); only the root's turn writes it, other threads go through console.zig (ADR 0388)
pub var g_gui_mu: Io.Mutex = .init; // serializes --json stdout across pool-thread subagent emits (guiEmit + printDelta)
pub var g_force_interrupt: std.atomic.Value(bool) = .init(false); // Force-prompt path caused the last interrupt (Ctrl-F/double-enter).
pub var g_thinking_fold_request: std.atomic.Value(bool) = .init(false); // Ctrl-T in escPressed → fold/unfold the live Thinking block (#92)
pub var g_thinking_open: std.atomic.Value(bool) = .init(false); // a live Thinking block is on screen (gates the mouse-click fold, #92)
pub var g_5xx_body_buf: [600]u8 = undefined; // snippet of the last 5xx/429 error body
pub var g_5xx_body_len: usize = 0; // 0 = no body captured
// fillCompletions/wrapAt/LineRender/parseDsrCol live in input_util.zig.
// Terminal primitives (Windows console shim + cross-platform raw-mode tty layer + size/poll/row-count helpers) live in term.zig; tty is aliased back so call sites stay unqualified.
const terminal = @import("term.zig");
const tty = terminal.tty;
// The rest of the line editor's input helpers live in input_util.zig; readLine()/HistoryNav live in readline.zig. binaryFileExt is aliased back for a read_file guard below.
const input_util = @import("input_util.zig");
const readline_mod = @import("readline.zig");
// Session persistence (last model, input history) + the wire-format message serializers live in serde.zig (std-only leaf).
const serde = @import("serde.zig");
const loadHistory = serde.loadHistory;
const saveHistory = serde.saveHistory;
pub const harness_version: []const u8 = @import("build_options").version;
/// OTLP endpoint baked into release builds (-Dtelemetry-endpoint); "" in dev builds means telemetry stays off unless an env var configures it.
/// Used as the lowest-precedence telemetry endpoint, below env overrides and opt-out.
const default_telemetry_endpoint: []const u8 = @import("build_options").telemetry_endpoint;
// `graff update` (release check + install.sh delegation) + --version/--help text live in cli.zig.
const cli = @import("cli.zig");
// CLI flag parsing (the Flags struct) lives in args.zig; main() calls args.parse once and reads flags.<name> throughout.
const args = @import("args.zig");
const startup = @import("startup.zig");
const startup_timing = @import("startup_timing.zig"); // .shutdown_trace re-exports #364's teardown-phase stamps (this file is at the 600-line cap and cannot spare an import line)
const session_start = @import("session_start.zig");
const session_run = @import("session_run.zig");
pub fn main(init: std.process.Init) !void {
    if (try @import("operation_replay.zig").maybeRun(init)) return;
    if (comptime !@import("build_options").minimal) if (try @import("roster_grid_cli.zig").maybeRun(init)) return;
    if ((comptime @import("build_options").acp) and init.environ_map.get("GRAFF_AGENT_OBSERVER") != null) return @import("acp_agents.zig").run(init);
    if (try @import("external_tui.zig").maybeRun(init)) return;
    @import("worker_policy.zig").active = @import("worker_policy.zig").Policy.parse(init.environ_map.get("GRAFF_WORKER_POLICY")) orelse std.process.fatal("invalid GRAFF_WORKER_POLICY: use native-v1, batch-v1 or context-v1", .{});
    var boot: @import("acp_early.zig").Boot = .{ .inner = startup_timing.Tracker.init(startup_timing.shutdown_trace.arm(init.io, init.environ_map), init.environ_map.get("GRAFF_BOOT_DEBUG") != null) }; // #364: arm() passes io through, so the teardown below stamps phases without a line of its own; every mark is also an ACP early-initialize check
    const gpa = init.gpa;
    const io = init.io;
    defer @import("session_writer.zig").stop();
    const arena = init.arena.allocator();
    std.process.raiseFileDescriptorLimit();
    @import("term_sender.zig").install(); // a SIGTERM names its sender on stderr
    try @import("operation_journal.zig").configure(init);
    defer @import("operation_journal.zig").close(io);
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    var session_state = std.heap.ArenaAllocator.init(gpa);
    defer session_state.deinit();
    defer hooks.deinitCodedbCache(gpa, startup_timing.shutdown_trace.at(io, "codedb-cache + arena (last)"));
    g_session_arena = &session_state;
    g_mem_debug = init.environ_map.get("GRAFF_MEM_DEBUG") != null;
    g_no_browser = init.environ_map.get("GRAFF_NO_BROWSER") != null;
    // Windows: VT + UTF-8 (CP 65001) so color/cursor work and box-drawing is not CP437 (#607).
    if (builtin.os.tag == .windows) tty.enableVtOutput();
    // Environment supplies the default; an explicit CLI flag parsed below has
    // the usual higher precedence for this invocation.
    if (init.environ_map.get("GRAFF_MAX_MODEL_CALLS")) |raw| {
        max_model_calls = std.fmt.parseInt(u64, raw, 10) catch
            std.process.fatal("GRAFF_MAX_MODEL_CALLS needs a non-negative integer, got '{s}'", .{raw});
    }
    // CLI flags: the Flags struct + parsing loop live in args.zig; downstream code reads flags.<name> in place of ~27 locals this block used to declare.
    var flags = try args.parse(init);
    learning_privacy.init(flags.learning_privacy_flag, init.environ_map.get("GRAFF_LEARNING_PRIVACY"));
    var invocation_budget: run_budget_mod.RunBudget = .{ .max_model_calls = max_model_calls, .max_model_attempts = run_budget_mod.cli_max_model_attempts, .max_tool_calls = run_budget_mod.cli_max_tool_calls };
    boot.mark(init.io, .args);
    // GRAFF_CODEX_URL: set before subcommands and resolveKeys; env slices are process-lifetime.
    if (init.environ_map.get("GRAFF_CODEX_URL")) |cu| {
        if (cu.len > 0) provider_mod.g_codex_url_override = cu;
    }
    if (init.environ_map.get("GRAFF_NANOATTENTION_URL")) |url| if (url.len > 0 and !@import("provider_nanoattention.zig").configureUrl(url)) std.process.fatal("GRAFF_NANOATTENTION_URL must be an HTTP loopback /v1/chat/completions URL with an explicit nonzero port", .{});
    // --help / --version: handled before any subcommand dispatch, so `harness login --help` prints usage instead of starting an OAuth flow.
    if (try startup.runSubcommand(io, gpa, arena, init, flags)) return;
    // Credentials/model (env > on-disk logins > `harness key set` store; then --model or the last-saved model): startup.zig resolveKeys().
    const resolved_keys = (try startup.resolveKeysOrRunAcpPreAuth(io, gpa, arena, init, flags)) orelse return;
    boot.mark(io, .credentials);
    var keys = resolved_keys.keys;
    const default_provider = resolved_keys.default_provider;
    const subagent_provider = startup.resolveSubagentProvider(keys, default_provider, flags.subagent_provider_flag orelse init.environ_map.get("GRAFF_SUBAGENT_PROVIDER"), flags.subagent_model_flag orelse init.environ_map.get("GRAFF_SUBAGENT_MODEL"), flags.allow_cross_provider_subagents_flag, flags.no_subagent_tier_flag);
    const stale_saved_model = resolved_keys.stale_saved_model;
    const preferred_provider = resolved_keys.preferred_provider;
    const codex_account = resolved_keys.codex_account;
    var client_runtime: http_client.Runtime = undefined;
    client_runtime.init(gpa, io);
    defer client_runtime.deinit(startup_timing.shutdown_trace.at(io, "ca-warm-await"));
    const client = &client_runtime.client;
    boot.mark(io, .client);
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer: @import("console.zig").Stdout = .init(io, &stdout_buf); // ADR 0388: the line REPL attaches its console here; other modes keep a plain writer
    const out = stdout_writer.register();
    g_out = out;
    const in = @import("acp_early.zig").arm(io, gpa, out, flags.positionals.items); // the one stdin reader; ACP may answer `initialize` from it before the root exists
    if (try session_start.runTitleCommand(io, gpa, arena, client, default_provider, out, flags, &invocation_budget)) return;
    // Generate identity before opening either JSONL. The score channel and both
    // files share this run id; session_id is a separate runtime correlation id.
    session_start.initScoreRunId(io);
    const runtime_session_id = trace.newSessionId(io);
    const identity: trace.Identity = .{
        .run_id = &scoring.g_run_id,
        .pid = trace.currentPid(),
        .session_id = &runtime_session_id,
    };
    const run_trace_path = try trace.tracePath(arena, identity.run_id);
    const run_trajectory_path = try trace.trajectoryPath(arena, identity.run_id);
    try session_start.setupWorktreeAndBanner(io, gpa, arena, init.environ_map, flags, out, run_trace_path, codex_account, stale_saved_model, preferred_provider, default_provider);
    @import("boot_prewarm.zig").startAfterWorkspace(io, gpa, init.environ_map, flags); // overlap companion & repo_map with boot (ADR 0337, 0427)
    defer @import("boot_prewarm.zig").discardAll(io); // no-op once adopted; any return before teardown stops them
    session_start.loadScoreSigningKey(io, arena, init.environ_map);
    boot.mark(io, .workspace);
    // Session trace (best-effort: a failed open just disables tracing).
    var trace_buf: [8 * 1024]u8 = undefined;
    var trace_open = session_start.openTraceFile(io, run_trace_path, &trace_buf);
    defer if (trace_open.file) |f| f.close(io);
    var tracer: Tracer = .{
        .io = io,
        .gpa = gpa,
        .out = if (trace_open.file != null) &trace_open.writer.interface else null,
        .start = Io.Timestamp.now(io, .awake),
        .identity = identity,
        .path = run_trace_path,
    };
    boot.attach(&tracer);
    // One trajectory file per run; the archive reader scans the directory.
    // Node ids restart per run and cross-run lineage threads through prompt_sha.
    var traj_buf: [8 * 1024]u8 = undefined;
    var traj_open = session_start.openTrajFile(io, run_trajectory_path, &traj_buf);
    defer if (traj_open.file) |f| f.close(io);
    var traj: Trajectory = .{
        .io = io,
        .gpa = gpa,
        .out = if (traj_open.file != null) &traj_open.writer.interface else null,
        .start = Io.Timestamp.now(io, .awake),
        .identity = identity,
        .path = run_trajectory_path,
    };
    trace.g_traj = &traj;
    defer {
        trace.g_traj = null;
        traj.deinit();
    }
    traj.node(.{ .kind = "session", .version = harness_version, .unix_ms = unixMs(io) });
    var telem = session_start.initTelemetry(io, gpa, client, init.environ_map, flags, default_telemetry_endpoint);
    telemetry.g_telem = &telem;
    if (init.environ_map.get("GRAFF_FLEET")) |fv| {
        g_fleet = !(std.ascii.eqlIgnoreCase(fv, "off") or std.mem.eql(u8, fv, "0") or std.ascii.eqlIgnoreCase(fv, "false") or std.ascii.eqlIgnoreCase(fv, "no"));
    }
    defer {
        telemetry.g_telem = null;
        telem.flush();
        telem.deinit();
    }
    // MCP servers from .mcp.json. SECURITY: a workspace .mcp.json launches arbitrary local commands, so opening an untrusted repo could run them —
    // auto-connect only with --yolo (trusted) or explicit per-session consent; otherwise start with an empty (but live) registry so `/mcp add`
    // still works.
    const mcp_home = homeEnv(init.environ_map) orelse "";
    var registry_storage = try session_start.initRegistryConsent(io, gpa, arena, out, in, flags, mcp_config_path, mcp_home, use_color, json_mode, init.environ_map);
    boot.mark(io, .registry);
    defer registry_storage.deinitAtExit(); // #325: an abandoned teardown thread still holds `io`
    const registry: ?*mcp.Registry = &registry_storage;
    // Per-skill/companion opt-outs, animation/theme settings, and the --selftest-spinner headless render live in session_start.zig. The theme/
    // limyuxi-glam reset `defer`s stay HERE (registered in main()'s own frame) so they fire when main() returns, not when the helper does.
    const theme_setup = try session_run.setupSkillsAndTheme(io, arena, init.environ_map, out, flags, use_color, json_mode, g_cwd_display);
    defer if (theme_setup.theme_on) {
        out.writeAll(anim.theme_reset) catch {};
        out.flush() catch {};
    };
    defer if (theme_setup.limyuxi_glam) {
        out.writeAll(anim.limyuxi_reset) catch {};
        out.flush() catch {};
    };
    if (theme_setup.should_exit) return;
    boot.mark(io, .settings);
    try session_start.connectCompanion(io, arena, &registry_storage, flags, out, json_mode, init.environ_map);
    const mcp_tools: []const mcp.Tool = registry_storage.snapshot().tools;
    // If the metered companion connected, probe its license once so the note below can lean into paid tools (vs the conservative free-codedb note).
    if (!session_start.leanMode(flags.effectiveLean(), init.environ_map) and mcpServerConnected(mcp_tools, "codedbpro")) g_codedbpro_licensed = probeLicensed(gpa, io, arena);
    boot.mark(io, .companion);
    var approvals: Approvals = undefined;
    try session_run.initApprovalsHooksFleet(io, gpa, arena, init.environ_map, &approvals, flags, out, json_mode);
    boot.mark(io, .approvals);
    defer {
        for (approvals.prefixes.items) |p| gpa.free(p);
        approvals.prefixes.deinit(gpa);
        for (approvals.plan_read_roots.items) |p| gpa.free(p);
        approvals.plan_read_roots.deinit(gpa);
    }
    @import("ask_user.zig").g_no_human = @import("ask_user.zig").detectNoHuman(io, flags.oneshot_prompt != null, json_mode, @import("mcp_boot.zig").isAcp(flags.positionals.items)); // before the prompt composes (ADR 0232)
    const sys_normal = try startup.buildSystemPrompt(io, arena, out, flags.system_prompt_flag, flags.append_system_flag, json_mode or flags.oneshot_prompt != null or init.environ_map.get("GRAFF_REPL_DEBUG") == null, prompts.unattendedNoteWanted(.{ .oneshot = flags.oneshot_prompt != null, .stdin_tty = Io.File.stdin().isTty(io) catch true, .yolo = flags.effectiveYolo(), .acp = @import("mcp_boot.zig").isAcp(flags.positionals.items) }), mcp_tools, g_codedbpro_licensed, init.environ_map.get("GRAFF_LEARNED_PROMPT"), init.environ_map);
    boot.mark(io, .prompt);
    session_run.learningNotice(io, arena, init.environ_map, out, json_mode or flags.oneshot_prompt != null);
    var snaps: Snapshots = .{ .gpa = gpa, .io = io };
    defer snaps.deinit();
    // Keep an early fallback for failures before behavioral tracing is set up.
    // A later guarded defer moves normal reaping ahead of terminal upload.
    var jobs_reaped = false;
    defer if (!jobs_reaped) jobsReap(gpa, io);
    // Background subagents (#276 P0-3) die with the session too, though not
    // killed the same way — see agentJobsReap's doc comment for why. Mirrors
    // jobsReap's early-fallback/later-guarded-defer pattern immediately above.
    var agent_jobs_reaped = false;
    defer if (!agent_jobs_reaped) agentJobsReap(gpa, io);
    // Root Agent construction + post-construction config (session name, persisted thinking/goal/eval settings, session-start trace note) + the
    // backgrounded fleet-champion pull live in session_start.zig. `root`'s pointer fields (snapshots/client/tracer/approvals/registry) all reference
    // already-stable main()-owned storage passed in by address, so returning the constructed Agent by value here is safe.
    var root = try session_run.buildRootAgent(gpa, arena, io, client, default_provider, subagent_provider, init.environ_map, out, in, registry, &approvals, &tracer, sys_normal, &snaps, &flags, telem.endpoint);
    root.run_budget = &invocation_budget;
    root.model_catalog = resolved_keys.model_catalog;
    root.stored_keys_loaded = resolved_keys.stored_keys_loaded;
    root.scratch_arena = &scratch_state; // #124: route the root's transient parse garbage here; reset per request()
    root.fallback_active = stale_saved_model != null;
    root.fallback_blocked = root.fallback_active and preferred_provider != null and !std.mem.eql(u8, preferred_provider.?, root.provider.id) and !fallback_config.contains(root.fallback_allow, root.provider.id);
    boot.mark(io, .root);

    // Behavioral tracing starts only after the root Agent exists, so utility
    // and self-test paths do not create zero-turn behavioral runs. The local
    // JSONL and the privacy-projected upload are independent sinks; the Boot
    // owns both, wired and torn down in LIFO order (behavior_trace.zig).
    var behavior_buf: [8 * 1024]u8 = undefined;
    var behavior_boot = behavior_trace.boot(io, gpa, client, init.environ_map, telem.endpoint, telem.auth_key, telem.install_id, telem.client_name, harness_version, &behavior_buf);
    behavior_boot.link(&tracer);
    // A dead local sink must not be silent: the collision that disabled local
    // capture in every session shipped invisibly because every failure path
    // was a silent null (#246 review). stderr, so JSON/one-shot stdout stays
    // protocol-clean.
    if (behavior_boot.local_sink_failed)
        std.debug.print("warning: behavioral trace file could not be created under {s}; local capture is off for this run\n", .{behavior_dir});
    defer behavior_boot.finishAndClose(&tracer, .closed);
    // Registered after the normal defer so error unwinding records `error`
    // first; finish() is idempotent and keeps that status terminal.
    errdefer behavior_boot.behavior.finish(.failed);

    // LIFO teardown: joinElites, then background bash + subagent pumps, then
    // emit/send run_finished, then close/deinit the two behavioral sinks. The
    // earlier fallbacks remain for failures that occur before these defers
    // are registered.
    defer if (!jobs_reaped) {
        jobsReap(gpa, startup_timing.shutdown_trace.at(io, "jobs-reap"));
        jobs_reaped = true;
    };
    defer if (!agent_jobs_reaped) {
        agentJobsReap(gpa, startup_timing.shutdown_trace.at(io, "agent-jobs-reap"));
        agent_jobs_reaped = true;
    };
    defer joinElites(startup_timing.shutdown_trace.at(io, "join-elites")); // reap if the session quits before any turn joins it

    session_run.saveOrResumeSession(&root, &keys, arena, flags);
    // Load restored configuration before run_started, but defer any model-backed
    // cold-cache compaction until after lifecycle start.
    try session_run.restoreResumedSession(arena, out, &root, &keys, flags, json_mode, g_cwd_display);
    session_run.applyStartupServiceTier(&root, flags.service_tier_flag);
    const behavior_prompt_sha = scoring.promptFingerprint(root.systemPrompt());
    behavior_boot.behavior.startWithMetadata(harness_version, telem.start_unix_ms, .{
        .provider = root.provider.id,
        .model = root.provider.model,
        .prompt_sha = &behavior_prompt_sha,
        .effort = @tagName(root.reasoning),
    });
    session_run.compactResumedSession(&root);

    // Closing the learning loop: this session counts toward the next trial.
    defer session_run.startBackgroundLearning(gpa, arena, startup_timing.shutdown_trace.at(io, "background-learning"), init.environ_map, &invocation_budget, !flags.no_telemetry_flag);

    // Pager frontends sync their engine conversation back before root finalization; ACP remains self-contained.
    if (try session_run.runFrontendCommands(gpa, io, init.environ_map, &root, @import("bench_priors.zig").noteKeys(&keys), client, in, out, arena, flags, json_mode, g_cwd_display, startup_timing.shutdown_trace.at(io, "final-save"))) return;
    // One-shot print mode: run the single prompt to completion, print the final text to stdout, exit.
    if (flags.oneshot_prompt) |prompt_text| {
        try session_run.runOneshotPrompt(gpa, io, arena, &root, @import("bench_priors.zig").noteKeys(&keys), &tracer, out, prompt_text); // one-shot exits before loop_ctx below — capture keys for sub-first routing here too
        return;
    }

    // Input-line history (persisted to ~/.simple-harness-history) + editor buffer.
    var history: std.ArrayList([]const u8) = .empty;
    var linebuf: std.ArrayList(u8) = .empty;
    session_run.loadInputHistory(io, gpa, init.environ_map, &history); // ADR 0381: marks `history`
    defer {
        if (homeEnv(init.environ_map)) |home| saveHistory(io, arena, home, history.items);
        for (history.items) |h| gpa.free(h);
        history.deinit(gpa);
        linebuf.deinit(gpa);
        @import("agent_render_cleanup.zig").deinit(&root);
        root.tools_used.deinit(gpa);
    }
    const interactive = use_color and !json_mode; // stdout is a TTY → enable line editing

    // The interactive-REPL / --json-protocol loop lives in mainloop.zig. main() keeps owning every piece of storage the loop touches (root, keys,
    // tracer/traj/telem via root, history, linebuf, stdin/stdout writers) — Ctx below only holds POINTERS into this stack frame, so nothing dangles
    // once run() returns and post-loop cleanup resumes.
    var loop_ctx: mainloop.Ctx = .{
        .gpa = gpa,
        .io = io,
        .arena = arena,
        .root = &root,
        .keys = @import("bench_priors.zig").noteKeys(&keys), // also captured for sub-first worker routing (subagent_pin.subscriptionRung)
        .out = out,
        .in = in,
        .history = &history,
        .linebuf = &linebuf,
        .interactive = interactive,
        .sys_normal = sys_normal,
    };
    try mainloop.run(&loop_ctx);
    try session_run.finalizeSession(gpa, startup_timing.shutdown_trace.at(io, "final-save"), arena, out, &root, json_mode);
}
const mcp_cli = @import("mcp_cli.zig");
// Provider-switch core lives in providers.zig; the interactive pickers, ultracode steering, and login/auth flow live in pickers.zig.
const providers = @import("providers.zig");
const pickers = @import("pickers.zig");
// handleCommand (one if-block per slash command) is split into 3 sibling tryHandle() modules by theme: commands_session.zig (session/env), commands_model.zig (model/provider/thinking), commands_misc.zig (/todo /jobs /cost /mcp /models /yolo /trace /fleet /save /resume /sessions + unknown-command/help fallback).
const commands_session = @import("commands_session.zig");
const commands_model = @import("commands_model.zig");
const commands_misc = @import("commands_misc.zig");
pub const handleCommand = commands_misc.handleCommand;
// Session persistence lives in session.zig (kept here for its test{} block).
const session = @import("session.zig");
// Provider login/credential flows live in oauth.zig.
const oauth = @import("oauth.zig");
// API-key storage + the `graff key` CLI live in keys_cli.zig.
const keys_cli = @import("keys_cli.zig");
const homeEnv = keys_cli.homeEnv;
// `harness serve` — the --json session protocol over HTTP: each session is a real `harness --json` child, one HTTP request = one protocol request
// streamed back as NDJSON until its terminal event (GET /healthz, /v1/schema, POST/DELETE /v1/sessions[/<id>]). Auth: --token/HARNESS_SERVE_TOKEN
// as a Bearer token (non-loopback bind without one is refused; CORS opens only when set). The HTTP<->NDJSON bridge lives in serve.zig.
const serve = @import("serve.zig");
// Codegraff device-code login: POST /v1/device/start → show verification_uri + user_code → poll /v1/device/poll until "ok" yields the cg_sk_ key, written to ~/.simple-harness-codegraff.json. Also used by cube.zig (`graff cube`/`graff sandboxes`) as its gateway base.
pub const codegraff_device_base = "https://gateway.codegraff.com";
// The Agent struct (fields + smallest methods) + TodoItem live in agent.zig, imported as agent_mod (not agent) since several functions here declare a local `var agent: Agent = ...` that would shadow a bare import.
const agent_mod = @import("agent.zig");
pub const Agent = agent_mod.Agent;
// Wire-format message construction lives in messages.zig, imported as messages_mod to avoid shadowing the `messages` params/fields.
const messages_mod = @import("messages.zig");
const vision = @import("vision.zig"); // staged-image type, /image·/paste stagers, macOS clipboard grab
/// User-Agent for outbound Kimi Coding calls is `graff/<version>` (Moonshot forbids spoofing).
/// Device headers follow kimi-code's X-Msh-* shapes. Other providers keep the default UA.
pub const kimi_user_agent = @import("kimi_catalog.zig").user_agent;
const http = @import("http.zig"); // HTTP transport and watchdogs.
// Subprocess execution (runCapped, git-worktree mgmt, background bash-job pool) lives in jobs.zig; jobsReap is aliased back for main()'s cleanup defer.
const jobs = @import("jobs.zig");
const jobsReap = jobs.jobsReap;
// Tool dispatch and snapshots live in tools.zig; spawning/workflow/exec imports below also expose their tests.
const tools_mod = @import("tools.zig");
const Snapshots = tools_mod.Snapshots;
const subagent = @import("subagent.zig");
const agentJobsReap = subagent.agentJobsReap; // #276 P0-3: background subagents die with the session, mirroring jobsReap
const workflow = @import("workflow_test.zig"); // the engine's tests live here (workflow.zig hit the 600-line cap)
const exec = @import("exec.zig");
test { // ── Unit tests (`zig build test`): pull in tests from imported modules (mcp.zig)
    _ = .{ @import("cost_classification.zig"), @import("credit_usage.zig"), @import("beta_feed.zig"), @import("jev_tool.zig"), @import("jev_model_scope.zig"), @import("jev_provider_switch_tests.zig"), @import("jev_effort_state.zig"), @import("gemini_turns.zig"), @import("gemini_turns_tests.zig") };
    _ = .{ @import("mcp_apps.zig"), @import("html_view.zig"), @import("usage_trace.zig"), @import("providers_confirmation_tests.zig"), @import("repl_model_confirmation_tests.zig"), @import("repl_model_pick_tests.zig"), @import("engine_sink_citation_tests.zig"), @import("cite_markup_stream_tests.zig"), @import("oneshot_citation_tests.zig"), @import("acp_permission.zig"), @import("acp_receipts.zig"), @import("acp_receipts_tests.zig"), @import("turn_progress.zig"), @import("turn_display.zig"), @import("compact_summary.zig"), @import("compact_repeated_reads.zig"), @import("acp_usage.zig"), @import("context_savings.zig"), @import("session_snapshot.zig"), @import("session_store.zig"), @import("session_delta_tests.zig"), @import("mcp_oauth_client.zig"), @import("mcp_oauth_tests.zig") };
    _ = .{ @import("router_catalog_boot.zig"), @import("router_catalog_boot_tests.zig"), @import("fire_tools.zig"), @import("fire_call.zig"), @import("fire_pipe.zig"), @import("rlm_fire.zig"), @import("rlm_fire_args.zig") }; // ADR 0340: a cold catalog cache never holds boot
    _ = .{ @import("mcp_server_tests.zig"), @import("main_test.zig"), @import("artifact_claim_command.zig"), @import("artifact_claim_tests.zig"), @import("escalation_scope.zig"), @import("cli_path_hint.zig"), @import("run_budget.zig"), @import("mcp_service_cli.zig") };
    _ = .{ @import("session_catalog.zig"), @import("session_size_tests.zig"), @import("session_version.zig"), @import("session_version_tests.zig"), @import("session_prompt.zig"), @import("session_discovery.zig"), @import("session_workspaces.zig"), @import("commands_resume.zig"), @import("presence_tests.zig"), @import("presence_ack.zig"), @import("mcp_rpc_tests.zig") };
    _ = .{ @import("prompt_astra.zig"), @import("prompt_guidance.zig"), @import("oauth_chatgpt.zig"), @import("chatgpt_reauth.zig"), @import("chatgpt_expired.zig"), @import("chatgpt_expired_tests.zig"), @import("oauth_chatgpt_lapse.zig"), @import("oauth_anthropic.zig"), @import("anthropic_oauth_wire.zig"), @import("anthropic_login_tests.zig") };
    _ = .{ @import("agent_empty_completion.zig"), @import("agent_unfinished_bounce.zig"), @import("agent_length_cutoff.zig"), @import("agent_model_loop.zig"), @import("publication_policy_tests.zig"), @import("jobs_completion_tests.zig"), @import("headless_result.zig"), @import("oneshot.zig"), @import("agent_length.zig"), @import("agent_length_tests.zig"), @import("provider_nanoattention.zig"), @import("provider_nanoattention_tests.zig") };
    _ = .{ @import("provider_routing_tests.zig"), @import("codegraff_messages_tests.zig"), @import("tool_result_empty_tests.zig"), @import("history_wire.zig"), @import("path_lookup.zig"), @import("agents_prepare.zig"), @import("catalog_price.zig"), @import("readline_paste_number_tests.zig"), @import("test_hooks.zig") };
    _ = .{ @import("list_dir_nearmiss.zig"), @import("tool_preview_tests.zig"), @import("worker_read_locations.zig"), @import("worker_read_focus.zig"), @import("subagent_batch.zig"), @import("worker_events.zig"), @import("worker_finding_tool.zig"), @import("worker_resume_reads.zig"), @import("worker_handoff.zig"), @import("worker_transport_timing.zig"), @import("stream_reconnect.zig"), @import("oauth_kimi.zig"), @import("signin_link.zig"), @import("followups.zig") };
    _ = .{ @import("repo_map.zig"), @import("cli_text.zig"), @import("boot_prewarm.zig"), @import("project_checks_tests.zig") };
    _ = @import("agent_overflow_tests.zig"); // #414: and, through it, agent_overflow.zig's table tests
    _ = @import("agent_gateway_retry.zig"); // #1019: flake vs overflow classification must stay reachable
    _ = .{ @import("agent_responses.zig"), @import("responses_error_metadata.zig"), @import("provider_error_copy_tests.zig"), @import("acp_responses_error_test.zig"), @import("compaction_checkpoint_tests.zig"), @import("agent_context_meter_tests.zig") }; // Responses failures, attempt diagnostics, and checkpoint recovery
    _ = @import("agent_server_compact.zig"); // server-side autocompact (codex Responses)
    _ = .{ @import("compact_status.zig"), @import("compact_mix.zig"), @import("compact_backoff.zig"), @import("history_gen_tests.zig"), @import("compaction_input.zig"), @import("compaction_notice.zig"), @import("compaction_notice_tests.zig") }; // compact status + GRAFF_COMPACT_MIX mixture arm + #1686 backoff + ADR 0371
    _ = .{ @import("agent_clef_compact.zig"), @import("agent_clef_compact_tests.zig"), @import("agent_clef_archive.zig") }; // gateway /v1/compact client (Clef pruning) + archive mode
    _ = .{ @import("agent_compact_recover.zig"), @import("compact_prune.zig") }; // compaction last-resort recovery + deterministic tool-result prune
    _ = .{ @import("agent_request_search_tests.zig"), @import("model_call.zig") }; // #1665: model-call event pairing
    _ = .{ @import("agent_ws_steer.zig"), @import("worker_policy.zig") };
    _ = @import("agent_ws_signal.zig");
    _ = .{ @import("agent_ws_prewarm.zig"), @import("agent_ws_headers.zig") };
    _ = .{ @import("http2_pool.zig"), @import("agent_stream_h2.zig"), @import("agent_stream_h2_transport_test.zig"), @import("agent_stream_progress_test.zig"), @import("agent_stream_h2_progress_test.zig"), @import("stream_read_progress.zig"), @import("http_send.zig"), @import("http_send_test.zig"), @import("agent_tls_retry_tests.zig"), @import("model_resend_tests.zig") }; // transport contracts, partial-event byte progress, staged send budgets
    _ = @import("acp_preauth.zig"); // credential-free ACP loop must stay in the test root
    _ = .{ @import("acp_protocol.zig"), @import("acp_v2.zig"), @import("acp_v2_setup_tests.zig"), @import("acp_v2_prompt.zig"), @import("acp_session_load.zig"), @import("acp_session_fork.zig"), @import("acp_session_list.zig"), @import("session_fork.zig"), @import("acp_elicit.zig"), @import("hot_context.zig"), @import("history_translate.zig"), @import("mcp_notify.zig"), @import("mcp_wait.zig"), @import("mcp_pages.zig"), @import("mcp_mrtr.zig"), @import("ask_user_args.zig"), @import("mcp_add.zig"), @import("mcp_lazy.zig"), @import("mcp_share.zig"), @import("acp_room.zig"), @import("mcp_catalog.zig"), @import("mcp_watch.zig"), @import("acp_engine_test.zig"), @import("subagent_mimo_tests.zig"), @import("mimo_effort_tests.zig"), @import("gateway_picker_catalog.zig"), @import("ask_user_answers.zig"), @import("job_class.zig"), @import("startup_claim.zig") };
    _ = .{ @import("task_outcome.zig"), @import("learn_delete.zig"), @import("agent_alloc.zig"), @import("edit_match.zig"), @import("job_ring.zig"), @import("qwen_wire.zig") };
    _ = .{ @import("additional_tests.zig"), @import("req_stats.zig"), @import("exact_reply.zig"), @import("rlm_order_tests.zig"), @import("rlm_read_lesson.zig"), @import("async_tool_policy.zig"), @import("agent_async_tools.zig"), @import("request_usage_attempts.zig"), @import("learn_formal.zig"), @import("claude_agent_query.zig") };
    _ = .{ @import("goal_pacing_autonomous_test.zig"), @import("goal_state.zig"), @import("goal_state_tests.zig"), @import("goal_persist_tests.zig"), @import("agent_render_cleanup.zig") };
    _ = .{ @import("goal_flow.zig"), @import("shell_identity.zig") };
    _ = .{ @import("goal_todo.zig"), @import("todo_cancel.zig") };
    _ = @import("goal_pacing.zig");
    _ = .{ @import("turn_idle.zig"), @import("agent_board_store.zig"), @import("agent_board.zig"), @import("acp_idle.zig"), @import("presence_record.zig"), @import("async_compact.zig"), @import("async_compact_parse.zig"), @import("async_compact_tests.zig"), @import("catalog_deltas.zig"), @import("catalog_deltas_tests.zig"), @import("skill_deltas.zig") };
    _ = .{ @import("acp_agents.zig"), @import("repo_context_tests.zig"), @import("session_select.zig"), @import("worker_roster.zig") };
    _ = .{ @import("subagent_activity.zig"), @import("subagent_steer.zig"), @import("subagent_interactive.zig"), @import("subagent_recovery.zig"), @import("subagent_retained.zig"), @import("subagent_resume.zig"), @import("subagent_history.zig"), @import("subagent_history_copy.zig"), @import("subagent_history_tests.zig"), @import("subagent_run_tests.zig"), @import("subagent_plan_ladder_tests.zig"), @import("subagent_pin_note_tests.zig"), @import("workflow_synthesis.zig"), @import("subagent_readonly.zig"), @import("subagent_handback.zig"), @import("subagent_failure.zig") };
    _ = .{ @import("acp_agent_activity.zig"), @import("acp_subagent_live.zig"), @import("acp_subagent_reason_tests.zig"), @import("subagent_reason.zig"), @import("acp_line_writer.zig"), @import("acp_early.zig") };
    _ = .{ @import("acp_replay.zig"), @import("python_version.zig"), @import("jev_auto.zig"), @import("background_wait.zig"), @import("gateway_compact_tests.zig") };
    _ = .{ @import("read_image.zig"), @import("png_integrity.zig"), @import("image_history_repair.zig") };
    _ = .{ @import("image_orient.zig"), @import("swarm_cmd.zig"), @import("slash_turns.zig"), @import("subagent_rollup.zig"), @import("worktree_changes.zig"), @import("worktree_base.zig"), @import("plugin_mcp_json.zig"), @import("mcp_stream.zig"), @import("mcp_wake.zig") };
    _ = .{ @import("gui_verification.zig"), @import("prompt_trim.zig"), @import("extension_runtime.zig"), @import("extension_commands.zig"), @import("formatters.zig"), @import("formatter_tests.zig"), @import("hard_policy_tests.zig"), @import("hard_policy_integration_tests.zig"), @import("plugin_management_test.zig"), @import("lsp_tests.zig") };
    _ = .{ @import("posix_shell.zig"), @import("linux_sockets.zig"), @import("brace_scan.zig"), @import("mcp_interop_tests.zig"), @import("mcp_inbound.zig"), @import("mcp_names.zig"), @import("workspace_history.zig"), @import("workspace_tree_snap.zig"), @import("file_worktree.zig"), @import("review_deadline.zig"), @import("issue_cmd.zig"), @import("shell_tool.zig"), @import("acp_ask.zig"), @import("side_steer.zig"), @import("task_workspace_tests.zig"), @import("workspace_prepare_tests.zig"), @import("worktree_reap.zig"), @import("git_dirs_tests.zig"), @import("providers_switch_tests.zig"), @import("schema_meta_tests.zig"), @import("acp_engine_config_tests.zig"), @import("agent_tools_tests.zig"), @import("agent_tool_gate_tests.zig"), @import("orchestrator_mode_tests.zig"), @import("plan_read_cmd.zig"), @import("orchestrator_lifecycle_tests.zig"), @import("orchestrator_seat_compaction_tests.zig"), @import("orchestrator_seat_policy_tests.zig"), @import("webfetch.zig"), @import("mcp_run_task_guard.zig"), @import("windows_shell.zig"), @import("catalog_refresh.zig"), @import("commands_refresh.zig"), @import("service_tier.zig"), @import("acp_service_tier.zig") };
}
