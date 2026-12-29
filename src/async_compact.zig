//! Preemptive background compaction (opt-in, root-only).
//!
//! Starts compaction in the background once context crosses `trigger_pct`% of
//! `compactAt()` (default 85% -> ~68% of the window at default 80% `compactAt`),
//! while the foreground turn keeps running. Prepared results never mutate the
//! live `Agent` from the worker thread: the request body is built on the owner
//! thread from an isolated copy, the worker parses strictly into its own arena,
//! and `tryAdopt` validates snapshot identity before installing atomically.
//!
//! Cache-preserving modes:
//! - `.standalone_responses`: `openai` / `codegraff` GPT-5.6+ `/responses/compact`
//!   (or `provider.serverCompactUrl()`), never touching `codex_ws`.
//! - `.instream_responses`: `codex` / `chatgpt-new` stateless HTTP SSE POST with
//!   `store: false`, matching prefix, `tool_choice: "none"`, `compact_threshold: 1000`.
//! - `.fork_summary`: Anthropic Claude API & OpenAI Chat routes with `cache_fork`
//!   active (identical tools, system, history, effort; no tail `cache_control`).
//! - `.plain_summary`: xAI Responses `.local` (same prefix + effort), Google
//!   Interactions (stateless), and non-Claude Anthropic (no cache breakpoints).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const Agent = @import("agent.zig").Agent;
const Provider = @import("provider.zig").Provider;
const server_compact = @import("agent_server_compact.zig");
const server_task = @import("server_compact_task.zig");
const cache_fork = @import("cache_fork.zig");
const compact_cut = @import("compact_cut.zig");
const agent_compact = @import("agent_compact.zig");
const handoff_note = @import("compact_handoff_note.zig");
const http = @import("http.zig");
const http_headers = @import("http_headers.zig");
const main_mod = @import("main.zig");
const parse = @import("async_compact_parse.zig");
pub const prefixFingerprint = parse.prefixFingerprint;

pub const Mode = enum { none, standalone_responses, instream_responses, fork_summary, plain_summary };

pub const SendFn = *const fn (gpa: Allocator, io: Io, provider: Provider, body: []const u8, conv: ?[]const u8) anyerror![]u8;

/// Opt-in configuration (CLI `--async-compact`, `GRAFF_ASYNC_COMPACT`, or settings).
pub var enabled: bool = false;
pub var cli_set: bool = false;
pub var env_set: bool = false;
pub var pct_env_set: bool = false;
pub var trigger_pct: u8 = 85;
pub const min_trigger_pct: u8 = 50;
pub const max_trigger_pct: u8 = 98;

/// Injectable HTTP sender for deterministic unit tests (never set in production).
pub var test_send: ?SendFn = null;

/// Thread-local flag telling OpenAI Chat & Responses body writers to keep the
/// session's reasoning effort during a forked background compaction request.
threadlocal var g_keep_prefix_effort: bool = false;

pub fn keepPrefixEffort() bool {
    return g_keep_prefix_effort;
}

pub fn prewarmThreshold(compact_at: u64) u64 {
    if (compact_at == 0) return 0;
    return compact_at * trigger_pct / 100;
}

pub fn parsePct(raw: []const u8) ?u8 {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t"), "%");
    const n = std.fmt.parseInt(u8, std.mem.trim(u8, trimmed, " \t"), 10) catch return null;
    return if (n >= min_trigger_pct and n <= max_trigger_pct) n else null;
}

pub fn applyEnv(raw_enabled: ?[]const u8, raw_pct: ?[]const u8) void {
    if (raw_enabled) |v| if (!cli_set) {
        const trimmed = std.mem.trim(u8, v, " \t");
        if (trimmed.len > 0) {
            env_set = true;
            const on = std.mem.eql(u8, trimmed, "1") or std.ascii.eqlIgnoreCase(trimmed, "true") or
                std.ascii.eqlIgnoreCase(trimmed, "on") or std.ascii.eqlIgnoreCase(trimmed, "yes");
            const off = std.mem.eql(u8, trimmed, "0") or std.ascii.eqlIgnoreCase(trimmed, "false") or
                std.ascii.eqlIgnoreCase(trimmed, "off") or std.ascii.eqlIgnoreCase(trimmed, "no");
            if (on) enabled = true else if (off) enabled = false;
        }
    };
    if (raw_pct) |v| {
        if (parsePct(v)) |pct| {
            pct_env_set = true;
            trigger_pct = pct;
        }
    }
}

