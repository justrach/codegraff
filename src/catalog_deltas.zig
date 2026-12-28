//! Cache-friendly MCP catalog & namespace delta delivery.
//!
//! Once the root session sends its first model request with a stable catalog
//! (`mcp_schema_gate.g_stable_catalog`), mid-session MCP changes — live
//! `notifications/tools/list_changed`, deferred server joins, namespace
//! withdrawals, and unchanged restores — are delivered as compact
//! `<context key="mcp/catalog_delta">` history notices instead of rewriting
//! `tools` or `load_tool_schemas`'s description and busting the prefix cache.
//!
//! Compaction already discards the cached prefix, so `afterCompact` unpins
//! the snapshot and triggers a fresh catalog rebuild only if the live MCP
//! inventory diverged from startup.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Agent = @import("agent.zig").Agent;
const mcp = @import("mcp.zig");
const gate = @import("mcp_schema_gate.zig");
const hot_context = @import("hot_context.zig");
const additional_tools = @import("additional_tools.zig");

pub const key = "mcp/catalog_delta";
pub const Action = enum { keep_catalog, rebuild_tail, rebuild_full };

/// Default on when `mcp_schema_gate.g_stable_catalog` is enabled.
/// `GRAFF_CATALOG_DELTAS=0` opts out.
pub var enabled: bool = true;

const ToolSnap = struct {
    server: []u8,
    qualified: []u8,
    desc_hash: u64,
    schema_hash: u64,
};

const WithdrawnSnap = struct {
    server: []u8,
    count: usize,
    tools_hash: u64,
};

const State = struct {
    pinned: bool = false,
    startup_fp: u64 = 0,
    pinned_listing: []u8 = &.{},
    believed: std.ArrayList(ToolSnap) = .empty,
    withdrawn: std.ArrayList(WithdrawnSnap) = .empty,
    /// Pre-withdrawal hashes so an unchanged restore emits one compact line.
    last_withdrawn_hashes: std.ArrayList(WithdrawnSnap) = .empty,
};

const g_alloc = std.heap.page_allocator;
var g_lock: std.atomic.Value(bool) = .init(false);
var g: State = .{};

