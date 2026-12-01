//! Live ACP v2 child sessions. A child is bound to the root and connection that
//! announced it. The activity mutex orders membership changes with root state;
//! complete child frames use the same transport lock as the root's LineWriter.
const std = @import("std");
const Io = std.Io;
const proto = @import("acp_protocol.zig");
const v2 = @import("acp_v2.zig");
const linked = @import("acp_child_stream.zig").writeLinked;
const Why = @import("subagent_reason.zig").Why;
const a = std.heap.page_allocator;
const eq = std.mem.eql;

pub const Handle = u64;
const Item = struct {
    token: Handle,
    owner: []const u8,
    id: []const u8,
    detached: bool,
    cancelled: bool = false,

    fn deinit(self: Item) void {
        a.free(self.owner);
        a.free(self.id);
    }
};
const State = enum { idle, running, requires_action };
var foreground: State = .idle;
var mu: Io.Mutex = .init;
var wire: ?*Io.Writer = null;
var transport: *Io.Mutex = undefined;
var connection_io: Io = undefined;
var installed = std.atomic.Value(bool).init(false);
var root: []const u8 = "";
var items: std.ArrayList(Item) = .empty;
var next: Handle = 0;
// Completed jobs keep their token until reaping. A rebind starts a fresh epoch
// so a handoff can never announce a previous root's worker to this client.
var epoch_start: Handle = 1;

pub fn install(io: Io, out: *Io.Writer, lock: *Io.Mutex) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    wire = out;
    transport = lock;
    connection_io = io;
    installed.store(true, .release);
}

pub fn uninstall(io: Io) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    installed.store(false, .release);
    wire = null;
    if (root.len != 0) a.free(root);
    root = "";
    foreground = .idle;
    for (items.items) |item| item.deinit();
    items.deinit(a);
    items = .empty;
}

pub fn attach(io: Io, sid: []const u8) void {
    if (!v2.on() or sid.len == 0) return;
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    attachLocked(sid) catch {};
}

fn attachLocked(sid: []const u8) !void {
    if (wire == null or eq(u8, root, sid)) return;
    const id = try a.dupe(u8, sid);
    if (root.len != 0) a.free(root);
    root = id;
    epoch_start = next + 1;
    foreground = .idle;
}

/// Keep live child updates on the far side of the replay barrier and reply.
/// The caller flushes the staging writer before ending this scope.
pub fn beginResume(io: Io, sid: []const u8) !void {
    mu.lockUncancelable(io);
    errdefer mu.unlock(io);
    try attachLocked(sid);
}

pub fn resumeStateLocked(w: *Io.Writer, sid: []const u8) !void {
    if (wire != null) return snapshot(w);
    try notify(w, sid, .{ .sessionUpdate = "state_update", .state = "idle", .background = Background{ .sid = sid } });
}

pub fn endResume(io: Io) void {
    mu.unlock(io);
}

fn index(token: Handle) ?usize {
    for (items.items, 0..) |item, i| if (item.token == token) return i;
    return null;
}

fn live(item: Item) ?*Io.Writer {
    return if (v2.on() and eq(u8, root, item.owner)) wire else null;
}

const Background = struct {
    sid: []const u8,
    pub fn jsonStringify(self: Background, s: anytype) !void {
        try s.beginArray();
        for (items.items) |item| {
            if (item.detached and eq(u8, item.owner, self.sid))
                try s.write(.{ .type = "subagent", .sessionId = item.id });
        }
        try s.endArray();
    }
};

fn WithBackground(comptime T: type) type {
    return struct {
        update: T,
        sid: []const u8,
        pub fn jsonStringify(self: @This(), s: anytype) !void {
            try s.beginObject();
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                try s.objectField(name);
                try s.write(@field(self.update, name));
            }
            try s.objectField("background");
            try s.write(Background{ .sid = self.sid });
            try s.endObject();
        }
    };
}

fn notify(w: *Io.Writer, sid: []const u8, update: anytype) !void {
    try proto.writeNotification(w, "session/update", .{ .sessionId = sid, .update = update });
}

pub fn writeState(w: *Io.Writer, sid: []const u8, update: anytype) !void {
    // The protocol-only embed and unit tests do not install a live transport.
    if (!installed.load(.acquire)) return notify(w, sid, update);
    const io = connection_io;
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    if (wire == null or !eq(u8, root, sid) or root.len == 0) return notify(w, sid, update);
    foreground = std.meta.stringToEnum(State, update.state) orelse return notify(w, sid, update);
    try notify(w, sid, WithBackground(@TypeOf(update)){ .update = update, .sid = sid });
    // Flush the staging writer before releasing membership: a child must not
    // publish a newer background set and then have it overwritten by this one.
    try w.flush();
}

fn snapshot(out: *Io.Writer) !void {
    try notify(out, root, .{ .sessionUpdate = "state_update", .state = @tagName(foreground), .background = Background{ .sid = root } });
}

pub fn announceChild(io: Io, id: []const u8, name: []const u8, task: []const u8, call_id: []const u8, cwd: ?[]const u8, detached: bool) ?Handle {
    if (!v2.on() or id.len == 0 or call_id.len == 0) return null;
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const out = wire orelse return null;
    if (root.len == 0) return null;
    items.ensureUnusedCapacity(a, 1) catch return null;
    const owner = a.dupe(u8, root) catch return null;
    const child = a.dupe(u8, id) catch {
        a.free(owner);
        return null;
    };
    next += 1;
    items.appendAssumeCapacity(.{ .token = next, .owner = owner, .id = child, .detached = detached });
    transport.lockUncancelable(io);
    defer transport.unlock(io);
    notify(out, root, .{
        .sessionUpdate = "subagent_update",
        .sessionId = id,
        .title = name,
        .description = @import("util.zig").utf8Prefix(task, 2048),
        .cwd = if (cwd) |path| (if (std.fs.path.isAbsolute(path)) path else null) else null,
        .capabilities = .{ .cancel = @as(struct {}, .{}) },
        ._meta = .{ .@"graff/parentToolCallId" = call_id },
    }) catch {
        items.pop().?.deinit();
        return null;
    };
    if (detached) snapshot(out) catch {};
    out.flush() catch {};
    return next;
}

