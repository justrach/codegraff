//! Folded native tools: #416's two-phase exposure applied to the harness's
//! OWN power tools, not just MCP servers.
//!
//! The interactive root catalog measured 42,851 bytes of tool JSON in every
//! request — 77% of the wire body (GRAFF_REQ_STATS), with native specs alone
//! at ~26k bytes. opencode's TUI ships one lean surface for both modes; our
//! REPL paid for workflow/imagegen/learn/eval schemas on EVERY turn whether
//! or not the session ever called them. The fix is the meta-tool pattern the
//! user named: these tools register name + one-line description + a
//! placeholder schema up front, and `load_tool_schemas` (already the MCP
//! meta arm) returns the real schema and enables them on demand.
//!
//! Same two invariants as #416, for the same reasons:
//!  - consent is untouched: the refusal lives in exec.zig's guard chain,
//!    DOWNSTREAM of agent_tool_gate.gateTool, so deferral can only subtract
//!    a call consent already allowed, never add one;
//!  - the enable path needs no catalog re-render: the real schema rides the
//!    load_tool_schemas RESULT, exactly like the MCP half.
//!
//! The loaded set has writers on several threads: load_tool_schemas runs
//! inline on the orchestrator, but exec's gateExec auto-loads a folded call on
//! the pool thread running it, and one response can carry several. Every
//! access goes through `g_loaded`'s lock; readers that iterate take a snapshot.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const mcp_schema_gate = @import("mcp_schema_gate.zig"); // shortDesc + placeholder_schema: one deferral style for both halves
const checked = @import("checked.zig");

/// GRAFF_NO_NATIVE_FOLD turns the fold off (session_settings) — the full
/// power-tool schemas return to every request, the pre-fold behavior.
pub var enabled = true;

/// The folded set: tools an interactive session reaches for LATE if at all,
/// plus the deliberate-act tools whose first use tolerates one load call —
/// measured (GRAFF_REQ_STATS top-5) at ~9.5k bytes of every request, with
/// subagent alone at 5,052 (26% of the tools surface).
/// Deliberately NOT here: the every-turn loop (shell, the file tools, codedb),
/// loop control (ask_user, attempt_completion), and the meta arm itself
/// (load_tool_schemas must stay callable to unfold these). Subagents are
/// exempt at the call gates: their catalogs are comptime-baked full surfaces,
/// so refusing them would be incoherent.
pub const folded = [_][]const u8{
    "workflow",
    "imagegen",
    "learn_candidate",
    "eval",
    "clock_sleep",
    "subagent",
    "todo_write",
    "todo_read",
    "peer_message",
    "workspace",
    "note_constraint",
    "agent_output",
    "skill",
    "webfetch",
    // ADR 0224: rare on the root turn loop, measured as a cost win against a
    // reference harness with pass rate held. A confident call auto-loads, and
    // the spill marker spells out read_tool_result's arguments.
    "render_html",
    "agent_message",
    "install_agent_tool",
    "read_tool_result",
    "subagent_resume",
    "schedule_task",
    "lsp",
    "python_repl",
    "web_qa",
    // ADR 0022 / 0140: isFolded is false under --old so the structured-only
    // catalog stays byte-stable. While available, rlm is on the catalog
    // from turn one — no batch-size or compactAt gate.
    "rlm",
};

/// A name test only, independent of whether the fold is on.
/// `rlm` joins the stack while available (default); `--old` drops it so the
/// structured-only catalog and the meta-tool listing stay unchanged.
pub fn isFolded(name: []const u8) bool {
    if (std.mem.eql(u8, name, "rlm")) return @import("rlm_spec.zig").available.load(.monotonic);
    // The workspace ships skills (its catalog is in the prompt): loading one
    // is the task's first step, so `skill` is not worth a load_tool_schemas trip.
    if (std.mem.eql(u8, name, "skill") and @import("skill_docs.zig").g_workspace_skills) return false;
    // A lean scored run cannot finish without `eval`, and lean hides the
    // listing that advertises folded tools (ADR 0394).
    if (std.mem.eql(u8, name, "eval") and @import("no_local_tools.zig").leanEval()) return false;
    for (folded) |tool| {
        if (std.mem.eql(u8, name, tool)) return true;
    }
    return false;
}

/// `--rlm` sets `g_cli_forced` so /new keeps the schema loaded. Listing
/// itself follows `available` (ADR 0140), not a batch or compactAt gate.
var g_showcased: bool = false;
var g_cli_forced: bool = false;

