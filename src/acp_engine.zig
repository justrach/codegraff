//! In-process ACP loop: initialize / session/new / prompt / cancel.
//! No HTTP, no Agent, no `main.zig` — this is what `libgraff` and
//! `graff-core.wasm` compile (fx-shaped same-process embed).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const proto = @import("acp_protocol.zig");
const acp_workspace = @import("acp_workspace.zig");
const util = @import("util.zig");
const acp_auth = @import("acp_auth.zig");
const v2 = @import("acp_v2.zig");
const v2_prompt = @import("acp_v2_prompt.zig");
const v2_setup = @import("acp_v2_setup.zig");

pub const parseRequest = proto.parseRequest;
pub const negotiateVersion = proto.negotiateVersion;
pub const flattenPrompt = proto.flattenPrompt;
pub const writeResult = proto.writeResult;
pub const writeError = proto.writeError;
pub const writeSessionUpdate = proto.writeSessionUpdate;
pub const err_method_not_found = proto.err_method_not_found;
pub const err_internal = proto.err_internal;
pub const err_auth_required = proto.err_auth_required;

/// Stamped by the CLI (`harness_version`) or the embed create() call.
pub var implementation_version: []const u8 = "0.0.0-embed";

pub var cancel_flag = std.atomic.Value(bool).init(false);
pub var on_cancel: ?*const fn () void = null;
/// CLI live ACP also watches `Agent.esc_cancel` (Esc / session/cancel).
pub var extra_cancelled: ?*const fn () bool = null;
/// #1285: session/prompt message ids this process already ran, by session.
/// Prompts dispatch one at a time, so no lock.
pub var resent: @import("resend.zig").Ledger = .{};

