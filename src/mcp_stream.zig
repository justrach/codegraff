//! Direct Unix-socket transport for shared MCP brokers (`mcp_share.zig`) and
//! per-wake arena ownership so background `mcp_lazy.wake` never touches
//! `Registry.arena()` concurrently.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mcp_rpc = @import("mcp_rpc.zig");

/// Self-owning arena for one background or on-demand wake; freed when the
/// transport closes or resets to dormant so `deinitServer` needs no allocator.
pub const WakeArena = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
};

pub fn createWakeArena(gpa: Allocator) Allocator.Error!*WakeArena {
    const wa = try gpa.create(WakeArena);
    wa.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    return wa;
}

pub fn freeWakeArena(slot: *?*WakeArena) void {
    const wa = slot.* orelse return;
    slot.* = null;
    const gpa = wa.gpa;
    wa.arena.deinit();
    gpa.destroy(wa);
}

pub const SocketTransport = struct {
    stream: Io.net.Stream,
    stdin_writer: Io.net.Stream.Writer,
    stdout_reader: Io.net.Stream.Reader,
    relaunch: ?mcp_rpc.DormantStdio = null,
    wake_arena: ?*WakeArena = null,
};

pub fn open(io: Io, a: Allocator, stream: Io.net.Stream) !SocketTransport {
    const in_buf = try a.alloc(u8, 64 * 1024);
    const out_buf = try a.alloc(u8, 1 << 20);
    return .{
        .stream = stream,
        .stdin_writer = stream.writer(io, in_buf),
        .stdout_reader = stream.reader(io, out_buf),
    };
}

pub fn close(io: Io, sock: *SocketTransport) void {
    sock.stream.shutdown(io, .send) catch {};
    sock.stream.close(io);
    freeWakeArena(&sock.wake_arena);
}

pub fn isLocal(t: anytype) bool {
    return t == .stdio or t == .socket;
}

pub fn writer(t: anytype) *Io.Writer {
    return switch (t.*) {
        .stdio => |*s| &s.stdin_writer.interface,
        .socket => |*s| &s.stdin_writer.interface,
        else => unreachable,
    };
}

pub fn reader(t: anytype) *Io.Reader {
    return switch (t.*) {
        .stdio => |*s| &s.stdout_reader.interface,
        .socket => |*s| &s.stdout_reader.interface,
        else => unreachable,
    };
}

pub fn readerIo(t: anytype) Io {
    return switch (t.*) {
        .stdio => |*s| s.stdout_reader.io,
        .socket => |*s| s.stdout_reader.io,
        else => unreachable,
    };
}

pub fn setRelaunch(t: anytype, relaunch: mcp_rpc.DormantStdio) void {
    switch (t.*) {
        .stdio => |*s| s.relaunch = relaunch,
        .socket => |*s| s.relaunch = relaunch,
        else => {},
    }
}

pub fn setWakeArena(t: anytype, wa: *WakeArena) void {
    switch (t.*) {
        .stdio => |*s| s.wake_arena = wa,
        .socket => |*s| s.wake_arena = wa,
        else => {},
    }
}

test "WakeArena creates and frees cleanly under testing.allocator" {
    const wa = try createWakeArena(std.testing.allocator);
    _ = try wa.arena.allocator().dupe(u8, "hello");
    var slot: ?*WakeArena = wa;
    freeWakeArena(&slot);
    try std.testing.expect(slot == null);
    freeWakeArena(&slot); // idempotent
}