pub fn loadSettings(io: Io, arena: Allocator) void {
    loadSettingsFrom(io, Io.Dir.cwd(), arena);
}

pub fn loadSettingsFrom(io: Io, dir: Io.Dir, arena: Allocator) void {
    const data = dir.readFileAlloc(io, ".harness/settings.json", arena, .limited(64 * 1024)) catch return;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, data, .{}) catch return;
    if (parsed != .object) return;
    if (!cli_set and !env_set) {
        if (parsed.object.get("async_compaction")) |v| if (v == .bool) {
            enabled = v.bool;
        };
    }
    if (!pct_env_set) {
        if (parsed.object.get("async_compaction_pct")) |v| if (v == .integer and v.integer >= min_trigger_pct and v.integer <= max_trigger_pct) {
            trigger_pct = @intCast(v.integer);
        };
    }
}

pub fn selectMode(self: *Agent) Mode {
    if (self.sub or self.review_mode or self.compaction_request) return .none;
    if (@import("orchestrator_mode.zig").g_executor_seat) return .none;
    if (server_compact.armFor(self)) {
        if (self.provider.serverCompactUrl() != null) return .standalone_responses;
        return switch (server_compact.manualRoute(self.provider)) {
            .standalone => .standalone_responses,
            .in_stream => .instream_responses,
            .local => if (cache_fork.warm(self)) .fork_summary else .plain_summary,
        };
    }
    if (self.provider.serverCompactUrl() != null) return .standalone_responses;
    return if (cache_fork.warm(self)) .fork_summary else .plain_summary;
}

const Status = enum { running, ready, failed };

const Job = struct {
    gpa: Allocator,
    io: Io,
    client: *std.http.Client,
    mode: Mode,
    provider_id_hash: u64,
    model_hash: u64,
    provider_kind: Provider.Kind,
    history_rewrites: u32,
    snap_len: usize,
    snap_tail_fp: u64,
    // Request payload owned by gpa, freed once worker finishes or on destroy.
    provider: Provider,
    url_owned: []u8,
    id_owned: []u8,
    model_owned: []u8,
    key_owned: []u8,
    body: []u8,
    conv: ?[]u8,
    run_budget: ?*@import("run_budget.zig").RunBudget,
    cancel: std.atomic.Value(bool) = .init(false),
    status: std.atomic.Value(u8) = .init(@backingInt(Status.running)),
    thread: ?std.Thread = null,
    // Results owned by gpa (no cross-arena pointers).
    summary_text: ?[]u8 = null,
    server_resp_json: ?[]u8 = null,
    err_name: []const u8 = "",

    fn destroy(self: *Job) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.gpa.free(self.url_owned);
        self.gpa.free(self.id_owned);
        self.gpa.free(self.model_owned);
        self.gpa.free(self.key_owned);
        self.gpa.free(self.body);
        if (self.conv) |c| self.gpa.free(c);
        if (self.summary_text) |s| self.gpa.free(s);
        if (self.server_resp_json) |j| self.gpa.free(j);
        self.gpa.destroy(self);
    }
};

const Slot = struct { key: usize, job: *Job };

var g_mu: std.atomic.Value(bool) = .init(false);
var g_slots: std.ArrayList(Slot) = .empty;
const g_alloc = std.heap.page_allocator;