pub fn childStart(io: Io, token: Handle, task: []const u8) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const item = items.items[index(token) orelse return];
    const out = live(item) orelse return;
    transport.lockUncancelable(io);
    defer transport.unlock(io);
    linked(out, item.owner, item.id, task) catch return;
    notify(out, item.owner, .{ .sessionUpdate = "subagent_update", .sessionId = item.id, .state = .{ .state = "running" } }) catch return;
    notify(out, item.id, .{ .sessionUpdate = "state_update", .state = "running" }) catch return;
    out.flush() catch {};
}

/// Mirror a real insertion into the worker history or the parent's finding mailbox.
/// This is observation only: a wire event never inserts a message into the model.
pub fn childMessage(io: Io, token: Handle, from_child: bool, text: []const u8) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const item = items.items[index(token) orelse return];
    const out = live(item) orelse return;
    transport.lockUncancelable(io);
    defer transport.unlock(io);
    linked(out, if (from_child) item.id else item.owner, if (from_child) item.owner else item.id, text) catch return;
    out.flush() catch {};
}

/// Both endpoints have been announced on this attachment. The jobs registry
/// has rechecked the owner, successful source, route and the selected final field.
pub fn handoff(io: Io, source: Handle, source_id: []const u8, target: Handle, text: []const u8) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    if (source < epoch_start or source >= target) return;
    const item = items.items[index(target) orelse return];
    const out = live(item) orelse return;
    transport.lockUncancelable(io);
    defer transport.unlock(io);
    linked(out, source_id, item.id, text) catch return;
    out.flush() catch {};
}

pub fn childEvent(io: Io, token: Handle, ctx: anytype, event: anytype, comptime emit: anytype) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const item = items.items[index(token) orelse return];
    const out = live(item) orelse return;
    transport.lockUncancelable(io);
    defer transport.unlock(io);
    emit(ctx, out, item.id, event);
    out.flush() catch {};
}

pub fn childFinish(io: Io, token: Handle, outcome: []const u8, report: ?[]const u8) void {
    childFinishReason(io, token, outcome, report, null);
}

pub fn childFinishReason(io: Io, token: Handle, outcome: []const u8, report: ?[]const u8, why: ?Why) void {
    _ = settleChild(io, token, outcome, report, why);
}

/// Removal is the single decision point shared by the wire and the collector.
/// A cancel racing with the final response wins both, or neither.
pub fn settleChild(io: Io, token: Handle, outcome: []const u8, report: ?[]const u8, why: ?Why) bool {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const item = items.swapRemove(index(token) orelse return true);
    defer item.deinit();
    defer @import("acp_citations.zig").endTurn(item.id);
    const cancelled = item.cancelled or eq(u8, outcome, "cancelled");
    const stop: []const u8 = if (cancelled) "cancelled" else if (eq(u8, outcome, "completed")) "end_turn" else "error";
    if (live(item)) |out| {
        transport.lockUncancelable(io);
        defer transport.unlock(io);
        const reason = if (item.cancelled) Why{ .reason = "Worker cancelled", .failure_kind = "cancelled" } else why;
        emitFinal(out, item, stop, report, reason);
    }
    return cancelled;
}

fn emitFinal(out: *Io.Writer, item: Item, stop: []const u8, report: ?[]const u8, why: ?Why) void {
    if (eq(u8, stop, "end_turn")) if (report) |text| if (text.len != 0) linked(out, item.id, item.owner, text) catch return;
    const err_info = if (eq(u8, stop, "error")) @as(?struct { code: i32 = -32603, message: []const u8 }, .{ .message = if (why) |v| v.reason else "Worker failed" }) else null;
    const state = .{ .state = "idle", .stopReason = stop, .@"error" = err_info };
    const meta = if (why) |v| .{ .@"graff/subagent" = .{ .reason = v.reason, .failureKind = v.failure_kind } } else null;
    notify(out, item.owner, .{ .sessionUpdate = "subagent_update", .sessionId = item.id, .state = state, .capabilities = @as(?struct {}, null), ._meta = meta }) catch return;
    notify(out, item.id, .{ .sessionUpdate = "state_update", .state = "idle", .stopReason = stop, .@"error" = err_info }) catch return;
    if (item.detached) snapshot(out) catch {};
    out.flush() catch {};
}

pub fn cancelChild(io: Io, id: []const u8) bool {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    for (items.items) |*item| {
        if (!eq(u8, item.owner, root) or !eq(u8, item.id, id)) continue;
        item.cancelled = true;
        return true;
    }
    return false;
}

pub fn interrupted(io: Io, token: Handle, foreground_cancel: bool) bool {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    const item = items.items[index(token) orelse return true];
    return item.cancelled or (!item.detached and foreground_cancel);
}

pub fn close(io: Io, sid: []const u8) void {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    if (!eq(u8, sid, root) or root.len == 0) return;
    var i: usize = 0;
    while (i < items.items.len) {
        if (eq(u8, items.items[i].owner, sid)) items.swapRemove(i).deinit() else i += 1;
    }
    a.free(root);
    root = "";
    foreground = .idle;
}
