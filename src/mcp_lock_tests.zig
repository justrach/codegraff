//! The MCP registry's split locks (ADR 0387): catalog readers on many
//! threads against a writer, a busy stale server, and a reconnect while a
//! call is open. Run under `-Dsanitize-thread` as well as the plain suite.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mcp = @import("mcp.zig");
const mcp_conn = @import("mcp_conn.zig");
const state = @import("mcp_registry_state.zig");
const Server = @import("mcp_rpc.zig").Server;
const Tool = mcp.Tool;
const fixture = @import("mcp_concurrency_tests.zig");

const rounds = 300;

fn dormant(a: std.mem.Allocator, name: []const u8) !*Server {
    var cfg: std.json.ObjectMap = .empty;
    try cfg.put(a, "command", .{ .string = "/nonexistent/fixture" });
    const s = try a.create(Server);
    s.* = .{ .name = name, .transport = .{ .dormant = .{ .cfg = cfg } }, .protocol_version = "2025-06-18" };
    return s;
}

fn toolsFor(a: std.mem.Allocator, server: []const u8, index: usize) ![]Tool {
    const out = try a.alloc(Tool, 3);
    for (out, [_][]const u8{ "read", "run_task", "write" }) |*t, name| t.* = .{
        .server_name = server,
        .server_index = index,
        .original_name = name,
        .qualified_name = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ server, name }),
        .description = "fixture",
        .input_schema = .{ .object = .empty },
        .read_only = std.mem.eql(u8, name, "read"),
    };
    return out;
}

/// Every reader the catalog has outside the call path, as another agent's
/// threads would run them, checking each snapshot is whole.
const Reader = struct {
    reg: *mcp.Registry,
    stop: *std.atomic.Value(bool),
    torn: usize = 0,
    reads: usize = 0,

    fn run(r: *Reader) void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const ctx: @import("tools.zig").ToolCtx = .{ .gpa = gpa, .io = io, .client = undefined, .provider = undefined, .registry = r.reg, .from_sub = false, .approvals = null, .tracer = null };
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const prompt: std.json.Value = blk: {
            var o: std.json.ObjectMap = .empty;
            o.put(scratch.allocator(), "prompt", .{ .string = "Summarize the results. No edits." }) catch return;
            break :blk .{ .object = o };
        };
        while (!r.stop.load(.acquire)) {
            r.reads += 1;
            const cat = r.reg.snapshot();
            for (cat.tools) |t| {
                if (t.server_index >= cat.servers.len or !std.mem.eql(u8, cat.servers[t.server_index].name, t.server_name.?)) r.torn += 1;
            }
            for (cat.servers) |s| _ = mcp_conn.view(s).kind;
            _ = r.reg.declaresReadOnly("mcp__alpha__read");
            _ = r.reg.toolCount(0);
            _ = @import("hard_policy_gate.zig").callDenial(.{}, scratch.allocator(), "mcp__alpha__read", r.reg);
            _ = @import("rlm_mcp.zig").resolve(ctx, "read");
            if (@import("tools.zig").companionRoute(ctx, .{ .id = "c", .name = "mcp__codedbpro__read", .input = .null })) |out| gpa.free(out.text);
            if (@import("mcp_run_task_guard.zig").preflight(gpa, io, ctx, r.reg, "mcp__alpha__run_task", prompt)) |out| gpa.free(out.text);
            if (@import("mcp_call.zig").unavailableLoadForPlatform(r.reg, scratch.allocator(), .{ .object = .empty }, false)) |_| {}
            _ = scratch.reset(.retain_capacity);
        }
    }
};

