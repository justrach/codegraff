//! Watched WebSocket connect and send, with an optional scoped child cancel.
//! Select cancellation joins the socket operation before borrowed state dies.
const std = @import("std");
const Io = std.Io;
const ws = @import("ws.zig");
const http = @import("http.zig");
const interrupt = @import("agent_interrupt.zig");

fn sendTask(client: *ws.WsClient, frame: []const u8) ws.Error!void {
    return client.sendText(frame);
}

fn connectTask(gpa: std.mem.Allocator, io: Io, url: []const u8, headers: []const ws.Header) ws.Error!*ws.WsClient {
    return ws.WsClient.connect(gpa, io, url, false, headers);
}

/// Preserve the existing unscoped entry point for callers and tests.
pub fn sendFrameWatched(io: Io, client: *ws.WsClient, frame: []const u8, poll_stdin: bool) !void {
    return sendFrameWatchedOwned(io, client, frame, poll_stdin, null);
}

pub fn sendFrameWatchedOwned(io: Io, client: *ws.WsClient, frame: []const u8, poll_stdin: bool, child: ?interrupt.ChildHandle) !void {
    const budget = @import("agent_ws_signal.zig").sendDeadlineMs(frame.len, http.head_stall_ms, http.stream_stall_ms);
    const SendDone = union(enum) { sent: ws.Error!void, stall: http.WatchdogFired };
    var sd_buf: [2]SendDone = undefined;
    var sel: Io.Select(SendDone) = .init(io, &sd_buf);
    sel.concurrent(.sent, sendTask, .{ client, frame }) catch return error.HungRequest;
    sel.concurrent(.stall, interrupt.deadlineStallTask, .{ io, poll_stdin, budget, child }) catch {
        if (child != null) {
            sel.cancelDiscard();
            return error.HungRequest;
        }
        const r = sel.await() catch |e| {
            sel.cancelDiscard();
            return e;
        };
        sel.cancelDiscard();
        return r.sent;
    };
    const first = sel.await() catch |e| {
        sel.cancelDiscard();
        return e;
    };
    sel.cancelDiscard();
    switch (first) {
        .sent => |s| try s,
        .stall => |w| return http.watchdogError(w, error.HungRequest),
    }
}

/// Close a client that completed its dial after the watchdog won the race.
fn drainDialSelect(gpa: std.mem.Allocator, sel: anytype) void {
    while (sel.cancel()) |late| switch (late) {
        .dialed => |d| if (d) |c| {
            c.dead = true;
            c.deinit(gpa);
        } else |_| {},
        .stall => {},
    };
}

pub fn connectWatched(gpa: std.mem.Allocator, io: Io, url: []const u8, headers: []const ws.Header, poll_stdin: bool) !*ws.WsClient {
    return connectWatchedOwned(gpa, io, url, headers, poll_stdin, null);
}

pub fn connectWatchedOwned(gpa: std.mem.Allocator, io: Io, url: []const u8, headers: []const ws.Header, poll_stdin: bool, child: ?interrupt.ChildHandle) !*ws.WsClient {
    const Dialed = union(enum) { dialed: ws.Error!*ws.WsClient, stall: http.WatchdogFired };
    var dl_buf: [2]Dialed = undefined;
    var sel: Io.Select(Dialed) = .init(io, &dl_buf);
    sel.concurrent(.dialed, connectTask, .{ gpa, io, url, headers }) catch return error.HungRequest;
    sel.concurrent(.stall, interrupt.deadlineStallTask, .{ io, poll_stdin, http.head_stall_ms, child }) catch {
        if (child != null) {
            drainDialSelect(gpa, &sel);
            return error.HungRequest;
        }
        const r = sel.await() catch |e| {
            drainDialSelect(gpa, &sel);
            return e;
        };
        drainDialSelect(gpa, &sel);
        return r.dialed;
    };
    const first = sel.await() catch |e| {
        drainDialSelect(gpa, &sel);
        return e;
    };
    drainDialSelect(gpa, &sel);
    switch (first) {
        .dialed => |d| return d,
        .stall => |w| return http.watchdogError(w, error.HungRequest),
    }
}