fn lock() void {
    while (g_mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn unlock() void {
    g_mu.store(false, .release);
}

fn takeSlot(key: usize) ?*Job {
    lock();
    defer unlock();
    for (g_slots.items, 0..) |s, i| {
        if (s.key == key) return g_slots.orderedRemove(i).job;
    }
    return null;
}

fn hasSlotFor(key: usize, rewrites: u32) bool {
    lock();
    defer unlock();
    for (g_slots.items) |s| {
        if (s.key == key and s.job.history_rewrites == rewrites) return true;
    }
    return false;
}

fn putSlot(key: usize, job: *Job) void {
    var evicted: ?*Job = null;
    lock();
    for (g_slots.items) |*s| {
        if (s.key == key) {
            evicted = s.job;
            s.job = job;
            unlock();
            if (evicted) |old| {
                old.cancel.store(true, .release);
                old.destroy();
            }
            return;
        }
    }
    g_slots.append(g_alloc, .{ .key = key, .job = job }) catch {
        unlock();
        job.destroy();
        return;
    };
    unlock();
}

pub fn hasPendingForTest(self: *const Agent) bool {
    lock();
    defer unlock();
    const key = @intFromPtr(self);
    for (g_slots.items) |s| if (s.key == key) return true;
    return false;
}

fn budgetHasHeadroom(self: *const Agent) bool {
    const b = self.run_budget orelse return true;
    if (b.max_model_calls != 0 and b.model_calls.load(.acquire) + 2 >= b.max_model_calls) return false;
    if (b.max_model_attempts != 0 and b.model_attempts.load(.acquire) + 2 >= b.max_model_attempts) return false;
    return true;
}

const BuiltRequest = struct { url: []const u8, body: []u8, conv: ?[]u8 };

/// Build the complete HTTP request synchronously on the owner thread using an
/// isolated stack copy of `self`. Never mutates `self`.
pub fn buildRequest(self: *Agent, arena: Allocator, mode: Mode, snap_len: usize) !BuiltRequest {
    var conv_buf: [96]u8 = undefined;
    const conv_slice = http_headers.requestCacheKey(self.io, self.label, self, self.provider, &conv_buf);
    const conv: ?[]u8 = if (conv_slice.len > 0) try self.gpa.dupe(u8, conv_slice) else null;
    errdefer if (conv) |c| self.gpa.free(c);

    var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch_state.deinit();

    var tmp = self.*;
    tmp.arena = arena;
    tmp.scratch_arena = &scratch_state;
    tmp.message_mutation_arena = arena;
    tmp.codex_ws = null;
    tmp.codex_prev_id = null;
    tmp.codex_sent_upto = 0;
    tmp.ix_chain = .{};
    tmp.out = null;
    tmp.in = null;
    tmp.stream_quiet = true;
    tmp.compaction_request = true;
    tmp.server_compaction_request = (mode == .instream_responses);
    tmp.last_request_context_overflow = false;
    tmp.run_budget = null;

    var msgs = std.json.Array.init(arena);
    try msgs.ensureTotalCapacity(snap_len + 1);
    for (self.messages.items[0..snap_len]) |item| msgs.appendAssumeCapacity(try agent_compact.cloneJsonValue(arena, item));
    tmp.messages = msgs;

    if (mode == .standalone_responses) {
        const url = self.provider.serverCompactUrl() orelse try server_compact.compactEndpoint(arena, self.provider.url);
        const body = try server_compact.compactBody(&tmp);
        return .{ .url = url, .body = body, .conv = conv };
    }

    const fork = (mode == .fork_summary);
    if (mode != .instream_responses) {
        const req_text = try handoff_note.summaryRequest(arena, &tmp);
        try tmp.messages.append(try @import("messages.zig").textMessage(arena, "user", req_text));
        if (!fork and tmp.provider.kind == .responses) _ = agent_compact.dropPriorTurnReasoning(&tmp);
    }

    if (fork) _ = cache_fork.begin(&tmp);
    defer if (fork) cache_fork.end();
    const keep_effort = (mode == .fork_summary and tmp.provider.kind == .openai) or
        (mode == .plain_summary and tmp.provider.kind == .responses);
    const saved_keep = g_keep_prefix_effort;
    g_keep_prefix_effort = keep_effort;
    defer g_keep_prefix_effort = saved_keep;

    const tools: ?[]const u8 = if (mode == .instream_responses) blk: {
        break :blk if (tmp.text_only and !tmp.synthesis.keepsCatalog(&tmp)) null else tmp.toolsJson();
    } else if (fork or tmp.provider.kind == .responses)
        (if (tmp.text_only) null else tmp.toolsJson())
    else
        null;

    const stream = (tmp.provider.kind == .responses);
    const body = try tmp.buildBody(tools, false, stream, false);
    return .{ .url = self.provider.url, .body = body, .conv = conv };
}

fn workerMain(job: *Job) void {
    var permit: ?@import("run_budget.zig").Permit = if (job.run_budget) |b|
        (b.acquire(job.io, 0, .compaction) catch {
            job.err_name = "RunBudgetExhausted";
            job.status.store(@backingInt(Status.failed), .release);
            return;
        })
    else
        null;
    defer if (permit) |*p| p.release();
    if (job.cancel.load(.acquire)) {
        job.status.store(@backingInt(Status.failed), .release);
        return;
    }
    const resp = (if (test_send) |f| f(job.gpa, job.io, job.provider, job.body, job.conv) else http.postWatched(job.gpa, job.io, job.client, job.provider, job.body, job.conv)) catch |err| {
        job.err_name = @errorName(err);
        job.status.store(@backingInt(Status.failed), .release);
        return;
    };
    defer job.gpa.free(resp);
    if (job.cancel.load(.acquire)) {
        job.status.store(@backingInt(Status.failed), .release);
        return;
    }
    var arena_state = std.heap.ArenaAllocator.init(job.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    switch (job.mode) {
        .standalone_responses, .instream_responses => {
            const parsed = parse.parseServerResponse(job.mode == .standalone_responses, a, resp) catch |err| {
                job.err_name = @errorName(err);
                job.status.store(@backingInt(Status.failed), .release);
                return;
            };
            job.server_resp_json = job.gpa.dupe(u8, parsed) catch {
                job.status.store(@backingInt(Status.failed), .release);
                return;
            };
        },
        .fork_summary, .plain_summary => {
            const text = parse.parseSummaryJson(job.provider_kind, a, resp) catch |err| {
                job.err_name = @errorName(err);
                job.status.store(@backingInt(Status.failed), .release);
                return;
            };
            job.summary_text = job.gpa.dupe(u8, text) catch {
                job.status.store(@backingInt(Status.failed), .release);
                return;
            };
        },
        .none => {
            job.status.store(@backingInt(Status.failed), .release);
            return;
        },
    }
    job.status.store(@backingInt(Status.ready), .release);
}

pub fn maybeStart(self: *Agent) void {
    if (!enabled or self.sub or self.compaction_request or self.last_request_context_overflow or self.compact_pin_degraded) return;
    if (self.provider.compactAt() == 0) return;
    const eff = self.effectiveContextTokens();
    if (eff < prewarmThreshold(self.provider.compactAt()) or eff >= self.provider.compactAt()) return;
    if (!budgetHasHeadroom(self)) return;
    const key = @intFromPtr(self);
    if (hasSlotFor(key, self.history_rewrites)) return;
    const mode = selectMode(self);
    if (mode == .none) return;
    const snap_len = parse.chooseSnapshotEnd(self.gpa, self.provider.kind, self.messages.items) orelse return;

    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const req = buildRequest(self, arena_state.allocator(), mode, snap_len) catch return;
    errdefer {
        self.gpa.free(req.body);
        if (req.conv) |c| self.gpa.free(c);
    }
    const job = self.gpa.create(Job) catch return;
    const url_owned = self.gpa.dupe(u8, req.url) catch {
        self.gpa.destroy(job);
        return;
    };
    const id_owned = self.gpa.dupe(u8, self.provider.id) catch {
        self.gpa.free(url_owned);
        self.gpa.destroy(job);
        return;
    };
    const model_owned = self.gpa.dupe(u8, self.provider.model) catch {
        self.gpa.free(id_owned);
        self.gpa.free(url_owned);
        self.gpa.destroy(job);
        return;
    };
    const key_owned = self.gpa.dupe(u8, self.provider.api_key) catch {
        self.gpa.free(model_owned);
        self.gpa.free(id_owned);
        self.gpa.free(url_owned);
        self.gpa.destroy(job);
        return;
    };
    var p = self.provider;
    p.url = url_owned;
    p.id = id_owned;
    p.model = model_owned;
    p.api_key = key_owned;
    job.* = .{
        .gpa = self.gpa,
        .io = self.io,
        .client = self.client,
        .mode = mode,
        .provider_id_hash = std.hash.Wyhash.hash(0x7069, self.provider.id),
        .model_hash = std.hash.Wyhash.hash(0x6d6f, self.provider.model),
        .provider_kind = self.provider.kind,
        .history_rewrites = self.history_rewrites,
        .snap_len = snap_len,
        .snap_tail_fp = prefixFingerprint(self.messages.items, snap_len),
        .provider = p,
        .url_owned = url_owned,
        .id_owned = id_owned,
        .model_owned = model_owned,
        .key_owned = key_owned,
        .body = req.body,
        .conv = req.conv,
        .run_budget = self.run_budget,
    };
    job.thread = std.Thread.spawn(.{}, workerMain, .{job}) catch {
        job.destroy();
        return;
    };
    putSlot(key, job);
    if (self.tracer) |tr| tr.note("async_compact", @tagName(mode));
}

pub fn tryAdopt(self: *Agent) bool {
    const job = takeSlot(@intFromPtr(self)) orelse return false;
    defer job.destroy();
    if (@import("agent_interrupt.zig").foregroundInterrupted(self)) {
        job.cancel.store(true, .release);
        return false;
    }
    if (job.thread) |t| {
        t.join();
        job.thread = null;
    }
    if (job.status.load(.acquire) != @backingInt(Status.ready)) return false;
    if (job.history_rewrites != self.history_rewrites) return false;
    if (job.provider_kind != self.provider.kind or
        job.provider_id_hash != std.hash.Wyhash.hash(0x7069, self.provider.id) or
        job.model_hash != std.hash.Wyhash.hash(0x6d6f, self.provider.model)) return false;
    if (self.messages.items.len < job.snap_len) return false;
    if (prefixFingerprint(self.messages.items, job.snap_len) != job.snap_tail_fp) return false;
    if (compact_cut.pinOpening(self.messages.items[0..job.snap_len]) != null) return false;
    const delta = self.messages.items[job.snap_len..];
    if (parse.deltaStartsOrphaned(delta)) return false;
    if (self.provider.kind == .responses and !server_task.paired(self.gpa, delta)) return false;
    if (self.provider.compactAt() > 0 and compact_cut.suffixTokens(self.messages.items, job.snap_len) >= self.provider.compactAt()) return false;

    const msg_alloc = self.historyAlloc();
    switch (job.mode) {
        .fork_summary, .plain_summary => {
            const summary = job.summary_text orelse return false;
            const discarded = self.messages.items[0..job.snap_len];
            const keep_start = @min(job.snap_len, compact_cut.recentContextStart(discarded, agent_compact.recent_context_tokens));
            const handoff_text = agent_compact.handoffMessage(self, summary, discarded) catch return false;
            const handoff = @import("session_wake.zig").handoffMessage(msg_alloc, self.provider.kind, handoff_text) catch return false;
            var fresh = std.json.Array.init(msg_alloc);
            fresh.append(handoff) catch return false;
            fresh.appendSlice(self.messages.items[keep_start..]) catch return false;
            self.messages = fresh;
            self.compact_summary_failures = 0;
            self.last_context_tokens = 0;
            self.context_local_tokens = 0;
            self.goal_note_fp = 0;
            @import("history_gen.zig").note(self, .compaction);
            self.closeCodexWs();
            self.ix_chain.clear();
            @import("prompts.zig").noteSessionCompacted(self, self.arena);
            @import("hot_context.zig").afterCompact(self);
            self.reclaimMessages();
            @import("acp_compaction.zig").completedNow(!self.sub and self.call_kind != .title);
        },
        .standalone_responses, .instream_responses => {
            const raw = job.server_resp_json orelse return false;
            const parsed = std.json.parseFromSliceLeaky(Value, msg_alloc, raw, .{ .allocate = .alloc_always }) catch return false;
            var fresh = std.json.Array.init(msg_alloc);
            var window: @import("compaction_window.zig").State = .{};
            if (job.mode == .standalone_responses) {
                if (parsed != .object) return false;
                const output = parsed.object.get("output") orelse return false;
                if (output != .array or output.array.items.len == 0) return false;
                window = @import("compaction_window.zig").State.canonical(self.gpa, output.array.items) catch return false;
                fresh.appendSlice(output.array.items) catch return false;
            } else {
                fresh.append(parsed) catch return false;
            }
            if (delta.len == 0) server_task.carry(self.messages.items[0..job.snap_len], &fresh) catch return false;
            fresh.appendSlice(delta) catch return false;
            @import("compaction_checkpoint.zig").preserve(self, self.messages.items[0..job.snap_len], fresh.items[0 .. fresh.items.len - delta.len]) catch return false;
            self.messages = fresh;
            self.compaction_window = window;
            server_task.installed(self);
            @import("hot_context.zig").afterCompact(self);
            self.closeCodexWs();
            self.reclaimMessages();
            @import("acp_compaction.zig").completedNow(!self.sub and self.call_kind != .title);
        },
        .none => return false,
    }
    if (self.tracer) |tr| tr.note("async_compact", "adopted");
    if (!main_mod.json_mode and @import("repl.zig").g_debug)
        self.say("[adopted background compaction ({s})]\n", .{@tagName(job.mode)}) catch {};
    return true;
}

pub fn invalidate(self: *const Agent) void {
    const job = takeSlot(@intFromPtr(self)) orelse return;
    job.cancel.store(true, .release);
    job.destroy();
}

pub fn cancelAndJoin(self: *const Agent) void {
    invalidate(self);
}

pub fn resetForTest() void {
    while (true) {
        lock();
        const job = if (g_slots.items.len > 0) g_slots.orderedRemove(0).job else null;
        unlock();
        if (job) |j| {
            j.cancel.store(true, .release);
            j.destroy();
        } else break;
    }
    test_send = null;
    enabled = false;
    cli_set = false;
    env_set = false;
    pct_env_set = false;
    trigger_pct = 85;
}