pub const TurnFn = *const fn (ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror![]const u8;
pub const SlashFn = *const fn (ctx: *anyopaque, arena: Allocator, text: []const u8) anyerror!?[]const u8;
pub const AfterUserFn = *const fn (ctx: *anyopaque, arena: Allocator, text: []const u8, prompt: ?std.json.Value) void;
pub const BindSessionFn = *const fn (ctx: *anyopaque, session_id: []const u8) void;
pub const LoadSessionFn = *const fn (ctx: *anyopaque, arena: Allocator, w: *Io.Writer, req: proto.Request) anyerror!void;
/// Optional per-turn context meter: used and window tokens (plus the known
/// session cost) for the standard `usage_update` (acp_context_meter.zig).
/// Null when the embed has no live agent (pure in-process loop, tests).
pub const Meter = struct { used: u64, window: u64, compact_at: u64 = 0, cost_usd: ?f64 = null, savings: @import("context_savings.zig").Snapshot = .{} };
pub const MeterFn = *const fn (ctx: *anyopaque) Meter;
/// Vendor-method escape hatch: gets every request the core loop does not
/// claim; returns true when it answered (false falls through to -32601).
pub const ExtraFn = *const fn (ctx: *anyopaque, arena: Allocator, w: *Io.Writer, req: proto.Request) anyerror!bool;
pub const ConfigValue = struct { value: []const u8, name: []const u8 };
pub const ConfigOption = struct {
    id: []const u8 = "thought_level",
    name: []const u8 = "Thought Level",
    category: []const u8 = "thought_level",
    type: []const u8 = "select",
    currentValue: []const u8,
    options: []const ConfigValue,
};
pub const ConfigFn = *const fn (ctx: *anyopaque, arena: Allocator) anyerror!?ConfigOption;
pub const SetConfigFn = *const fn (ctx: *anyopaque, value: []const u8) anyerror!bool;
/// The request's `mcpServers` on session/new and session/load (acp_mcp_servers.zig).
pub const McpServersFn = *const fn (ctx: *anyopaque, arena: Allocator, params: ?std.json.Value) anyerror!void;

pub const Cancellation = struct { source: []const u8, message: []const u8 };

pub const Dispatch = struct {
    turn: TurnFn,
    ctx: *anyopaque,
    session_id: ?[]const u8 = null,
    fallback_id_buf: [48]u8 = undefined,
    seed: u64 = 0,
    created: u32 = 0,
    slash: ?SlashFn = null,
    /// Per-prompt completion intent; also gates goal/review expansion in live turns.
    commands: bool = true,
    after_user: ?AfterUserFn = null,
    bind_session: ?BindSessionFn = null,
    load_session: ?LoadSessionFn = null,
    /// v1 `session/close` (ADR 0382): persist the session before it goes inactive.
    close_session: ?*const fn (ctx: *anyopaque) void = null,
    /// The client closed this process's session; only load/resume/fork reopen one.
    closed: bool = false,
    /// Live CLI saves under this stable name; embeds retain generated IDs.
    durable_session_id: ?[]const u8 = null,
    /// #1529: the save the live session writes now; `/resume` can move it off
    /// the transport ID, and the prompt result names it (`respondStop`).
    durable_name: ?*const fn (ctx: *anyopaque) ?[]const u8 = null,
    meter: ?MeterFn = null,
    extra: ?ExtraFn = null,
    // Optional durable admission before v2 acknowledges insertion or v1 runs.
    before_prompt: ?ExtraFn = null,
    admitted_id: ?[]const u8 = null,
    claim_prompt: ?*const fn (Io, []const u8, [32]u8) anyerror!v2_prompt.Insertion = null,
    active_key: ?[32]u8 = null,
    initialized: bool = false,
    received_after_init: bool = false,
    config: ?ConfigFn = null,
    set_config: ?SetConfigFn = null,
    /// The `model` option; only T3 Code's profile offers it (acp_model_option.zig).
    model_config: ?ConfigFn = null,
    set_model: ?SetConfigFn = null,
    orchestrator_config: ?ConfigFn = null,
    set_orchestrator: ?SetConfigFn = null,
    unharnessed_config: ?ConfigFn = null,
    set_unharnessed: ?SetConfigFn = null,
    service_tier_config: ?ConfigFn = null,
    set_service_tier: ?SetConfigFn = null,
    mcp_servers: ?McpServersFn = null,
    error_message: ?*const fn (ctx: *anyopaque, err: anyerror) []const u8 = null,
    cancel_info: ?*const fn (ctx: *anyopaque) ?Cancellation = null,
    error_recovery: ?*const fn (ctx: *anyopaque, err: anyerror) ?@import("auth_recovery.zig").Recovery = null,
    error_detail: ?*const fn (ctx: *anyopaque, err: anyerror) ?@import("provider_error_copy.zig").Detail = null,
    /// Live CLI: adopt the client's cwd, report `_meta["graff/worktree"]` (acp_workspace.zig).
    workspace: ?acp_workspace.Env = null,
    /// ACP v1 draft subagent updates are opt-in at initialize.
    subagents: bool = false,
    /// Graff extension: detached children may outlive a prompt. The client
    /// must request it independently of the draft ACP child-session shape.
    background_subagents: bool = false,
    /// The current implementation streams live child activity; historical
    /// child replay is not yet available, so CLI leaves this off by default.
    draft_subagents_enabled: bool = false,
};

fn supportsSubagents(params: ?std.json.Value) bool {
    const root = params orelse return false;
    if (root != .object) return false;
    const caps = root.object.get("clientCapabilities") orelse return false;
    if (caps != .object) return false;
    const subagents = caps.object.get("subagents") orelse return false;
    return subagents == .object;
}

fn supportsBackgroundSubagents(params: ?std.json.Value) bool {
    const root = params orelse return false;
    if (root != .object) return false;
    const caps = root.object.get("clientCapabilities") orelse return false;
    if (caps != .object) return false;
    const meta = caps.object.get("_meta") orelse return false;
    if (meta != .object) return false;
    const value = meta.object.get("graff/backgroundSubagents") orelse return false;
    return value == .bool and value.bool;
}

pub fn configOptions(d: *Dispatch, arena: Allocator) ![]const ConfigOption {
    var items: std.ArrayList(ConfigOption) = .empty;
    if (d.model_config) |model| if (try model(d.ctx, arena)) |option| try items.append(arena, option);
    if (d.config) |config| if (try config(d.ctx, arena)) |option| try items.append(arena, option);
    if (d.service_tier_config) |tier_cfg| if (try tier_cfg(d.ctx, arena)) |option| try items.append(arena, option);
    if (d.orchestrator_config) |orch_cfg| if (try orch_cfg(d.ctx, arena)) |option| try items.append(arena, option);
    if (d.unharnessed_config) |unh_cfg| if (try unh_cfg(d.ctx, arena)) |option| try items.append(arena, option);
    if (v2.on()) try v2_setup.validateOptions(items.items);
    return items.items;
}

pub fn emitConfigChange(d: *Dispatch, arena: Allocator, w: *Io.Writer, sid: []const u8, before: []const ConfigOption) !void {
    if (d.config == null and d.model_config == null and d.service_tier_config == null and d.orchestrator_config == null and d.unharnessed_config == null) return;
    const after = try configOptions(d, arena);
    if (@import("acp_model_option.zig").same(before, after)) return;
    if (v2.on()) return proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = .{
        .sessionUpdate = "config_option_update",
        .configOptions = v2_setup.configOptions(after),
    } });
    try proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = .{
        .sessionUpdate = "config_option_update",
        .configOptions = after,
    } });
}

