//! Servers added to the MCP config while a session runs join it (live join).
//!
//! `graff mcp add` writes `.mcp.json`; before this, a running session only saw
//! the new server after a restart or `/mcp trust`. The watcher is armed only
//! once the session has connected its configured servers (consent given,
//! `--yolo`, or `/mcp trust`), so it never widens what the user agreed to: it
//! joins names that appear after arming and ignores ones boot chose to skip.

const std = @import("std");
const Io = std.Io;
const mcp = @import("mcp.zig");
const mcp_boot = @import("mcp_boot.zig");
const mcp_config = @import("mcp_config.zig");
const checked = @import("checked.zig");

const State = struct {
    armed: bool = false,
    project_path: []const u8 = ".mcp.json",
    stamp: u64 = 0,
    /// Hashes of every configured name when armed or last joined.
    known: std.ArrayList(u64) = .empty,
};
/// Every agent's beforeRequest polls, subagents from their own threads, so
/// the state is reached only under the lock (ADR 0385). A parking lock, not
/// a spinning one: recording a name may allocate. It is never held across
/// the stat, the config load or the join.
var g: checked.Locked(State) = .init(.{});
const alloc = std.heap.page_allocator;

pub fn resetForTest(io: Io) void {
    const st = g.lock(io);
    defer st.release(io);
    st.get().known.deinit(alloc);
    st.get().* = .{};
}

fn nameHash(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6d63, name);
}

fn isKnown(io: Io, name: []const u8) bool {
    const st = g.lock(io);
    defer st.release(io);
    return isKnownLocked(st.get(), nameHash(name));
}

fn isKnownLocked(st: *const State, h: u64) bool {
    for (st.known.items) |k| if (k == h) return true;
    return false;
}

/// Records `name` as known. True when it was not known before, so exactly
/// one caller starts a newly added server.
fn markKnown(io: Io, name: []const u8) bool {
    const h = nameHash(name);
    const st = g.lock(io);
    defer st.release(io);
    if (isKnownLocked(st.get(), h)) return false;
    st.get().known.append(alloc, h) catch {};
    return true;
}

fn signature(io: Io, project_path: []const u8, global_path: ?[]const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    for ([_]?[]const u8{ project_path, global_path }) |maybe| {
        const path = maybe orelse continue;
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch {
            h.update("-");
            continue;
        };
        const mtime: i128 = st.mtime.nanoseconds;
        h.update(std.mem.asBytes(&st.size));
        h.update(std.mem.asBytes(&mtime));
    }
    return h.final();
}

fn load(reg: *mcp.Registry, project_path: []const u8) mcp_config.Merged {
    return mcp_config.load(reg.io, reg.arena(), Io.Dir.cwd(), project_path, reg.global_config_path, reg.home, reg.global_is_override);
}

/// The session connected its configured servers: from here, new ones join.
pub fn arm(reg: *mcp.Registry, project_path: []const u8) void {
    armWithMerged(reg, project_path, load(reg, project_path));
}

/// Same as `arm`, reusing a config already loaded by the caller.
pub fn armWithMerged(reg: *mcp.Registry, project_path: []const u8, merged: mcp_config.Merged) void {
    var hashes: std.ArrayList(u64) = .empty;
    defer hashes.deinit(alloc);
    var it = merged.servers.iterator();
    while (it.next()) |e| hashes.append(alloc, nameHash(e.key_ptr.*)) catch {};
    const stamp = signature(reg.io, project_path, reg.global_config_path);
    const st = g.lock(reg.io);
    defer st.release(reg.io);
    st.get().project_path = project_path;
    st.get().known.clearRetainingCapacity();
    st.get().known.appendSlice(alloc, hashes.items) catch {};
    st.get().stamp = stamp;
    st.get().armed = true;
}

/// The project config path, or null before `arm`.
fn armedPath(io: Io) ?[]const u8 {
    const st = g.lock(io);
    defer st.release(io);
    return if (st.get().armed) st.get().project_path else null;
}

/// Moves the stamp to `now`. True for the one caller that saw it change.
fn advanceStamp(io: Io, now: u64) bool {
    const st = g.lock(io);
    defer st.release(io);
    if (st.get().stamp == now) return false;
    st.get().stamp = now;
    return true;
}

