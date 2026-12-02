//! The MCP registry's shared state, each part behind its own lock
//! (ADR 0387).
//!
//! - `Catalog`: the servers, their tools and the withdrawn tools, in
//!   `Registry.catalog`. Readers take a `snapshot` (three slice headers,
//!   copied under the lock) and read it after letting go: a writer never
//!   changes a published slice in place, it publishes new ones, and the
//!   registry arena frees nothing before `deinit`, so a snapshot stays whole
//!   and valid however long its holder keeps it. Every write here is a
//!   read-modify-write of the CURRENT catalog under the lock, so a withdrawal
//!   on one thread and a refresh or connect on another cannot undo each
//!   other. Sections are short and do no I/O; they allocate from the
//!   registry arena, which is why this is a parking `checked.Locked`.
//! - `Results`: what tool results leave for the session (staged images,
//!   whether the model takes them, the last MCP app snapshot), in
//!   `Registry.results`.
//!
//! Nothing here takes another lock, so the catalog and results locks are
//! leaves: they may be taken under the registry `admin` lock or a server's
//! call lock, and nothing is taken under them but a server's `view`.
const std = @import("std");
const mcp = @import("mcp.zig");
const mcp_conn = @import("mcp_conn.zig");
const Server = @import("mcp_rpc.zig").Server;
const Tool = mcp.Tool;
const Registry = mcp.Registry;
const Withdrawn = @import("mcp_call.zig").Withdrawn;