fn respond(w: *Io.Writer, req: proto.Request, result: anytype) !void {
    if (req.id == null) return;
    try writeResult(w, req.id, result);
}

pub fn respondError(w: *Io.Writer, req: proto.Request, code: i32, message: []const u8) !void {
    if (req.id == null) return;
    try writeError(w, req.id, code, message);
}

pub fn stripSgr(arena: Allocator, s: []const u8) ![]const u8 {
    var buf: std.array_list.Managed(u8) = .init(arena);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and (s[i] < '@' or s[i] > '~')) i += 1;
            if (i < s.len) i += 1;
            continue;
        }
        try buf.append(s[i]);
        i += 1;
    }
    return buf.items;
}

fn turnError(d: *Dispatch, w: *Io.Writer, req: proto.Request, err: anyerror) !void {
    if (err == error.Interrupted or err == error.Canceled) {
        if (d.cancel_info) |read| if (read(d.ctx)) |info|
            return respond(w, req, .{ .stopReason = "cancelled", ._meta = .{
                .@"graff/cancelSource" = info.source,
                .@"graff/cancelMessage" = info.message,
            } });
        return respond(w, req, .{ .stopReason = "cancelled" });
    }
    if (err == error.RunBudgetExhausted) {
        if (@import("credit_usage.zig").limit_micro_usd != null) {
            if (d.error_message) |describe| {
                const reason = describe(d.ctx, err);
                if (std.mem.startsWith(u8, reason, "Codegraff ") and std.mem.indexOf(u8, reason, "--credit-budget") != null)
                    return respond(w, req, .{ .stopReason = "max_turn_requests", ._meta = .{ .@"graff/creditBudgetMessage" = reason } });
            }
        }
        return respond(w, req, .{ .stopReason = "max_turn_requests" });
    }
    const message = if (d.error_message) |describe| describe(d.ctx, err) else @errorName(err);
    if (d.error_recovery) |recover| if (recover(d.ctx, err)) |data| {
        if (req.id != null) try proto.writeErrorData(w, req.id, data.rpcCode(), message, data);
        return;
    };
    if (d.error_detail) |read| if (read(d.ctx, err)) |detail| if (detail.attempt_outcomes) |outcomes| if (outcomes.len > 0) {
        const AttemptOutcome = struct { outcome: @import("responses_error_metadata.zig").Outcome };
        var attempts: [16]AttemptOutcome = undefined;
        const n = @min(outcomes.len, attempts.len);
        for (outcomes[0..n], 0..) |outcome, i| attempts[i] = .{ .outcome = outcome };
        if (req.id != null) try proto.writeErrorData(w, req.id, err_internal, message, .{
            .attempts = attempts[0..n],
            .detail = detail,
        });
        return;
    };
    return respondError(w, req, err_internal, message);
}

