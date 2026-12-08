//! One agent's slow MCP tool call must not hold up the others (ADR 0387).
//!
//! The fixture is a stdio server (`/bin/sh`) whose `wait` tool answers only
//! once a gate file exists, from a background job, so the server keeps
//! reading requests while the call is open. `ping` answers at once. Every
//! wait below is bounded; a test that would hang fails at its deadline
//! instead, and opens the gate so nothing it started is left running.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mcp = @import("mcp.zig");

pub const deadline_ms = 5_000;

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,
    reg: mcp.Registry,

    pub fn init(fx: *Fixture, gpa: std.mem.Allocator, io: Io, names: []const []const u8) !void {
        fx.tmp = std.testing.tmpDir(.{});
        errdefer fx.tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try fx.tmp.dir.realPath(io, &path_buf);
        fx.reg = mcp.Registry.empty(gpa, io);
        errdefer fx.reg.deinit();
        fx.reg.stdio_probe = false;
        fx.reg.lazy_stdio = false;
        fx.dir = try fx.reg.arena().dupe(u8, path_buf[0..len]);
        for (names) |name| _ = try fx.reg.addServer(name, "/bin/sh", &.{ "-c", try script(fx.reg.arena(), fx.dir, name) });
    }

    pub fn deinit(fx: *Fixture, io: Io) void {
        fx.openGate(io);
        fx.reg.deinit();
        fx.tmp.cleanup();
    }

    pub fn openGate(fx: *Fixture, io: Io) void {
        fx.tmp.dir.writeFile(io, .{ .sub_path = "gate", .data = "" }) catch {};
    }

    fn exists(fx: *Fixture, io: Io, name: []const u8) bool {
        fx.tmp.dir.access(io, name, .{}) catch return false;
        return true;
    }

    /// Waits until the server named `name` is inside its `wait` tool.
    pub fn awaitStarted(fx: *Fixture, io: Io, name: []const u8) !void {
        var buf: [64]u8 = undefined;
        const marker = try std.fmt.bufPrint(&buf, "{s}-started", .{name});
        var waited: u32 = 0;
        while (!fx.exists(io, marker)) : (waited += 10) {
            if (waited >= deadline_ms) return error.ServerNeverStarted;
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }

    /// How many `tools/call` requests for `tool` the server `name` has read.
    fn requests(fx: *Fixture, io: Io, gpa: std.mem.Allocator, name: []const u8, tool: []const u8) !usize {
        var buf: [64]u8 = undefined;
        const log = try std.fmt.bufPrint(&buf, "{s}-log", .{name});
        const text = fx.tmp.dir.readFileAlloc(io, log, gpa, .limited(1 << 20)) catch return 0;
        defer gpa.free(text);
        var needle_buf: [64]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buf, "\"name\":\"{s}\"", .{tool});
        return std.mem.count(u8, text, needle);
    }
};

/// The fixture server. `wait` first tells the client its tool list changed,
/// so the slow server is also a stale one when the next request looks.
/// `sleep` answers after `GRAFF_FIXTURE_SLEEP` seconds (the timing check).
fn script(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\D='{s}'; N='{s}'
        \\while read -r l; do
        \\  printf '%s\n' "$l" >> "$D/$N-log"
        \\  id=$(printf '%s' "$l" | sed -n 's/^{{"jsonrpc":"2.0","id":\([0-9]*\),.*/\1/p')
        \\  [ -z "$id" ] && continue
        \\  case "$l" in
        \\    *'"method":"initialize"'*) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"protocolVersion":"2025-06-18","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"f","version":"1"}}}}}}\n' "$id" ;;
        \\    *'"method":"tools/list"'*) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"tools":[{{"name":"wait","description":"d","inputSchema":{{"type":"object"}}}},{{"name":"sleep","description":"d","inputSchema":{{"type":"object"}}}},{{"name":"ping","description":"d","inputSchema":{{"type":"object"}}}}]}}}}\n' "$id" ;;
        \\    *'"name":"wait"'*) printf '{{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}}\n'; : > "$D/$N-started"
        \\      ( n=0; while [ ! -e "$D/gate" ] && [ $n -lt 1500 ]; do sleep 0.01; n=$((n+1)); done
        \\        printf '{{"jsonrpc":"2.0","id":%s,"result":{{"content":[{{"type":"text","text":"waited"}}]}}}}\n' "$id" ) & ;;
        \\    *'"name":"sleep"'*) : > "$D/$N-started"
        \\      ( sleep "${{GRAFF_FIXTURE_SLEEP:-3}}"; printf '{{"jsonrpc":"2.0","id":%s,"result":{{"content":[{{"type":"text","text":"slept"}}]}}}}\n' "$id" ) & ;;
        \\    *) printf '{{"jsonrpc":"2.0","id":%s,"result":{{"content":[{{"type":"text","text":"pong"}}]}}}}\n' "$id" ;;
        \\  esac
        \\done
    , .{ dir, name });
}

pub const Call = struct {
    reg: *mcp.Registry,
    gpa: std.mem.Allocator,
    tool: []const u8,
    text: ?[]u8 = null,
    is_error: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    pub fn run(c: *Call) void {
        defer c.done.store(true, .release);
        const out = c.reg.call(c.gpa, c.tool, .{ .object = .empty }) catch return;
        c.text = out.text;
        c.is_error = out.is_error;
    }

    pub fn deinit(c: *Call) void {
        if (c.text) |t| c.gpa.free(t);
    }
};