pub const Catalog = struct {
    servers: []*Server = &.{},
    tools: []Tool = &.{},
    /// Tools withdrawn after their connection closed (#1523, mcp_call.zig).
    withdrawn: []const Withdrawn = &.{},

    /// Number of tools the server at `server_index` contributed — for `/mcp`.
    pub fn toolCount(cat: Catalog, server_index: usize) usize {
        var n: usize = 0;
        for (cat.tools) |t| if (t.server_index == server_index) {
            n += 1;
        };
        return n;
    }

    pub fn find(cat: Catalog, qualified: []const u8) ?Tool {
        for (cat.tools) |t| if (std.mem.eql(u8, t.qualified_name, qualified)) return t;
        return null;
    }

    pub fn serverIndex(cat: Catalog, name: []const u8) ?usize {
        for (cat.servers, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return null;
    }
};

pub const Results = struct {
    /// Images tools staged, waiting for the batch checkpoint to collect them
    /// (#249, #1866), drained by `image_inbox.handoff`: the registry cannot
    /// reach the agent itself.
    pending_images: @import("image_inbox.zig").Inbox = .{},
    /// Whether the active model accepts image blocks. The registry cannot see
    /// the provider, so the per-turn handoff refreshes it; false until it
    /// does, so a result explains the drop rather than promising an attachment.
    vision_capable: bool = false,
    /// The last MCP app view a call saved (`/mcp apps`).
    last_app_path: ?[]const u8 = null,
};

pub fn snapshot(reg: *Registry) Catalog {
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    return g.get().*;
}

/// Replace the catalog wholesale: a private registry (verification, tests)
/// or a fixture. Views are not published: a fixture's server may be partly
/// undefined, and `mcp_conn.view` reads an unpublished server's fields live.
pub fn set(reg: *Registry, cat: Catalog) void {
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    g.get().* = cat;
}

/// One field at a time, for fixtures and private registries.
pub fn setTools(reg: *Registry, tools: []Tool) void {
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    g.get().tools = tools;
}

pub fn setServers(reg: *Registry, servers: []*Server) void {
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    g.get().servers = servers;
}

pub fn setWithdrawn(reg: *Registry, withdrawn: []const Withdrawn) void {
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    g.get().withdrawn = withdrawn;
}

/// A connect's result: `servers` is the current server list with new ones
/// appended, `added` the new servers' tools. The caller holds `admin`, which
/// every change to the server list does, so the list it extended is still
/// the current one; tools may have been withdrawn or refreshed meanwhile and
/// are kept as they are now.
pub fn append(reg: *Registry, servers: []const *Server, added: []const Tool) !void {
    const a = reg.arena();
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    const cur = g.get();
    if (servers.len < cur.servers.len) return error.OutOfMemory; // a short copy of the list
    for (servers[cur.servers.len..]) |s| mcp_conn.publish(s);
    const tools = try a.alloc(Tool, cur.tools.len + added.len);
    @memcpy(tools[0..cur.tools.len], cur.tools);
    @memcpy(tools[cur.tools.len..], added);
    cur.servers = try a.dupe(*Server, servers);
    cur.tools = tools;
}

/// A live reconnect (mcp_reconnect.zig): `server` takes `index`'s place, or
/// joins at the end, with `fresh` as its tools; tools withdrawn after an
/// earlier close are back. Returns the server it replaced, which the caller
/// retires once `admin` is released. The caller holds `admin`.
pub fn swapIn(reg: *Registry, index: ?usize, server: *Server, fresh: []const Tool) !?*Server {
    const a = reg.arena();
    mcp_conn.publish(server);
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    const cur = g.get();
    var servers: std.ArrayList(*Server) = .empty;
    try servers.appendSlice(a, cur.servers);
    const at = index orelse servers.items.len;
    var replaced: ?*Server = null;
    if (index) |i| {
        replaced = servers.items[i];
        servers.items[i] = server;
    } else try servers.append(a, server);
    var tools: std.ArrayList(Tool) = .empty;
    for (cur.tools) |t| if (t.server_index != at) try tools.append(a, t);
    for (fresh) |t| {
        var copy = t;
        copy.server_index = at;
        try tools.append(a, copy);
    }
    var withdrawn: std.ArrayList(Withdrawn) = .empty;
    for (cur.withdrawn) |w| if (!std.mem.eql(u8, w.server, server.name)) try withdrawn.append(a, w);
    cur.servers = servers.items;
    cur.tools = tools.items;
    cur.withdrawn = withdrawn.items;
    reg.catalog_dirty.store(true, .release);
    return replaced;
}

/// Withdraw every tool of the server that `qualified` belongs to after its
/// connection closed (#1523). `server` is the one the call used: if a
/// reconnect has already put another in its place, nothing is withdrawn.
pub fn withdraw(reg: *Registry, server: *const Server, qualified: []const u8, reason: []const u8) !void {
    const a = reg.arena();
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    const cur = g.get();
    const server_index = for (cur.tools) |tool| {
        if (std.mem.eql(u8, tool.qualified_name, qualified)) break tool.server_index;
    } else return;
    if (server_index >= cur.servers.len or cur.servers[server_index] != server) return;
    var available: std.ArrayList(Tool) = .empty;
    var withdrawn: std.ArrayList(Withdrawn) = .empty;
    try withdrawn.appendSlice(a, cur.withdrawn);
    for (cur.tools) |tool| {
        if (tool.server_index != server_index) {
            try available.append(a, tool);
        } else try withdrawn.append(a, .{ .qualified_name = tool.qualified_name, .server = tool.serverName(), .reason = reason });
    }
    // New slices: snapshots held by in-flight callers stay as they were.
    cur.tools = try available.toOwnedSlice(a);
    cur.withdrawn = try withdrawn.toOwnedSlice(a);
    reg.catalog_dirty.store(true, .release);
}

/// A re-listed server's tools (`mcp_pages.refreshStale`) replace its old
/// ones, after every other server's. False when the server at `index` is no
/// longer `server` (a reconnect replaced it), so nothing changed.
pub fn replaceTools(reg: *Registry, index: usize, server: *const Server, fresh: []const Tool) !bool {
    const a = reg.arena();
    const g = reg.catalog.lock(reg.io);
    defer g.release(reg.io);
    const cur = g.get();
    if (index >= cur.servers.len or cur.servers[index] != server) return false;
    var tools: std.ArrayList(Tool) = .empty;
    for (cur.tools) |t| if (t.server_index != index) try tools.append(a, t);
    try tools.appendSlice(a, fresh);
    cur.tools = tools.items;
    return true;
}