fn promptTurn(d: *Dispatch, arena: Allocator, w: *Io.Writer, req: proto.Request) !void {
    if (v2.on()) return v2_prompt.promptTurn(d, arena, w, req);
    d.commands = @import("acp_command_intent.zig").selected(req.params);
    const obj: ?std.json.ObjectMap = if (req.params) |p| (if (p == .object) p.object else null) else null;
    const sid = blk: {
        if (obj) |o| if (util.strFieldObj(o, "sessionId")) |s| break :blk s;
        break :blk d.session_id orelse "";
    };
    // #1285: a resent prompt this session already ran answers with that turn's
    // stop reason instead of starting another. A failed turn is not recorded.
    const resend = @import("resend.zig");
    const resend_key: ?u64 = if (d.admitted_id != null) null else if (obj) |o| (if (resend.acpId(o)) |mid| resend.Ledger.keyOf(sid, mid) else null) else null;
    if (resend_key) |key| if (resent.finished(key)) |prior| return respond(w, req, .{ .stopReason = prior.stopReason() });
    if (resend_key) |key| resent.begin(key, 0);
    if (d.bind_session) |bind| bind(d.ctx, sid);
    @import("acp_citations.zig").endTurn(sid); // a failed turn must not leave a marker open
    const config_before = configOptions(d, arena) catch |err| return turnError(d, w, req, err);
    acp_workspace.snapshot(d.workspace);
    // Before slash handling: an agent's room line must not run as a command.
    const flat = try flattenPrompt(arena, if (obj) |o| o.get("prompt") else null);
    const text = try @import("acp_room.zig").frame(arena, req.params, flat);
    if (if (d.commands) d.slash else null) |slash| {
        const reply = slash(d.ctx, arena, @import("acp_t3.zig").slashText(if (obj) |o| o.get("prompt") else null, flat, text)) catch |err| {
            emitConfigChange(d, arena, w, sid, config_before) catch |config_err| return turnError(d, w, req, config_err);
            return turnError(d, w, req, err);
        };
        if (reply) |plain| {
            if (plain.len > 0) try writeSessionUpdate(w, sid, try @import("acp_t3.zig").slashReply(arena, plain));
            emitConfigChange(d, arena, w, sid, config_before) catch |config_err| return turnError(d, w, req, config_err);
            try acp_workspace.emitChange(d.workspace, arena, w, sid);
            try emitMeter(d, w, sid);
            if (resend_key) |key| resent.finish(key, 0, "end_turn");
            return respondStop(d, w, req, sid, "end_turn");
        }
    }
    if (d.after_user) |after| after(d.ctx, arena, text, if (obj) |o| o.get("prompt") else null);
    const final = d.turn(d.ctx, arena, text) catch |err| {
        emitConfigChange(d, arena, w, sid, config_before) catch |config_err| return turnError(d, w, req, config_err);
        return turnError(d, w, req, err);
    };
    if (final.len > 0) try writeSessionUpdate(w, sid, final);
    emitConfigChange(d, arena, w, sid, config_before) catch |config_err| return turnError(d, w, req, config_err);
    try acp_workspace.emitChange(d.workspace, arena, w, sid);
    try emitMeter(d, w, sid);
    const extra = if (extra_cancelled) |f| f() else false;
    const stop: []const u8 = if (cancel_flag.load(.acquire) or extra) "cancelled" else "end_turn";
    if (resend_key) |key| resent.finish(key, 0, stop);
    try respondStop(d, w, req, sid, stop);
}

/// v1 `session/close` (ADR 0382). The inbox already cancelled a running turn
/// before this line was dispatched, and its prompt was answered first; the
/// session is saved and stops being active, so later requests naming it get
/// -32002 until `session/load` or `session/resume` reopens it. A session that
/// is not active closes successfully as a no-op.
fn closeSession(d: *Dispatch, w: *Io.Writer, req: proto.Request, active: bool) !void {
    if (active) {
        if (d.close_session) |close| close(d.ctx);
        d.session_id = null;
        d.closed = true;
    }
    return respond(w, req, struct {}{});
}

/// The save the session writes, when it is no longer the transport ID `sid`.
pub fn movedDurableName(d: *const Dispatch, sid: []const u8) ?[]const u8 {
    const current = d.durable_name orelse return null;
    const name = current(d.ctx) orelse return null;
    if (std.mem.eql(u8, name, sid)) return null;
    return name;
}

/// A prompt's result. When a command moved the session onto another save, the
/// result names it and the dispatch's durable identity follows (#1529); the
/// transport ID keeps routing this connection.
fn respondStop(d: *Dispatch, w: *Io.Writer, req: proto.Request, sid: []const u8, stop: []const u8) !void {
    if (movedDurableName(d, sid)) |name| {
        d.durable_session_id = name;
        return respond(w, req, .{ .stopReason = stop, ._meta = .{ .@"graff/durableSessionId" = name } });
    }
    return respond(w, req, .{ .stopReason = stop });
}