/// GRAFF_RLM_CONTEXT. Unset = 50% of `compactAt`. `0`/`off` disables.
/// `1`–`100` or `50%` is a percent of compactAt; `32k` / `32768` is an
/// absolute token floor. Zhang's 32k is an RL curriculum, not the default.
pub var g_context_off: bool = false;
pub var g_context_pct: ?u8 = null;
pub var g_context_tokens: ?u64 = null;

pub fn resetContextKnob() void {
    g_context_off = false;
    g_context_pct = null;
    g_context_tokens = null;
}

pub fn applyContextEnv(v: []const u8) void {
    const t = std.mem.trim(u8, v, " \t");
    if (t.len == 0) return;
    if (std.mem.eql(u8, t, "0") or std.ascii.eqlIgnoreCase(t, "off") or
        std.ascii.eqlIgnoreCase(t, "false") or std.ascii.eqlIgnoreCase(t, "no"))
    {
        g_context_off = true;
        g_context_pct = null;
        g_context_tokens = null;
        return;
    }
    g_context_off = false;
    if (std.mem.endsWith(u8, t, "%")) {
        if (std.fmt.parseInt(u8, std.mem.trim(u8, t[0 .. t.len - 1], " \t"), 10)) |n| {
            if (n > 0) g_context_pct = @min(n, 100);
            g_context_tokens = null;
        } else |_| {}
        return;
    }
    var num = t;
    var mul: u64 = 1;
    if (t.len > 1 and (t[t.len - 1] == 'k' or t[t.len - 1] == 'K')) {
        num = t[0 .. t.len - 1];
        mul = 1000;
    }
    const n = std.fmt.parseInt(u64, std.mem.trim(u8, num, " \t"), 10) catch return;
    if (n == 0) return;
    if (mul == 1 and n <= 100) {
        g_context_pct = @intCast(n);
        g_context_tokens = null;
    } else {
        g_context_tokens = n * mul;
        g_context_pct = null;
    }
}

/// Named threshold on the existing compact meter. `null` = disabled.
pub fn contextThreshold(compact_at: u64) ?u64 {
    if (g_context_off) return null;
    if (g_context_tokens) |abs| return abs;
    if (compact_at == 0) return null;
    const pct: u64 = g_context_pct orelse 50;
    return compact_at * pct / 100;
}

/// Kept so callers in agent.zig still compile. ADR 0140: compactAt never
/// gates listing — rlm is already advertised when available.
pub fn noticeContext(_: u64, _: u64) bool {
    return false;
}

/// Lean/small turns hide rlm until a showcase. An explicit request for the
/// REPL or persistent bindings is a predictable discovery path without
/// advertising it on every short task.
pub fn noticeExplicit(text: []const u8) bool {
    if (listed() or !@import("rlm_spec.zig").available.load(.monotonic)) return false;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n,.;:!?()[]{}\"'`");
    var saw = false;
    while (words.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "rlm")) {
            saw = true;
            break;
        }
    }
    if (!saw) return false;
    showcaseRlm();
    markLoaded("rlm");
    return true;
}

/// Folded-native listing: advertised whenever rlm is on (ADR 0140).
pub fn listed() bool {
    return @import("rlm_spec.zig").available.load(.monotonic);
}

pub fn showcaseRlm() void {
    if (!@import("rlm_spec.zig").available.load(.monotonic)) return;
    g_showcased = true;
}

/// `--rlm` / `setFromCli(true)`: schema on the first catalog, sPTC live.
pub fn showcaseFromCli() void {
    if (!@import("rlm_spec.zig").available.load(.monotonic)) return;
    g_showcased = true;
    g_cli_forced = true;
    markLoaded("rlm");
}

/// `/new` and `/clear`: hide a session-discovered showcase. `--rlm` sticks.
pub fn resetSession() void {
    if (g_cli_forced) return;
    g_showcased = false;
    unmark("rlm");
}

/// Test + `--old` path: drop CLI-forced showcase too.
pub fn resetRlmDiscovery() void {
    g_cli_forced = false;
    g_showcased = false;
    unmark("rlm");
}

pub fn unloadForTest(name: []const u8) void {
    unmark(name);
}

fn unmark(name: []const u8) void {
    const removed = blk: {
        const g = g_loaded.lock();
        defer g.release();
        const s = g.get();
        const i = s.index(name) orelse break :blk false;
        if (i + 1 < s.len) {
            s.names_buf[i] = s.names_buf[s.len - 1];
            s.seqs[i] = s.seqs[s.len - 1];
        }
        s.len -= 1;
        break :blk true;
    };
    if (removed) bumpCatalogEpoch();
}