/// What a second agent does around its next model request while the first
/// agent's call is open: the pre-request MCP hook (merges, stale re-lists),
/// the image handoff, a catalog read, and a call to another server.
const OtherAgent = struct {
    reg: *mcp.Registry,
    gpa: std.mem.Allocator,
    other_tool: []const u8,
    pong: bool = false,
    tools_seen: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(o: *OtherAgent) void {
        defer o.done.store(true, .release);
        _ = @import("mcp_pages.zig").beforeRequest(o.reg);
        var imgs: [@import("image_inbox.zig").cap]@import("vision.zig").PendingImage = undefined;
        _ = @import("image_inbox.zig").handoff(o.reg, true, &imgs);
        const tools = o.reg.snapshotTools(o.gpa) catch return;
        o.tools_seen = tools.len;
        o.gpa.free(tools);
        const out = o.reg.call(o.gpa, o.other_tool, .{ .object = .empty }) catch return;
        defer o.gpa.free(out.text);
        o.pong = !out.is_error and std.mem.eql(u8, out.text, "pong");
    }
};

pub fn waitFor(io: Io, flag: *std.atomic.Value(bool), budget_ms: u32) bool {
    var waited: u32 = 0;
    while (!flag.load(.acquire)) : (waited += 10) {
        if (waited >= budget_ms) return false;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return true;
}

test "mcp concurrency: a slow call holds up neither another agent's request nor another server" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest; // /bin/sh
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(gpa, io, &.{ "slow", "fast" });
    defer fx.deinit(io);

    var slow: Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__wait" };
    defer slow.deinit();
    const t_slow = try std.Thread.spawn(.{}, Call.run, .{&slow});
    var other: OtherAgent = .{ .reg = &fx.reg, .gpa = gpa, .other_tool = "mcp__fast__ping" };
    var t_other: ?std.Thread = null;
    defer {
        fx.openGate(io); // a failing run still lets both threads finish
        t_slow.join();
        if (t_other) |t| t.join();
    }
    try fx.awaitStarted(io, "slow");

    t_other = try std.Thread.spawn(.{}, OtherAgent.run, .{&other});
    const in_time = waitFor(io, &other.done, deadline_ms);
    const slow_still_open = !slow.done.load(.acquire);
    fx.openGate(io);
    try std.testing.expect(in_time); // finished while the slow call was still open
    try std.testing.expect(slow_still_open);
    try std.testing.expect(other.pong);
    try std.testing.expectEqual(@as(usize, 6), other.tools_seen);
    try std.testing.expect(waitFor(io, &slow.done, deadline_ms));
    try std.testing.expectEqualStrings("waited", slow.text.?);
}

test "mcp concurrency: two calls to one server are still sent one at a time" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest; // /bin/sh
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(gpa, io, &.{"slow"});
    defer fx.deinit(io);

    var first: Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__wait" };
    defer first.deinit();
    var second: Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__ping" };
    defer second.deinit();
    const t_first = try std.Thread.spawn(.{}, Call.run, .{&first});
    var t_second: ?std.Thread = null;
    defer {
        fx.openGate(io);
        t_first.join();
        if (t_second) |t| t.join();
    }
    try fx.awaitStarted(io, "slow");
    t_second = try std.Thread.spawn(.{}, Call.run, .{&second});

    // The server keeps reading while `wait` is open, so a second request
    // written now would show in its log. It must not be written at all.
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    try std.testing.expectEqual(@as(usize, 0), try fx.requests(io, gpa, "slow", "ping"));
    try std.testing.expect(!second.done.load(.acquire));

    fx.openGate(io);
    try std.testing.expect(waitFor(io, &first.done, deadline_ms));
    try std.testing.expect(waitFor(io, &second.done, deadline_ms));
    try std.testing.expectEqualStrings("waited", first.text.?);
    try std.testing.expectEqualStrings("pong", second.text.?);
    try std.testing.expectEqual(@as(usize, 1), try fx.requests(io, gpa, "slow", "ping"));
}

// The headline number, printed rather than asserted: how long another
// agent's pre-request path takes while one call sleeps. Opt-in
// (`GRAFF_MCP_LOCK_TIMING=1`); it sleeps for seconds.
test "mcp concurrency: timing of another agent's request during a slow call" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest; // /bin/sh
    const env = std.c.getenv("GRAFF_MCP_LOCK_TIMING") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(env), "1")) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(gpa, io, &.{ "slow", "fast" });
    defer fx.deinit(io);

    var slow: Call = .{ .reg = &fx.reg, .gpa = gpa, .tool = "mcp__slow__sleep" };
    defer slow.deinit();
    const started = Io.Timestamp.now(io, .awake);
    const t_slow = try std.Thread.spawn(.{}, Call.run, .{&slow});
    defer t_slow.join();
    try fx.awaitStarted(io, "slow");
    const in_call = Io.Timestamp.now(io, .awake);
    var other: OtherAgent = .{ .reg = &fx.reg, .gpa = gpa, .other_tool = "mcp__fast__ping" };
    other.run();
    const finished = Io.Timestamp.now(io, .awake);
    _ = waitFor(io, &slow.done, 10_000);
    const slow_ms = started.untilNow(io, .awake).toMilliseconds();
    std.debug.print("\n[mcp-lock-timing] slow call {d} ms; other agent's pre-request path + call to another server: {d} ms (started {d} ms into the slow call)\n", .{
        slow_ms,
        in_call.durationTo(finished).toMilliseconds(),
        started.durationTo(in_call).toMilliseconds(),
    });
    try std.testing.expect(other.pong);
}