pub fn emitMeter(d: *Dispatch, w: *Io.Writer, sid: []const u8) !void {
    if (d.meter) |meter| {
        // Report live occupancy independently of the model catalog.
        const m = meter(d.ctx);
        if (m.window > 0) try @import("acp_context_meter.zig").writeWithThreshold(w, sid, m.used, m.window, m.cost_usd, m.savings, m.compact_at);
    }
}

fn respondInitialize(w: *Io.Writer, req: proto.Request, can_load: bool) !void {
    if (v2.on()) return respond(w, req, v2.initializeResult(req.params, can_load, implementation_version));
    return respond(w, req, .{
        .protocolVersion = negotiateVersion(req.params),
        .agentCapabilities = .{
            .loadSession = can_load,
            .sessionCapabilities = proto.SessionCapabilities{ .fork = can_load, .list = can_load, .@"resume" = can_load, .close = can_load },
            ._meta = .{ .@"codegraff/usage" = can_load, .@"codegraff/accounts" = can_load, .@"graff/backgroundSubagents" = true, .@"graff/liveControl" = can_load },
            .promptCapabilities = proto.PromptCapabilities{ .image = can_load },
            // session/new and session/load connect a client's MCP servers
            // (stdio always; http advertised; sse not run).
            .mcpCapabilities = .{ .http = true, .sse = false },
        },
        .agentInfo = proto.AgentImplementation{ .version = implementation_version },
        .agentImplementation = proto.AgentImplementation{ .version = implementation_version },
        .authMethods = acp_auth.advertised,
        ._meta = .{ .steering = .{ .supported = can_load } },
    });
}

fn rejectUnsupportedVersion(w: *Io.Writer, req: proto.Request) !bool {
    const p = req.params orelse return false;
    // Legacy clients can use 0 as an unspecified version. The v2 request
    // envelope includes info even when the requested version is unsupported.
    if (p != .object or !v2.gateOpen() or !p.object.contains("info")) return false;
    const version = p.object.get("protocolVersion") orelse return false;
    if (version != .integer or version.integer < 0 or version.integer > 65535) {
        try respondError(w, req, proto.err_invalid_params, "Invalid protocol version");
    } else if (version.integer == 0) {
        if (req.id != null) try proto.writeErrorData(w, req.id, -32022, "Unsupported protocol version", .{ .requested = 0, .supported = .{ 1, 2 } });
    } else return false;
    return true;
}

/// Credential-free ACP bootstrap. Initialize is byte-for-byte the full
/// engine response; every request that needs a live Agent is auth-gated.
pub fn handlePreAuthLine(arena: Allocator, w: *Io.Writer, line: []const u8) !void {
    const incoming = try proto.classify(arena, line);
    if (try proto.rejectMalformed(w, incoming)) return;
    const req = if (incoming == .request) incoming.request else return;
    if (std.mem.eql(u8, req.method, "initialize")) {
        if (try rejectUnsupportedVersion(w, req)) return;
        v2.negotiate(req.params, 0);
        @import("acp_compaction.zig").noteInitialize(req.params);
        return respondInitialize(w, req, false);
    }
    return respondError(w, req, err_auth_required, acp_auth.required_message);
}

