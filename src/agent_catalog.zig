//! Root/worker tool-catalog materialization. Split out of agent.zig (600-line ceiling).

const std = @import("std");
const Allocator = std.mem.Allocator;
const main_mod = @import("main.zig");
const schema = @import("schema.zig");
const no_local_tools = @import("no_local_tools.zig");
const surface = @import("tool_surface.zig");
const mcp = @import("mcp.zig");
const Provider = @import("provider.zig").Provider;
const Agent = @import("agent.zig").Agent;
const local_tools = @import("local_tools.zig");
const schedule = @import("schedule.zig");
const jev_tool = @import("jev_tool.zig");

fn withExtras(arena: Allocator, base: []const schema.ToolSpec, provider: Provider, lsp: @import("lsp_config.zig").Registry) ![]const schema.ToolSpec {
    const a = local_tools.catalogExtras(arena);
    const b = schedule.catalogExtras(arena);
    const c = jev_tool.catalogExtras(provider);
    const d = @import("lsp_catalog.zig").extras(lsp);
    const e = @import("python_repl.zig").catalogExtras();
    const f = @import("web_qa.zig").catalogExtras();
    if (a.len == 0 and b.len == 0 and c.len == 0 and d.len == 0 and e.len == 0 and f.len == 0) return base;
    const out = try arena.alloc(schema.ToolSpec, base.len + a.len + b.len + c.len + d.len + e.len + f.len);
    @memcpy(out[0..base.len], base);
    @memcpy(out[base.len..][0..a.len], a);
    @memcpy(out[base.len + a.len ..][0..b.len], b);
    @memcpy(out[base.len + a.len + b.len ..][0..c.len], c);
    @memcpy(out[base.len + a.len + b.len + c.len ..][0..d.len], d);
    @memcpy(out[base.len + a.len + b.len + c.len + d.len ..][0..e.len], e);
    @memcpy(out[base.len + a.len + b.len + c.len + d.len + e.len ..], f);
    return out;
}

/// ADR 0231: with no human to answer (`-p`, a piped session outside
/// --json/ACP) the root does not offer ask_user.
fn withoutAskUser(self: *const Agent, specs: []const schema.ToolSpec) ![]const schema.ToolSpec {
    if (!@import("ask_user.zig").g_no_human) return specs;
    var kept: std.ArrayList(schema.ToolSpec) = .empty;
    for (specs) |spec| if (!std.mem.eql(u8, spec.name, "ask_user")) try kept.append(self.arena, spec);
    return kept.items;
}

pub fn toolsJson(self: *const Agent) []const u8 {
    if (self.sub) {
        if (self.worker_tools.len != 0) return self.worker_tools; // ADR 0227
        if (main_mod.g_codedbpro_licensed) return slot(self);
        return schema.subToolsJson(self.provider.kind, no_local_tools.enabled);
    }
    return slot(self);
}

fn slot(self: *const Agent) []const u8 {
    return switch (self.provider.kind) {
        .anthropic => self.tools_anthropic,
        .openai => self.tools_openai,
        .responses => self.tools_responses,
        .interactions => self.tools_interactions,
    };
}

/// A registry or restored selection change invalidates every provider format.
/// The active format is rebuilt immediately; inactive formats remain lazy.
pub fn invalidateRootTools(self: *Agent) void {
    if (self.sub) return;
    @import("prompt_cache_hud.zig").noteBust(.tools);
    self.tools_anthropic = "";
    self.tools_openai = "";
    self.tools_responses = "";
    self.tools_interactions = "";
    self.tools_epoch = 0;
}

pub fn refreshMcp(self: *Agent) bool {
    if (self.sub) return false;
    const registry = self.registry orelse return false;
    if (!registry.catalog_dirty.swap(false, .acq_rel)) return false;
    if (!@import("catalog_deltas.zig").defersRebuild(self)) invalidateRootTools(self);
    return true;
}