/// Kept so callers in agent_tools still compile. ADR 0140: a native batch
/// never gates listing — rlm is already advertised when available.
pub fn noticeWideNative(_: []const []const u8) bool {
    return false;
}

/// Whether the fold is live at all — hiddenSpec consults this so
/// load_tool_schemas stays advertised while ANY folded tool exists.
pub fn anyFolded() bool {
    return enabled;
}

/// Loaded folded natives in load order, each with its admission sequence.
pub const Loaded = struct {
    names_buf: [folded.len][]const u8 = undefined,
    seqs: [folded.len]usize = undefined,
    len: usize = 0,

    pub fn names(self: *const Loaded) []const []const u8 {
        return self.names_buf[0..self.len];
    }

    pub fn seqOf(self: *const Loaded, name: []const u8) ?usize {
        return self.seqs[self.index(name) orelse return null];
    }

    fn index(self: *const Loaded, name: []const u8) ?usize {
        for (self.names(), 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        return null;
    }
};
var g_loaded: checked.Mutex(Loaded) = .init(.{});

/// A copy of the loaded set, consistent as of one moment.
pub fn snapshot() Loaded {
    const g = g_loaded.lock();
    defer g.release();
    return g.get().*;
}

/// Tests that reset the process-wide set put the old one back with this.
pub fn restoreForTest(saved: Loaded) void {
    const g = g_loaded.lock();
    defer g.release();
    g.get().* = saved;
}

var g_catalog_epoch: std.atomic.Value(u64) = .init(1);

pub fn catalogEpoch() u64 {
    return g_catalog_epoch.load(.acquire);
}

pub fn bumpCatalogEpoch() void {
    _ = g_catalog_epoch.fetchAdd(1, .acq_rel);
}

pub fn isLoaded(name: []const u8) bool {
    const g = g_loaded.lock();
    defer g.release();
    return g.get().index(name) != null;
}

/// load_tool_schemas on the orchestrator, and gateExec on pool threads.
/// Callers pass slices into per-turn JSON (freed arena memory), so storing
/// them would dangle across turns (#480-family segfault in isLoaded); the
/// load path only admits folded names, so canonicalize to the static entry.
pub fn markLoaded(name: []const u8) void {
    const tool = for (folded) |tool| {
        if (std.mem.eql(u8, name, tool)) break tool;
    } else return;
    const added = blk: {
        const g = g_loaded.lock();
        defer g.release();
        const s = g.get();
        if (s.index(tool) != null or s.len >= s.names_buf.len) break :blk false;
        s.names_buf[s.len] = tool;
        s.seqs[s.len] = mcp_schema_gate.nextSeq();
        s.len += 1;
        break :blk true;
    };
    if (added) bumpCatalogEpoch();
}

/// Whether calling `name` right now must be refused (exec.zig layer 2);
/// schema.zig layer 1 skips the spec entirely while this holds (zero stubs).
pub fn blocked(name: []const u8) bool {
    return enabled and isFolded(name) and !isLoaded(name);
}

/// Replace session selections while retaining an explicit CLI RLM request.
pub fn clearLoadedSession() void {
    restoreForTest(.{});
    g_showcased = g_cli_forced;
    bumpCatalogEpoch();
    if (g_cli_forced) markLoaded("rlm");
}

/// The session's loaded folded natives, in load order (schema.zig's stable
/// tail appends them after the stable head — load order keeps it append-only).
pub fn loadSeq(name: []const u8) ?usize {
    const g = g_loaded.lock();
    defer g.release();
    return g.get().seqOf(name);
}

/// GRAFF_STABLE_CATALOG tail (schema.zig renderRootTools, #476): every tool
/// whose schema has loaded this session, appended in LOAD ORDER after the
/// stable catalog head — natives and MCP tools share one admission sequence.
/// Append-only keeps the head's bytes, but the tail still changes the tools
/// array, and tools serialize before every message: on OpenAI's Responses
/// caching, whose breakpoints sit at message ends, the next request misses.
/// Codex hides the tail behind hosted tool search (defer_loading); the ChatGPT
/// plan route moves it into additional_tools input items (additional_tools.zig).
pub fn renderLoadedTail(s: *std.json.Stringify, kind: @import("provider.zig").Provider.Kind, out: Allocator, mcp_tools: []const @import("mcp.zig").Tool) !void {
    const schema_mod = @import("schema.zig");
    const mcp = @import("mcp.zig");
    const Entry = struct { seq: usize, native: ?[]const u8 = null, external: ?mcp.Tool = null };
    var loaded: std.ArrayList(Entry) = .empty;
    const natives = snapshot();
    for (natives.names(), natives.seqs[0..natives.len]) |name, seq| {
        if (std.mem.eql(u8, name, "rlm") and @import("rlm_spec.zig").available.load(.monotonic)) continue;
        try loaded.append(out, .{ .seq = seq, .native = name });
    }
    for (mcp_tools) |m| if (mcp_schema_gate.policyDeferred(mcp_tools, m)) {
        if (mcp_schema_gate.loadSeq(m.qualified_name)) |seq| try loaded.append(out, .{ .seq = seq, .external = m });
    };
    @import("stable_sort.zig").sort(Entry, loaded.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.seq < b.seq;
        }
    }.lt);
    for (loaded.items) |entry| {
        if (entry.native) |name| {
            const spec = (try findRootSpec(out, name)) orelse continue;
            try schema_mod.writeToolEntry(s, kind, spec.name, spec.desc, .{ .raw = spec.schema });
        } else if (entry.external) |m| try schema_mod.writeToolEntry(s, kind, m.qualified_name, m.description, .{ .value = m.input_schema });
    }
}