pub fn handleLine(d: *Dispatch, arena: Allocator, w: *Io.Writer, line: []const u8) !void {
    const incoming = try proto.classify(arena, line);
    if (try proto.rejectMalformed(w, incoming)) return;
    const req = if (incoming == .request) incoming.request else return;
    if (std.mem.eql(u8, req.method, "initialize")) {
        if (d.received_after_init) return respondError(w, req, proto.err_invalid_request, "Already initialized");
        if (try rejectUnsupportedVersion(w, req)) return;
        d.initialized = true;
        v2.negotiate(req.params, d.seed);
        @import("acp_t3.zig").note(req.params);
        @import("acp_elicit.zig").configure(req.params);
        @import("acp_compaction.zig").noteInitialize(req.params);
        // These two extensions are v1-only. V2 has native child sessions.
        d.subagents = !v2.on() and supportsSubagents(req.params);
        d.background_subagents = supportsBackgroundSubagents(req.params); // preserve the client latch; only v1 publishes extension events
        return respondInitialize(w, req, d.load_session != null);
    }
    if (!d.initialized and d.load_session != null and v2.gateOpen())
        return respondError(w, req, proto.err_invalid_request, "Initialize first");
    if (v2.on()) d.received_after_init = true;
    if (std.mem.eql(u8, req.method, "authenticate"))
        return respondError(w, req, err_method_not_found, "terminal auth is out of band: re-spawn graff login");
    if (std.mem.eql(u8, req.method, "session/new")) {
        if (d.load_session != null and (d.session_id != null or d.closed))
            return respondError(w, req, -32000, "This ACP process already owns a session");
        if (v2.on()) if (v2_setup.validateSessionSetup(req.params, d.mcp_servers != null)) |message|
            return respondError(w, req, -32602, message);
        // The client's MCP servers join before the reply: its first prompt
        // must already see their tools. Runtime connection failures stay soft.
        if (d.workspace) |env| acp_workspace.adopt(env, arena, req.params) catch |err|
            return respondError(w, req, -32602, acp_workspace.errorText(err));
        if (d.workspace) |env| @import("worktree_cache_auto.zig").startIfArmed(env.io); // ADR 0401: cwd settled
        if (v2.on()) {
            const options = configOptions(d, arena) catch |err| return respondError(w, req, err_internal, @errorName(err));
            const commands = try @import("acp_t3.zig").commands(arena, proto.slashCommands());
            if (d.mcp_servers) |attach| attach(d.ctx, arena, req.params) catch {};
            d.created += 1;
            d.session_id = d.durable_session_id orelse (std.fmt.bufPrint(&d.fallback_id_buf, "acp-{x}-{d}", .{ d.seed, d.created }) catch "acp-0");
            if (d.workspace) |env| return v2_setup.writeNewResult(w, req, d.session_id.?, options, commands, acp_workspace.meta(env, arena));
            return v2_setup.writeNewResult(w, req, d.session_id.?, options, commands, null);
        }
        if (d.mcp_servers) |attach| attach(d.ctx, arena, req.params) catch {};
        d.created += 1;
        d.session_id = d.durable_session_id orelse (std.fmt.bufPrint(&d.fallback_id_buf, "acp-{x}-{d}", .{ d.seed, d.created }) catch "acp-0");
        if (d.config != null or d.model_config != null or d.service_tier_config != null or d.orchestrator_config != null or d.unharnessed_config != null) {
            const options = configOptions(d, arena) catch |err| return respondError(w, req, err_internal, @errorName(err));
            if (d.workspace) |env|
                try respond(w, req, .{ .sessionId = d.session_id.?, .configOptions = options, ._meta = acp_workspace.meta(env, arena) })
            else
                try respond(w, req, .{ .sessionId = d.session_id.?, .configOptions = options });
        } else if (d.workspace) |env|
            try respond(w, req, .{ .sessionId = d.session_id.?, ._meta = acp_workspace.meta(env, arena) })
        else
            try respond(w, req, .{ .sessionId = d.session_id.? });
        try proto.writeAvailableCommands(w, d.session_id.?, try @import("acp_t3.zig").commands(arena, proto.slashCommands()));
        return;
    }
    const can_set = d.set_config != null or d.set_service_tier != null or d.set_orchestrator != null or d.set_unharnessed != null or (v2.on() and d.set_model != null);
    const v1_close = !v2.on() and d.load_session != null and std.mem.eql(u8, req.method, "session/close");
    if ((d.load_session != null and (std.mem.eql(u8, req.method, "session/prompt") or std.mem.eql(u8, req.method, "session/cancel") or std.mem.eql(u8, req.method, "session/close") or std.mem.eql(u8, req.method, "_session/steering"))) or
        (can_set and std.mem.eql(u8, req.method, "session/set_config_option")))
    {
        const params = req.params orelse return respondError(w, req, proto.err_invalid_params, "Invalid session ID");
        if (params != .object) return respondError(w, req, proto.err_invalid_params, "Invalid session ID");
        const sid = util.strFieldObj(params.object, "sessionId") orelse return respondError(w, req, proto.err_invalid_params, "Invalid session ID");
        const active = d.session_id != null and std.mem.eql(u8, sid, d.session_id.?);
        // ACP v1: closing a session that is not active still succeeds (ADR 0382).
        if (v1_close) return closeSession(d, w, req, active);
        if (!active) return proto.writeUnknownSession(w, req.id, sid);
    }
    if (std.mem.eql(u8, req.method, "session/cancel")) {
        cancel_flag.store(true, .release);
        @import("cancel_source.zig").noteAcp(req.params);
        if (on_cancel) |hook| hook();
        return respond(w, req, struct {}{});
    }
    if (v2.on() and std.mem.eql(u8, req.method, "session/close")) {
        if (d.workspace) |env| if (d.session_id) |sid| @import("acp_v2_activity.zig").close(env.io, sid);
        return closeSession(d, w, req, true);
    }
    // v1 `session/resume` is `session/load` without the replay (ADR 0382).
    if (std.mem.eql(u8, req.method, if (v2.on()) "session/resume" else "session/load") or
        (!v2.on() and std.mem.eql(u8, req.method, "session/resume")))
    {
        if (d.load_session) |load| {
            if (v2.on()) {
                if (v2_setup.validateSessionSetup(req.params, d.mcp_servers != null)) |message|
                    return respondError(w, req, -32602, message);
            } else if (d.mcp_servers) |attach| attach(d.ctx, arena, req.params) catch {};
            return load(d.ctx, arena, w, req);
        }
    }
    if (std.mem.eql(u8, req.method, "session/set_config_option") and can_set) {
        const params = req.params orelse return respondError(w, req, -32602, "Invalid configuration option");
        if (params != .object) return respondError(w, req, -32602, "Invalid configuration option");
        if (v2.on() and !std.mem.eql(u8, util.strFieldObj(params.object, "type") orelse "", "id"))
            return respondError(w, req, -32602, "Invalid configuration value type");
        const id = util.strFieldObj(params.object, "configId") orelse return respondError(w, req, -32602, "Invalid configuration option");
        const value = util.strFieldObj(params.object, "value") orelse return respondError(w, req, -32602, "Invalid configuration value");
        const setter = if (std.mem.eql(u8, id, "thought_level"))
            (d.set_config orelse return respondError(w, req, -32602, "Invalid configuration value"))
        else if (std.mem.eql(u8, id, "model"))
            (d.set_model orelse return respondError(w, req, -32602, "Invalid configuration value"))
        else if (std.mem.eql(u8, id, "serviceTier") or std.mem.eql(u8, id, "service_tier"))
            (d.set_service_tier orelse return respondError(w, req, -32602, "Invalid configuration value"))
        else if (std.mem.eql(u8, id, "orchestrator"))
            (d.set_orchestrator orelse return respondError(w, req, -32602, "Invalid configuration value"))
        else if (std.mem.eql(u8, id, "unharnessed"))
            (d.set_unharnessed orelse return respondError(w, req, -32602, "Invalid configuration value"))
        else
            return respondError(w, req, -32602, "Invalid configuration value");
        const accepted = setter(d.ctx, value) catch |err| return respondError(w, req, err_internal, @errorName(err));
        if (!accepted) return respondError(w, req, -32602, "Invalid configuration value");
        const options = configOptions(d, arena) catch |err| return respondError(w, req, err_internal, @errorName(err));
        if (v2.on()) return respond(w, req, .{ .configOptions = v2_setup.configOptions(options) });
        return respond(w, req, .{ .configOptions = options });
    }
    if (v2.on() and std.mem.eql(u8, req.method, "session/prompt")) {
        if (v2_prompt.invalid(req.params, d.load_session != null)) |why|
            return respondError(w, req, proto.err_invalid_params, why);
    }
    if (d.before_prompt) |admit| {
        if (std.mem.eql(u8, req.method, "session/prompt") or std.mem.eql(u8, req.method, "_session/steering") or
            std.mem.eql(u8, req.method, "graff/status") or std.mem.eql(u8, req.method, "graff/discard"))
        {
            if (try admit(d.ctx, arena, w, req)) return;
        }
    }
    // Live steering is consumed by acp_inbox; an idle, queued-mode or
    // attachment-bearing request returns ownership to the client for a prompt.
    if (std.mem.eql(u8, req.method, "_session/steering")) return respond(w, req, .{ .outcome = "promptRequired" });
    if (std.mem.eql(u8, req.method, "session/prompt")) return promptTurn(d, arena, w, req);
    if (d.extra) |extra| if (try extra(d.ctx, arena, w, req)) return;
    if (req.id == null) return;
    try writeError(w, req.id, err_method_not_found, try std.fmt.allocPrint(arena, "method not found: {s}", .{req.method}));
}
