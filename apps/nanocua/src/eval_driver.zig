//! nanocua-eval-driver: the live utility eval's MCP server on stdio
//! (evals/utility/LIVE.md). nanocua's own hub, tool catalog and macOS backend
//! answer every call, so refs, the lines and compact formats and the compact
//! diffs behave as the app's do for one connection. Calls are confined to the
//! one app the eval launched (eval_confine.zig): no other pid, no whole
//! screen, screenshots, launches, hovers, menus or full-screen and minimize
//! buttons. Input is on for this one
//! connection because the eval starts it, not a person; nothing here touches
//! nanocua.app, its socket or its switches, and no permission is requested.
//!
//!   nanocua-eval-driver --pid N --app NAME     MCP on stdio, one call at a time
//!   nanocua-eval-driver --probe N              one lines-format read, then exit
//!   nanocua-eval-driver --reachable N          exit 0 if app N's main window is on
//!                                              the user's current Space (read only)
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const mcp = @import("mcp.zig");
const tools = @import("tools.zig");
const server = @import("server.zig");
const confine = @import("eval_confine.zig");
const backend = @import("mac/backend.zig");
const ax = @import("mac/ax.zig");
const cf = @import("mac/cf.zig");
const windows = @import("mac/windows.zig");

extern "c" fn dispatch_main() noreturn;
extern "c" fn signal(sig: c_int, handler: usize) usize;

/// The driver's only connection.
const conn: u64 = 1;

const Driver = struct {
    gpa: std.mem.Allocator,
    pid: i32,
    name: []const u8,
    mac: backend.Mac,
    hub: mcp.Hub,
    lines: server.Lines = .{},
    /// Lines not yet handled: one tools/call runs at a time, so a ref is
    /// checked against the tree the call will really use.
    queue: std.ArrayList([]u8) = .empty,
    busy: bool = false,
    eof: bool = false,
};

var d: Driver = undefined;

fn zero() f64 {
    return 0;
}

fn send(_: *anyopaque, _: u64, line: []const u8) void {
    if (!server.writeAll(1, line) or !server.writeAll(1, "\n")) std.process.exit(0);
    if (d.busy) {
        d.busy = false;
        objc.dispatchMain(null, pump);
    }
}

fn readable(_: ?*anyopaque) callconv(.c) void {
    var buf: [64 * 1024]u8 = undefined;
    const n = std.c.read(0, &buf, buf.len);
    if (n <= 0) {
        d.eof = true;
    } else if (!d.lines.feed(d.gpa, buf[0..@intCast(n)], &d, queued)) d.eof = true;
    pump(null);
}

fn queued(drv: *Driver, line: []const u8) void {
    const copy = drv.gpa.dupe(u8, line) catch return;
    drv.queue.append(drv.gpa, copy) catch drv.gpa.free(copy);
}

fn pump(_: ?*anyopaque) callconv(.c) void {
    while (!d.busy) {
        if (d.queue.items.len == 0) {
            if (d.eof) std.process.exit(0);
            return;
        }
        const line = d.queue.orderedRemove(0);
        defer d.gpa.free(line);
        handle(line);
    }
}

fn handle(line: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return d.hub.handle(conn, line);
    if (msg != .object) return d.hub.handle(conn, line);
    const method = msg.object.get("method") orelse return;
    const id_v = msg.object.get("id") orelse return d.hub.handle(conn, line);
    if (method != .string or !std.mem.eql(u8, method.string, "tools/call")) return d.hub.handle(conn, line);
    const params = tools.Args.of(msg.object.get("params"));
    const name = params.string("name") orelse return d.hub.handle(conn, line);
    const tool = tools.Tool.parse(name) orelse return d.hub.handle(conn, line);
    const id = std.json.Stringify.valueAlloc(a, id_v, .{}) catch return;
    const args: ?std.json.Value = if (params.obj) |o| o.get("arguments") else null;
    d.busy = true;
    const decision = confine.decide(a, tool, args, d.pid, d.name) catch return refuse(a, id, "The eval driver is out of memory.");
    const forward = switch (decision) {
        .refuse => |why| return refuse(a, id, why),
        .forward => |v| v,
    };
    if (tool != .get_ui_tree) if (tools.Args.of(forward).int("ref")) |r| if (offLimitsRef(r)) |why| return refuse(a, id, why);
    var aw: std.Io.Writer.Allocating = .init(a);
    aw.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":", .{ id, @tagName(tool) }) catch return;
    std.json.Stringify.value(forward, .{}, &aw.writer) catch return;
    aw.writer.writeAll("}}") catch return;
    d.hub.handle(conn, aw.written());
}