test "mcp lock split: catalog readers see whole snapshots while a writer withdraws, reconnects and refreshes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var reg = mcp.Registry.empty(gpa, io);
    defer reg.deinit();
    const a = reg.arena();
    const alpha = try dormant(a, "alpha");
    const beta = try dormant(a, "beta");
    {
        const admin = reg.admin.lock(io);
        defer admin.release(io);
        try state.append(&reg, &.{ alpha, beta }, try std.mem.concat(a, Tool, &.{ try toolsFor(a, "alpha", 0), try toolsFor(a, "beta", 1) }));
    }

    var stop: std.atomic.Value(bool) = .init(false);
    var readers: [4]Reader = @splat(.{ .reg = &reg, .stop = &stop });
    var threads: [4]std.Thread = undefined;
    for (&readers, &threads) |*r, *t| t.* = try std.Thread.spawn(.{}, Reader.run, .{r});

    var current_alpha = alpha;
    for (0..rounds) |i| {
        // A call on alpha fails for good: its tools are withdrawn.
        try state.withdraw(&reg, current_alpha, "mcp__alpha__read", "McpClosed");
        // `/mcp reconnect alpha`: a new server in its place, the old retired.
        const next = try dormant(a, "alpha");
        const replaced = blk: {
            const admin = reg.admin.lock(io);
            defer admin.release(io);
            break :blk try state.swapIn(&reg, 0, next, try toolsFor(a, "alpha", 0));
        };
        try std.testing.expectEqual(current_alpha, replaced.?);
        mcp_conn.retire(replaced.?, io, .init(io, @import("mcp_teardown.zig").teardown_grace));
        current_alpha = next;
        // beta announced a change and was re-listed.
        try std.testing.expect(try state.replaceTools(&reg, 1, beta, try toolsFor(a, "beta", 1)));
        // A refresh that lost the race to a reconnect changes nothing.
        try std.testing.expect(!try state.replaceTools(&reg, 0, replaced.?, try toolsFor(a, "alpha", 0)));
        if (i % 50 == 0) io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    stop.store(true, .release);
    for (threads) |t| t.join();

    var reads: usize = 0;
    for (readers) |r| {
        try std.testing.expectEqual(@as(usize, 0), r.torn);
        reads += r.reads;
    }
    try std.testing.expect(reads > 0);
    const cat = reg.snapshot();
    try std.testing.expectEqual(@as(usize, 2), cat.servers.len);
    try std.testing.expectEqual(@as(usize, 6), cat.tools.len);
    try std.testing.expectEqual(@as(usize, 0), cat.withdrawn.len); // the reconnect brought them back
    try std.testing.expect(alpha.conn.retired);
}

test "mcp lock split: a busy stale server is re-listed on a later request, never waited for" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest; // /bin/sh
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: fixture.Fixture = undefined;
    try fx.init(gpa, io, &.{"slow"});
    defer fx.deinit(io);
    const server = fx.reg.snapshot().servers[0];

    var slow: fixture.Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__wait" };
    defer slow.deinit();
    const t = try std.Thread.spawn(.{}, fixture.Call.run, .{&slow});
    defer {
        fx.openGate(io);
        t.join();
    }
    try fx.awaitStarted(io, "slow");
    // The `wait` tool announced a tool change before blocking.
    var waited: u32 = 0;
    while (!server.notes.tools_stale.load(.acquire)) : (waited += 10) {
        if (waited >= fixture.deadline_ms) return error.NeverStale;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(!@import("mcp_pages.zig").refreshStale(&fx.reg));
    try std.testing.expect(server.notes.tools_stale.load(.acquire)); // still owed a re-list
    try std.testing.expect(!slow.done.load(.acquire));

    fx.openGate(io);
    try std.testing.expect(fixture.waitFor(io, &slow.done, fixture.deadline_ms));
    try std.testing.expect(@import("mcp_pages.zig").refreshStale(&fx.reg));
    try std.testing.expect(!server.notes.tools_stale.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), fx.reg.snapshot().tools.len);
}

const Reconnect = struct {
    reg: *mcp.Registry,
    result: ?@import("mcp_reconnect.zig").LiveResult = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(r: *Reconnect) void {
        defer r.done.store(true, .release);
        r.result = @import("mcp_reconnect.zig").live(r.reg, .{}, "slow");
    }
};

test "mcp lock split: a reconnect swaps the server in while a call on the old one is open" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest; // /bin/sh
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: fixture.Fixture = undefined;
    try fx.init(gpa, io, &.{"slow"});
    defer fx.deinit(io);
    const old = fx.reg.snapshot().servers[0];

    var slow: fixture.Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__wait" };
    defer slow.deinit();
    const t_call = try std.Thread.spawn(.{}, fixture.Call.run, .{&slow});
    var reconnect: Reconnect = .{ .reg = &fx.reg };
    var t_reconnect: ?std.Thread = null;
    defer {
        fx.openGate(io);
        t_call.join();
        if (t_reconnect) |t| t.join();
    }
    try fx.awaitStarted(io, "slow");
    t_reconnect = try std.Thread.spawn(.{}, Reconnect.run, .{&reconnect});

    // The new server is in the catalog and answers while the old call is open.
    var waited: u32 = 0;
    while (fx.reg.snapshot().servers[0] == old) : (waited += 10) {
        if (waited >= fixture.deadline_ms) return error.NeverSwapped;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    var ping: fixture.Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__ping" };
    defer ping.deinit();
    ping.run();
    try std.testing.expectEqualStrings("pong", ping.text.?);
    try std.testing.expect(!slow.done.load(.acquire));
    // Still waiting to retire the old one (`retired` itself is read only
    // under the old server's call lock, which the open call holds).
    try std.testing.expect(!reconnect.done.load(.acquire));

    fx.openGate(io);
    try std.testing.expect(fixture.waitFor(io, &slow.done, fixture.deadline_ms));
    try std.testing.expect(fixture.waitFor(io, &reconnect.done, fixture.deadline_ms));
    try std.testing.expectEqualStrings("waited", slow.text.?);
    try std.testing.expectEqual(@as(usize, 3), reconnect.result.?.reconnected);
    try std.testing.expect(old.conn.retired);
}