pub fn ensureRootTools(self: *Agent, kind: Provider.Kind) !void {
    if (self.sub and !main_mod.g_codedbpro_licensed) return;
    _ = refreshMcp(self);
    const dest = switch (kind) {
        .anthropic => &self.tools_anthropic,
        .openai => &self.tools_openai,
        .responses => &self.tools_responses,
        .interactions => &self.tools_interactions,
    };
    if (dest.*.len != 0) return;
    if (!self.sub and @import("unharnessed_mode.zig").enabled()) {
        dest.* = try schema.renderRootTools(self.arena, kind, &@import("unharnessed_mode.zig").specs, &.{});
        self.tools_epoch = @import("native_fold.zig").catalogEpoch();
        return;
    }
    const specs = if (self.sub) blk_sub: {
        const sub_base = try surface.filterSpecs(@TypeOf(schema.base_specs[0]), self.arena, schema.base_specs[0..]);
        const fire = @import("fire_call.zig");
        if (!fire.available() or no_local_tools.enabled) break :blk_sub sub_base;
        const out = try self.arena.alloc(schema.ToolSpec, sub_base.len + fire.read_only_specs.len);
        @memcpy(out[0..sub_base.len], sub_base);
        @memcpy(out[sub_base.len..], &fire.read_only_specs);
        break :blk_sub out;
    } else blk: {
        @import("lsp_config.zig").root_enabled = self.lsp_registry.enabled();
        break :blk try withExtras(self.arena, try withoutAskUser(self, try schema.effectiveRootSpecs(self.arena)), self.provider, self.lsp_registry);
    };
    const connected: []const mcp.Tool = if (self.registry) |registry| blk: {
        const snapshot = try registry.snapshotTools(self.arena);
        break :blk if (self.sub) try surface.filterWorkerMcp(self.arena, snapshot) else snapshot;
    } else &.{};
    const rendered = try @import("shell_tool.zig").withPython(self.arena, try schema.renderRootTools(self.arena, kind, specs, connected)); // ADR 0242
    dest.* = try @import("gemini_turns.zig").withCompletionBatch(self.arena, rendered, self.provider.model); // ADR 0256
    if (!self.sub) self.tools_epoch = @import("native_fold.zig").catalogEpoch();
}

/// The startup and refresh paths must materialize the same child catalog.
/// An MCP load replaces the base array; append scoped native tools afterwards.
pub fn rebuildWorkerTools(self: *Agent) void {
    @import("worker_mcp.zig").inherit(self);
    @import("worker_web_qa.zig").offer(self);
    @import("worker_jev.zig").offer(self);
    @import("worker_finding_tool.zig").offer(self);
}

/// Rebuild cached catalogs when deferred tools auto-loaded (`gateExec`,
/// `markIfFolded`, `autoLoad`) or session load state changed (#492).
pub fn syncLoadedTools(self: *Agent, force: bool) !bool {
    const epoch = @import("native_fold.zig").catalogEpoch();
    if (self.sub) {
        if (!force and (self.registry == null or self.tools_epoch == epoch)) return false;
        rebuildWorkerTools(self);
        return true;
    }
    const epoch_stale = self.tools_epoch != 0 and self.tools_epoch != epoch;
    if (!force and !epoch_stale and !@import("additional_tools.zig").staleCatalog(self)) return false;
    invalidateRootTools(self);
    try ensureRootTools(self, self.provider.kind);
    return true;
}

test "invalidate without ensure leaves toolsJson empty; rebuild is a JSON array" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var agent: Agent = undefined;
    agent.arena = arena;
    agent.sub = false;
    agent.registry = null;
    agent.lsp_registry = .{};
    agent.tools_anthropic = "";
    agent.tools_openai = "";
    agent.tools_responses = "";
    agent.provider = .{
        .id = "xai",
        .kind = .responses,
        .auth = .bearer,
        .url = "",
        .api_key = "k",
        .model = "grok-4.6",
        .context = 100_000,
    };
    try agent.ensureRootTools(.responses);
    try std.testing.expect(agent.tools_responses.len > 2);
    agent.invalidateRootTools();
    try std.testing.expectEqual(@as(usize, 0), agent.toolsJson().len);
    try agent.ensureRootTools(.responses);
    try std.testing.expect(agent.tools_responses.len > 2);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, agent.tools_responses, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    try std.testing.expect(parsed.value.array.items.len > 0);
}

test "ask_user is offered only when a human can answer (ADR 0231)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ask = @import("ask_user.zig");
    const saved = ask.g_no_human;
    defer ask.g_no_human = saved;
    var agent: Agent = undefined;
    agent.arena = arena;
    agent.sub = false;
    agent.registry = null;
    agent.lsp_registry = .{};
    agent.tools_responses = "";
    agent.provider = .{ .id = "xai", .kind = .responses, .auth = .bearer, .url = "", .api_key = "k", .model = "grok-4.6", .context = 100_000 };
    ask.g_no_human = true;
    try agent.ensureRootTools(.responses);
    try std.testing.expect(std.mem.indexOf(u8, agent.tools_responses, "\"ask_user\"") == null);
    ask.g_no_human = false;
    agent.tools_responses = "";
    try agent.ensureRootTools(.responses);
    try std.testing.expect(std.mem.indexOf(u8, agent.tools_responses, "\"ask_user\"") != null);
}