/// Whether the root catalog skips this native spec at render: folded and not
/// yet loaded — or, under GRAFF_STABLE_CATALOG, folded at all (the loaded
/// schema already rides the load result; a re-render would bust the prefix
/// cache the mode exists to protect, #476).
pub fn catalogSkips(name: []const u8) bool {
    if (!enabled) return false;
    // ADR 0140: when rlm is on, keep it on the catalog so the first turn
    // can use it. --old still hides. No batch-size or compactAt gate.
    if (std.mem.eql(u8, name, "rlm") and @import("rlm_spec.zig").available.load(.monotonic)) return false;
    if (mcp_schema_gate.g_stable_catalog) return isFolded(name);
    return blocked(name);
}

/// Same refusal style as mcp_schema_gate.refusalText: name the fix, not just
/// the block, so the model loads instead of retrying.
pub fn refusalText(gpa: Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        gpa,
        "{s} is registered but its schema is not loaded, so it cannot be called yet. " ++
            "Call {s} with {{\"tools\": [\"{s}\"]}} first — that returns the full input schema and enables the tool " ++
            "for the rest of this session — then call {s} again with arguments matching that schema. " ++
            "This is a context-cost deferral only; it does not change approvals or trust.",
        .{ name, mcp_schema_gate.tool_name, name, name },
    );
}

/// agent_tools' meta path and exec's gateExec share this: a confident call
/// to a folded tool loads it in place of the old refusal (user direction —
/// the refuse → load → retry dance cost a round trip, and the eval/review
/// flows' blind eval calls starved on it: test-review-mode RunBudgetExhausted).
pub fn markIfFolded(name: []const u8) void {
    if (blocked(name)) markLoaded(name);
}

/// exec.zig layer 2 as one expression for the guard chain. A call to a
/// folded, not-yet-loaded tool AUTO-LOADS it and proceeds (user direction):
/// the tool is advertised in the deferred listing, the call itself shows the
/// model's intent, and the old refusal → load_tool_schemas → retry dance cost
/// a full round trip per tool per session. The load appends the spec to the
/// next request's catalog exactly as an explicit load would. Deliberately
/// positioned alongside the #416 refusal — downstream of
/// agent_tool_gate.gateTool, so consent is already settled either way. Yields
/// in plan mode: the read-only policy's gate must deliver its own refusal.
pub fn gateExec(gpa: Allocator, name: []const u8, from_sub: bool) ?@import("tools.zig").ToolOutput {
    _ = gpa;
    if (from_sub) return null; // subs are served comptime-baked full catalogs — nothing is folded for them
    if (@import("main.zig").plan_mode and !std.mem.eql(u8, name, "lsp")) return null;
    if (!blocked(name)) return null;
    markLoaded(name);
    return null;
}

/// The result half of a native load: the tool's REAL spec schema, rendered
/// into the load_tool_schemas result exactly like the MCP half's — the
/// catalog never re-renders. `real_schema` is the spec's raw JSON string.
pub fn loadResultText(arena: Allocator, name: []const u8, real_schema: []const u8) ![]u8 {
    markLoaded(name);
    return std.fmt.allocPrint(
        arena,
        "1 tool schema below is now loaded and callable for the rest of this session. Call it with arguments matching input_schema.\n{s}: {s}\n{s}",
        .{ name, real_schema, name },
    );
}