/// Before a model request: start servers that appeared in the config since the
/// last look and give their handshakes a short window. True when tools joined.
pub fn poll(reg: *mcp.Registry) bool {
    const project_path = armedPath(reg.io) orelse return false;
    const now = signature(reg.io, project_path, reg.global_config_path);
    if (!advanceStamp(reg.io, now)) return false;
    const merged = load(reg, project_path);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    var it = merged.servers.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (!markKnown(reg.io, name)) continue;
        if (e.value_ptr.* != .object or mcp_boot.alreadyStarting(reg, name)) continue;
        const state = @import("mcp_state.zig").load(reg.io, reg.arena(), reg.home);
        if (state.isDisabled(name) or (!state.isEnabled(name) and @import("mcp_state.zig").offInConfig(e.value_ptr.*.object))) continue;
        if (!mcp_boot.queueConfig(reg, name, e.value_ptr.*.object)) continue;
        names.append(alloc, name) catch continue;
        if (@import("engine_sink.zig").hostedSink()) |sink| {
            var buf: [160]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "MCP: connecting {s} (added to the config)", .{name}) catch "MCP: connecting a new server";
            sink.emit(reg.io, .{ .session_notice = .{ .text = text, .tone = .dim } });
        }
    }
    if (names.items.len == 0) return false;
    return mcp_boot.joinNamedWithin(reg, names.items, 8_000);
}

test "only names added after arming join; a touched file with no new name is quiet" {
    if (@import("builtin").os.tag == .windows) return;
    const io = std.testing.io;
    resetForTest(std.testing.io);
    defer resetForTest(std.testing.io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/mcp.json", .{dir});
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = "{\"mcpServers\":{\"old\":{\"command\":\"/bin/false\"}}}" });
    var reg = mcp.Registry.empty(std.testing.allocator, io);
    defer reg.deinit();
    arm(&reg, path);
    try std.testing.expect(isKnown(std.testing.io, "old"));
    try std.testing.expect(!poll(&reg)); // unchanged
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = "{\"mcpServers\":{\"old\":{\"command\":\"/bin/false\"},\"brand-new\":{\"command\":\"/bin/false\"}}}" });
    _ = poll(&reg); // /bin/false never handshakes; the point is it was picked up
    try std.testing.expect(isKnown(std.testing.io, "brand-new"));
    try std.testing.expect(mcp_boot.alreadyStarting(&reg, "brand-new") or reg.pending_starts.len == 0);
    try std.testing.expect(!poll(&reg)); // nothing new since
}

test "agents polling at once: one sees the change, one starts each new name" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    resetForTest(std.testing.io);
    defer resetForTest(std.testing.io);
    var stamps: std.atomic.Value(u32) = .init(0);
    var starts: std.atomic.Value(u32) = .init(0);
    var ts: [8]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, struct {
        fn run(s: *std.atomic.Value(u32), n: *std.atomic.Value(u32), io: Io) void {
            if (advanceStamp(io, 42)) _ = s.fetchAdd(1, .monotonic);
            for ([_][]const u8{ "alpha", "beta", "gamma" }) |name| {
                if (markKnown(io, name)) _ = n.fetchAdd(1, .monotonic);
            }
        }
    }.run, .{ &stamps, &starts, std.testing.io });
    for (ts) |t| t.join();
    try std.testing.expectEqual(@as(u32, 1), stamps.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 3), starts.load(.monotonic));
    try std.testing.expect(isKnown(std.testing.io, "beta"));
}

test "armWithMerged seeds known servers and picks up additions on poll" {
    if (@import("builtin").os.tag == .windows) return;
    const io = std.testing.io;
    resetForTest(io);
    defer resetForTest(io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/mcp.json", .{dir});
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = "{\"mcpServers\":{\"seed\":{\"command\":\"/bin/false\"}}}" });
    var reg = mcp.Registry.empty(std.testing.allocator, io);
    defer reg.deinit();
    const merged = mcp_config.load(io, arena_state.allocator(), Io.Dir.cwd(), path, null, "", false);
    armWithMerged(&reg, path, merged);
    try std.testing.expect(isKnown(io, "seed"));
    try std.testing.expect(!poll(&reg));
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = "{\"mcpServers\":{\"seed\":{\"command\":\"/bin/false\"},\"added\":{\"command\":\"/bin/false\"}}}" });
    _ = poll(&reg);
    try std.testing.expect(isKnown(io, "added"));
}