/// Why ref `r` of the last tree may not be acted on, if it may not. The
/// backend's queue is idle here (one call at a time), so its refs can be read.
fn offLimitsRef(r: i64) ?[]const u8 {
    const session = d.mac.sessions.get(conn) catch return null;
    const el = session.refs.get(r) orelse return null;
    var role: [64]u8 = undefined;
    var subrole: [64]u8 = undefined;
    return confine.offLimits(ax.copyText(&role, el, "AXRole"), ax.copyText(&subrole, el, "AXSubrole"));
}

fn refuse(a: std.mem.Allocator, id: []const u8, why: []const u8) void {
    var aw: std.Io.Writer.Allocating = .init(a);
    mcp.writeResult(&aw.writer, id, &.{.{ .text = why }}, true) catch return;
    send(undefined, conn, aw.written());
}

/// One lines-format read of `pid`, for the eval's own checks after a run.
fn probe(gpa: std.mem.Allocator, pid: i32) !u8 {
    if (!backend.accessibility()) {
        std.debug.print("no Accessibility permission\n", .{});
        return 3;
    }
    ax.setTimeout(2.0);
    var refs: ax.Refs = .{ .gpa = gpa };
    defer refs.deinit();
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const outcome = try ax.writeTree(&refs, &aw.writer, pid, .{ .max_nodes = 2000 });
    var err: [256]u8 = undefined;
    if (outcome.formatError(&err, pid)) |msg| {
        std.debug.print("{s}\n", .{msg});
        return 4;
    }
    _ = server.writeAll(1, aw.written());
    return 0;
}

/// Whether app `pid` has a main window on the user's current Space, from the
/// window list alone: nothing is read from the app, focused or moved. 0 yes,
/// 1 no window yet, 5 a window off this Space or minimized.
fn reachable(pid: i32) u8 {
    const w = windows.main(pid) orelse return 1;
    return if (w.onscreen) 0 else 5;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var pid: ?i32 = null;
    var name: []const u8 = "";
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--probe")) return probe(init.gpa, try std.fmt.parseInt(i32, v, 10));
        if (std.mem.eql(u8, args[i], "--reachable")) return reachable(try std.fmt.parseInt(i32, v, 10));
        if (std.mem.eql(u8, args[i], "--pid")) pid = try std.fmt.parseInt(i32, v, 10);
        if (std.mem.eql(u8, args[i], "--app")) name = v;
    }
    if (pid == null or pid.? <= 0 or name.len == 0) {
        std.debug.print("usage: nanocua-eval-driver --pid N --app NAME | --probe N | --reachable N\n", .{});
        return 2;
    }
    // A closed client is a failed write, not a signal.
    _ = signal(13, 1); // SIGPIPE, SIG_IGN
    d = .{
        .gpa = init.gpa,
        .pid = pid.?,
        .name = name,
        .mac = .init(init.gpa),
        .hub = undefined,
    };
    d.hub = .{
        .gpa = init.gpa,
        .sink = .{ .ptr = &d, .send = send },
        .backend = d.mac.backend(),
        .clock = zero,
        .actor_flag = &d.mac.actor,
    };
    d.hub.setInput(true);
    _ = try nanoui.fdwatch.readable(0, null, readable);
    dispatch_main();
}
