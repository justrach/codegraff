//! One MCP server's call lock, and the status view other threads read
//! (ADR 0387).
//!
//! A server's transport state (stdio pipes or HTTP session, `next_id`,
//! `initialized`, `era`, `protocol_version`, the notification sink's resume
//! id) is sequential: one request/response round trip at a time. `call`
//! serialises those round trips for this server only and is held for the
//! whole of one, so two calls to one server still go out one after the other,
//! exactly as before, while a call to another server, a catalog read and
//! another agent's next model request do not wait for it.
//!
//! Status readers (`/mcp`, `graff mcp status`, the run_task guard, reconnect)
//! must not wait for a call either, so they read `view`: a copy of the few
//! live fields they need, refreshed by whoever holds `call` as it lets go.
//!
//! Lock order: registry `admin` and a server's `call` are never held
//! together; `call` -> registry `catalog` -> nothing; `call` -> registry
//! `results` -> nothing; `view` is a leaf taken under any of them.
const std = @import("std");
const Io = std.Io;
const checked = @import("checked.zig");
const Server = @import("mcp_rpc.zig").Server;

pub const Kind = enum { stdio, http, dormant };

/// What a status reader may know about a server without its call lock.
pub const View = struct {
    /// False until the first `publish`; `view` then reads the live fields,
    /// which only a server no other thread has seen yet can reach.
    published: bool = false,
    kind: Kind = .stdio,
    protocol_version: []const u8 = "?",
    /// The config a stdio server starts (again) from; null for HTTP.
    launch_cfg: ?std.json.ObjectMap = null,
};

pub const Conn = struct {
    call: checked.Locked(void) = .init({}),
    /// Set under `call` once a reconnect has replaced this server in the
    /// catalog and torn its transport down. A caller that waited for `call`
    /// looks the tool up again instead of using it.
    retired: bool = false,
    /// Tiny copies only: spin lock, no I/O, no allocation.
    view: checked.Mutex(View) = .init(.{}),
};

/// Proof of holding one server's call lock.
pub const Held = struct {
    server: *Server,
    guard: checked.Locked(void).Guard,

    /// Publishes what the round trip changed, then lets the next caller in.
    pub fn release(h: Held, io: Io) void {
        publish(h.server);
        h.guard.release(io);
    }
};

/// Waits (parked) for the server's call lock.
pub fn lock(server: *Server, io: Io) Held {
    return .{ .server = server, .guard = server.conn.call.lock(io) };
}

/// The call lock if no round trip is in flight right now.
pub fn tryLockNow(server: *Server) ?Held {
    const guard = server.conn.call.tryLockNow() orelse return null;
    return .{ .server = server, .guard = guard };
}

/// Copy the live fields to the view. The caller holds `call`, or the server
/// is not visible to another thread yet.
pub fn publish(server: *Server) void {
    const now = live(server);
    const g = server.conn.view.lock();
    g.get().* = now;
    g.release();
}

/// The server's last published state, without waiting for a call in flight.
pub fn view(server: *Server) View {
    const g = server.conn.view.lock();
    const seen = g.get().*;
    g.release();
    return if (seen.published) seen else live(server);
}

fn live(server: *const Server) View {
    return .{
        .published = true,
        .kind = switch (server.transport) {
            .stdio, .socket => .stdio,
            .http => .http,
            .dormant => .dormant,
        },
        .protocol_version = server.protocol_version,
        .launch_cfg = switch (server.transport) {
            .stdio => |s| if (s.relaunch) |r| r.cfg else null,
            .socket => |s| if (s.relaunch) |r| r.cfg else null,
            .dormant => |d| d.cfg,
            .http => null,
        },
    };
}

/// After a reconnect swapped `server` out of the catalog: wait for a call
/// still using it, tear its transport down, and mark it so a caller queued
/// behind that call looks again. The registry `admin` lock is not held.
pub fn retire(server: *Server, io: Io, budget: @import("mcp_teardown.zig").Budget) void {
    const g = server.conn.call.lock(io);
    @import("mcp_rpc.zig").deinitServer(server, io, budget);
    server.conn.retired = true;
    g.release(io);
}

test "the view follows the call lock's releases and never waits for it" {
    const io = std.testing.io;
    var server: Server = .{ .name = "s", .transport = .{ .dormant = .{ .cfg = .empty } }, .protocol_version = "2025-06-18" };
    try std.testing.expectEqual(Kind.dormant, view(&server).kind); // unpublished: live
    const held = lock(&server, io);
    try std.testing.expect(tryLockNow(&server) == null);
    // A reader during the call sees the last published state at once.
    publish(&server);
    server.protocol_version = "changed under the lock";
    try std.testing.expectEqualStrings("2025-06-18", view(&server).protocol_version);
    held.release(io);
    try std.testing.expectEqualStrings("changed under the lock", view(&server).protocol_version);
    const again = tryLockNow(&server) orelse return error.TestUnexpectedResult;
    again.release(io);
}