fn acquire() void {
    while (g_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn release() void {
    g_lock.store(false, .release);
}

fn freeToolSnaps(list: *std.ArrayList(ToolSnap)) void {
    for (list.items) |item| {
        g_alloc.free(item.server);
        g_alloc.free(item.qualified);
    }
    list.clearRetainingCapacity();
}

fn freeWithdrawnSnaps(list: *std.ArrayList(WithdrawnSnap)) void {
    for (list.items) |item| g_alloc.free(item.server);
    list.clearRetainingCapacity();
}

fn clearLocked() void {
    g.pinned = false;
    g.startup_fp = 0;
    if (g.pinned_listing.len > 0) {
        g_alloc.free(g.pinned_listing);
        g.pinned_listing = &.{};
    }
    freeToolSnaps(&g.believed);
    freeWithdrawnSnaps(&g.withdrawn);
    freeWithdrawnSnaps(&g.last_withdrawn_hashes);
}

pub fn reset() void {
    acquire();
    defer release();
    clearLocked();
}

pub fn isPinned() bool {
    acquire();
    defer release();
    return g.pinned;
}

pub fn defersRebuild(self: *const Agent) bool {
    return !self.sub and enabled and gate.g_stable_catalog and isPinned();
}

/// Frozen `load_tool_schemas` description captured after Request 1.
/// Returns a fresh copy? No — callers allocate out of per-request arenas, so
/// return a borrowed slice only while pinned; callers copy if needed. Wait:
/// `descWithListing` returns an arena slice; duping into caller's arena is
/// handled inside `pinnedListingAlloc` so `reset()` never races a reader.
pub fn pinnedListingAlloc(arena: Allocator) ?[]const u8 {
    if (!enabled or !gate.g_stable_catalog) return null;
    acquire();
    defer release();
    if (!g.pinned or g.pinned_listing.len == 0) return null;
    return arena.dupe(u8, g.pinned_listing) catch null;
}

fn schemaHash(a: Allocator, tool: mcp.Tool) u64 {
    const bytes = std.json.Stringify.valueAlloc(a, tool.input_schema, .{}) catch return 0;
    return std.hash.Wyhash.hash(0x7363, bytes);
}

fn toolListHash(tools: []const ToolSnap, server: []const u8) struct { count: usize, hash: u64 } {
    var h = std.hash.Wyhash.init(0x7769);
    var count: usize = 0;
    for (tools) |t| {
        if (!std.mem.eql(u8, t.server, server)) continue;
        h.update(t.qualified);
        h.update(std.mem.asBytes(&t.desc_hash));
        h.update(std.mem.asBytes(&t.schema_hash));
        count += 1;
    }
    return .{ .count = count, .hash = h.final() };
}

fn catalogFp(a: Allocator, tools: []const mcp.Tool) u64 {
    var h = std.hash.Wyhash.init(0x636174);
    for (tools) |t| {
        h.update(t.qualified_name);
        h.update(t.description);
        const s = std.json.Stringify.valueAlloc(a, t.input_schema, .{}) catch "";
        h.update(s);
    }
    return h.final();
}

fn snapshotInto(a: Allocator, tools: []const mcp.Tool, out: *std.ArrayList(ToolSnap)) !void {
    freeToolSnaps(out);
    for (tools) |t| {
        if (gate.omitMcp(t.qualified_name)) continue;
        const sv = g_alloc.dupe(u8, t.serverName()) catch return error.OutOfMemory;
        errdefer g_alloc.free(sv);
        const q = g_alloc.dupe(u8, t.qualified_name) catch return error.OutOfMemory;
        errdefer g_alloc.free(q);
        try out.append(g_alloc, .{
            .server = sv,
            .qualified = q,
            .desc_hash = std.hash.Wyhash.hash(0x6465, t.description),
            .schema_hash = schemaHash(a, t),
        });
    }
}

/// Capture the startup `load_tool_schemas` listing and live MCP tool inventory
/// immediately after the root's first model request builds.
pub fn pinAfterRequest(self: *Agent) void {
    if (self.sub or !enabled or !gate.g_stable_catalog) return;
    if (isPinned()) return;
    const reg = self.registry orelse return;
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cat = reg.snapshot();
    const listing = gate.descWithListing(a, cat.tools) catch return;
    const fp = catalogFp(a, cat.tools);
    acquire();
    defer release();
    if (g.pinned) return;
    const duped = g_alloc.dupe(u8, listing) catch return;
    snapshotInto(a, cat.tools, &g.believed) catch {
        g_alloc.free(duped);
        return;
    };
    g.pinned_listing = duped;
    g.startup_fp = fp;
    g.pinned = true;
}

fn findToolSnap(list: []const ToolSnap, qualified: []const u8) ?ToolSnap {
    for (list) |t| if (std.mem.eql(u8, t.qualified, qualified)) return t;
    return null;
}

fn findLiveTool(list: []const mcp.Tool, qualified: []const u8) ?mcp.Tool {
    for (list) |t| if (std.mem.eql(u8, t.qualified_name, qualified)) return t;
    return null;
}

fn findWithdrawn(list: []const WithdrawnSnap, server: []const u8) ?WithdrawnSnap {
    for (list) |w| if (std.mem.eql(u8, w.server, server)) return w;
    return null;
}

fn hasServer(list: []const []const u8, name: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

fn appendNotice(self: *Agent, text: []const u8) void {
    const msg = hot_context.retyped(self.arena, self.provider.kind, text) catch return;
    const items = self.messages.items;
    if (items.len > 0 and @import("messages.zig").userPromptText(items[items.len - 1]) != null and
        !@import("session_wake.zig").isNotice(items[items.len - 1]))
    {
        self.messages.insert(items.len - 1, msg) catch return;
    } else {
        self.messages.append(msg) catch return;
    }
    @import("prompt_cache_hud.zig").noteHot(key);
    @import("engine_sink.zig").forAgent(self).emit(self.io, .{ .session_notice = .{ .text = key, .tone = .dim } });
}

/// Diff live MCP registry state against the pinned snapshot after a join,
/// withdrawal, or `notifications/tools/list_changed` refresh. Emits a compact
/// `<context key="mcp/catalog_delta">` notice instead of mutating `tools`.
pub fn sync(self: *Agent, joined: bool, withdrawn: bool) Action {
    if (!joined and !withdrawn) return .keep_catalog;
    if (!defersRebuild(self)) return .rebuild_full;
    const reg = self.registry orelse return .keep_catalog;

    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cat = reg.snapshot();

    var lines: Io.Writer.Allocating = .init(a);
    var loaded_changed = false;
    var any_delta = false;

    acquire();
    // 1. Track newly withdrawn namespaces.
    var withdrawn_servers_now: std.ArrayList([]const u8) = .empty;
    var newly_withdrawn: std.ArrayList([]const u8) = .empty;
    for (cat.withdrawn) |w| {
        if (hasServer(withdrawn_servers_now.items, w.server)) continue;
        withdrawn_servers_now.append(a, w.server) catch continue;
        if (findWithdrawn(g.withdrawn.items, w.server) != null) continue;
        newly_withdrawn.append(a, w.server) catch continue;
        const info = toolListHash(g.believed.items, w.server);
        lines.writer.print("- Namespace withdrawn: {s} ({d} tool(s); {s})\n", .{ w.server, info.count, w.reason }) catch {};
        any_delta = true;
        if (gate.evictServer(w.server) > 0) loaded_changed = true;
        const sv_copy = g_alloc.dupe(u8, w.server) catch continue;
        g.last_withdrawn_hashes.append(g_alloc, .{ .server = sv_copy, .count = info.count, .tools_hash = info.hash }) catch g_alloc.free(sv_copy);
        const w_copy = g_alloc.dupe(u8, w.server) catch continue;
        g.withdrawn.append(g_alloc, .{ .server = w_copy, .count = info.count, .tools_hash = info.hash }) catch g_alloc.free(w_copy);
    }

    // 2. Build live tool snapshots and detect restored namespaces.
    var live_snaps: std.ArrayList(ToolSnap) = .empty;
    defer freeToolSnaps(&live_snaps);
    snapshotInto(a, cat.tools, &live_snaps) catch {
        release();
        return .keep_catalog;
    };
    // Late first MCP join (e.g. --lean started with 0 MCP servers so
    // `load_tool_schemas` was omitted): rebuild once so the loader enters
    // the catalog, then pin again on the following request.
    if (g.believed.items.len == 0 and g.withdrawn.items.len == 0 and live_snaps.items.len > 0 and
        std.mem.indexOf(u8, self.toolsJson(), "\"load_tool_schemas\"") == null)
    {
        clearLocked();
        release();
        return .rebuild_full;
    }
    var restored_unchanged: std.ArrayList([]const u8) = .empty;
    var wi: usize = 0;
    while (wi < g.withdrawn.items.len) {
        const ws = g.withdrawn.items[wi];
        if (hasServer(withdrawn_servers_now.items, ws.server)) {
            wi += 1;
            continue;
        }
        const now_info = toolListHash(live_snaps.items, ws.server);
        if (now_info.count > 0) {
            if (now_info.hash == ws.tools_hash) {
                lines.writer.print("- Namespace restored: {s} (unchanged, {d} tool(s))\n", .{ ws.server, now_info.count }) catch {};
                restored_unchanged.append(a, a.dupe(u8, ws.server) catch ws.server) catch {};
            } else {
                lines.writer.print("- Namespace restored: {s} ({d} tool(s); updated)\n", .{ ws.server, now_info.count }) catch {};
            }
            any_delta = true;
            g_alloc.free(ws.server);
            _ = g.withdrawn.orderedRemove(wi);
            continue;
        }
        wi += 1;
    }

    // 3. Per-tool add / modify / remove diff (skipping withdrawn & unchanged-restored servers).
    for (live_snaps.items) |lt| {
        if (hasServer(restored_unchanged.items, lt.server)) continue;
        if (findToolSnap(g.believed.items, lt.qualified)) |old| {
            if (old.desc_hash == lt.desc_hash and old.schema_hash == lt.schema_hash) continue;
            const live_tool = findLiveTool(cat.tools, lt.qualified);
            const desc = if (live_tool) |t| gate.shortDesc(t.description) else "";
            lines.writer.print("~ {s}: {s}\n", .{ lt.qualified, desc }) catch {};
            if (gate.evict(lt.qualified)) loaded_changed = true;
            any_delta = true;
        } else {
            const live_tool = findLiveTool(cat.tools, lt.qualified);
            const desc = if (live_tool) |t| gate.shortDesc(t.description) else "";
            lines.writer.print("+ {s}: {s}\n", .{ lt.qualified, desc }) catch {};
            any_delta = true;
        }
    }
    for (g.believed.items) |old| {
        if (hasServer(newly_withdrawn.items, old.server)) continue;
        if (hasServer(withdrawn_servers_now.items, old.server)) continue;
        if (findToolSnap(live_snaps.items, old.qualified) != null) continue;
        lines.writer.print("- {s}\n", .{old.qualified}) catch {};
        if (gate.evict(old.qualified)) loaded_changed = true;
        any_delta = true;
    }

    // Replace believed snapshot with live snapshot.
    freeToolSnaps(&g.believed);
    g.believed = live_snaps;
    live_snaps = .empty;
    release();

    if (!any_delta) return .keep_catalog;
    const body = std.fmt.allocPrint(
        a,
        "<context key=\"{s}\">\nMCP tool catalog changed mid-session (call load_tool_schemas to inspect updated schemas before calling modified tools):\n{s}</context>",
        .{ key, lines.writer.buffered() },
    ) catch return .keep_catalog;
    appendNotice(self, body);
    if (loaded_changed and !additional_tools.active(self.provider)) return .rebuild_tail;
    return .keep_catalog;
}

/// Compaction discards the cached prefix anyway: unpin and rebuild `tools`
/// only when the live MCP inventory diverged from the startup snapshot.
pub fn afterCompact(self: *Agent) void {
    if (self.sub) return;
    acquire();
    const was_pinned = g.pinned;
    const start_fp = g.startup_fp;
    clearLocked();
    release();
    if (!was_pinned) return;
    const reg = self.registry orelse return;
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    if (catalogFp(arena_state.allocator(), reg.snapshot().tools) != start_fp) {
        self.invalidateRootTools();
    }
}