const native_fold_load = @import("native_fold_load.zig");
pub const findRootSpec = native_fold_load.findRootSpec;
pub const canLoadFoldedSpec = native_fold_load.canLoadFoldedSpec;
pub const advertisedFolded = native_fold_load.advertisedFolded;
pub const canonicalNativeName = native_fold_load.canonicalNativeName;
pub const isKnownNative = native_fold_load.isKnownNative;
pub const listDeferredNative = native_fold_load.listDeferredNative;
pub const fallbackNativeQuery = native_fold_load.fallbackNativeQuery;
pub const handleLoadNative = native_fold_load.handleLoadNative;

test "fold: the listed tools are blocked until loaded, everything else flows" {
    const saved = enabled;
    defer enabled = saved;
    enabled = true;
    // State leak guard: these tests share g_loaded with the process, so use a
    // name only this test folds... every folded name is shared state, so
    // assert on the pre-load state only for names no other test loads.
    try std.testing.expect(isFolded("workflow"));
    try std.testing.expect(isFolded("subagent")); // the 5 KB schema — biggest single fold win
    try std.testing.expect(!isFolded("bash"));
    try std.testing.expect(anyFolded());
    enabled = false;
    try std.testing.expect(!blocked("workflow"));
    try std.testing.expect(!anyFolded());
    enabled = true;
    if (!isLoaded("clock_sleep")) {
        try std.testing.expect(blocked("clock_sleep"));
        markLoaded("clock_sleep");
        try std.testing.expect(isLoaded("clock_sleep"));
        try std.testing.expect(!blocked("clock_sleep"));
    }
    // Subagents are exempt: their catalogs are comptime-baked full surfaces.
    try std.testing.expect(gateExec(std.testing.allocator, "workflow", true) == null);
    // A confident call to a folded tool auto-loads it instead of refusing
    // (user direction: the refuse → load → retry dance cost a round trip).
    if (!isLoaded("peer_message")) {
        try std.testing.expect(blocked("peer_message"));
        try std.testing.expect(gateExec(std.testing.allocator, "peer_message", false) == null);
        try std.testing.expect(isLoaded("peer_message"));
        try std.testing.expect(!blocked("peer_message"));
    }
    // A loaded name never double-registers.
    const before = snapshot().len;
    markLoaded("clock_sleep");
    try std.testing.expectEqual(before, snapshot().len);
}

test "fold refusal text names the load call, not just the block" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = try refusalText(a, "workflow");
    try std.testing.expect(std.mem.indexOf(u8, text, "load_tool_schemas") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"workflow\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "does not change approvals") != null);
    const loaded = try loadResultText(a, "eval", "{\"type\":\"object\"}");
    try std.testing.expect(std.mem.indexOf(u8, loaded, "{\"type\":\"object\"}") != null);
    try std.testing.expect(isLoaded("eval"));
}

test "explicit native loads rebuild the active provider catalog (#492)" {
    const provider_mod = @import("provider.zig");
    const FakeAgent = struct {
        arena: Allocator,
        provider: struct { kind: provider_mod.Provider.Kind } = .{ .kind = .anthropic },
        invalidations: usize = 0,
        rebuilds: usize = 0,

        pub fn invalidateRootTools(self: *@This()) void {
            self.invalidations += 1;
        }

        pub fn ensureRootTools(self: *@This(), kind: provider_mod.Provider.Kind) !void {
            try std.testing.expectEqual(provider_mod.Provider.Kind.anthropic, kind);
            self.rebuilds += 1;
        }
    };

    const saved_enabled = enabled;
    const saved_loaded = snapshot();
    defer {
        enabled = saved_enabled;
        restoreForTest(saved_loaded);
    }
    enabled = true;
    restoreForTest(.{});

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent: FakeAgent = .{ .arena = arena };
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"tools\":[\"workflow\"]}", .{});
    const result = (try handleLoadNative(&agent, input)) orelse return error.TestExpectedLoadResult;

    try std.testing.expect(!result.is_error);
    try std.testing.expect(isLoaded("workflow"));
    try std.testing.expectEqual(@as(usize, 1), agent.invalidations);
    try std.testing.expectEqual(@as(usize, 1), agent.rebuilds);
}

test {
    _ = @import("native_fold_rlm.zig");
    _ = @import("native_fold_threads_tests.zig");
}
