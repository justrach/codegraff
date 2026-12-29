//! MCP stdio child-process shutdown and newline-delimited request/response.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// One newline-delimited JSON-RPC line. A payload that fills graff's 1 MiB
/// stdio reader used to surface as the opaque `WriteFailed` that auto-filed
/// #527/#528/#552; map the cap to a diagnosable error instead.
///
/// #1504: `takeDelimiter` leaves the stream unchanged on `StreamTooLong`, so
/// the oversized line stayed in the full buffer and every later call on the
/// server failed the same way. The rest of the line is now discarded. An
/// oversized notification is skipped (the reply being awaited follows it);
/// anything else fails only the call that was reading it.
pub fn takeLine(r: *Io.Reader) ![]u8 {
    while (true) {
        const line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                const notification = isNotification(r.buffered());
                _ = r.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => return error.McpClosed,
                    else => return e,
                };
                if (notification) continue;
                return error.McpResponseTooLarge;
            },
            else => return err,
        };
        return line orelse error.McpClosed;
    }
}

/// Whether the start of a JSON-RPC line is a server notification: a
/// `"method"` naming `notifications/…` with no `"result"` or `"error"` ahead of
/// it. Only the line's prefix is available once it overflows the buffer.
fn isNotification(prefix: []const u8) bool {
    const head = prefix[0..@min(prefix.len, 4096)];
    const key = std.mem.indexOf(u8, head, "\"method\"") orelse return false;
    if (std.mem.indexOf(u8, head[0..key], "\"result\"") != null) return false;
    if (std.mem.indexOf(u8, head[0..key], "\"error\"") != null) return false;
    var rest = std.mem.trimStart(u8, head[key + "\"method\"".len ..], " \t");
    if (rest.len == 0 or rest[0] != ':') return false;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    return std.mem.startsWith(u8, rest, "\"notifications/");
}

/// Write one newline-delimited request. A dead child (binary replaced
/// mid-session) used to fail the write as `WriteFailed`.
pub fn writeRequest(w: *Io.Writer, body: []const u8) !void {
    w.writeAll(body) catch |err| return mapClosed(err);
    w.writeByte('\n') catch |err| return mapClosed(err);
    w.flush() catch |err| return mapClosed(err);
}

fn mapClosed(err: anyerror) anyerror {
    return switch (err) {
        error.WriteFailed => error.McpClosed,
        else => err,
    };
}

const shutdown_grace_ms: u32 = 100;
const shutdown_poll_ms: u32 = 5;
const posix_groups = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// Spawn option: a new process group on POSIX so `stopChild` can reap
/// descendants (`npx`, headless Chrome helpers) with the leader (#2059).
pub const child_pgid: ?std.posix.pid_t = if (posix_groups) 0 else null;

const PosixPgid = if (posix_groups) struct {
    extern "c" fn getpgid(pid: c_int) c_int;
} else struct {
    fn getpgid(_: c_int) c_int {
        return -1;
    }
};

fn isOwnGroupLeader(pid: std.process.Child.Id) bool {
    if (comptime !posix_groups) return false;
    const pgid = PosixPgid.getpgid(@intCast(pid));
    const own = PosixPgid.getpgid(0);
    return pgid > 0 and pgid == pid and own != pgid;
}

fn finishReaped(io: Io, child: *std.process.Child) void {
    child.id = null;
    if (child.stdin) |f| {
        f.close(io);
        child.stdin = null;
    }
    if (child.stdout) |f| {
        f.close(io);
        child.stdout = null;
    }
    if (child.stderr) |f| {
        f.close(io);
        child.stderr = null;
    }
}

fn tryReapPosix(io: Io, child: *std.process.Child) bool {
    const pid = child.id orelse return true;
    var status: c_int = 0;
    while (true) {
        const rc = std.c.waitpid(@intCast(pid), &status, std.c.W.NOHANG);
        if (rc == 0) return false;
        if (rc == -1 and std.posix.errno(rc) == .INTR) continue;
        finishReaped(io, child);
        return true;
    }
}

fn waitReapWithin(io: Io, child: *std.process.Child, budget_ms: u32) bool {
    var waited: u32 = 0;
    while (true) {
        if (tryReapPosix(io, child)) return true;
        if (waited >= budget_ms) return false;
        const step = @min(shutdown_poll_ms, budget_ms - waited);
        io.sleep(.fromMilliseconds(step), .awake) catch return tryReapPosix(io, child);
        waited += step;
    }
}

fn groupAlive(pid: std.process.Child.Id) bool {
    if (comptime !posix_groups) return false;
    std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |err| return err != error.ProcessNotFound;
    return true;
}

fn killGroupGraceful(io: Io, pid: std.process.Child.Id) void {
    if (!groupAlive(pid)) return;
    std.posix.kill(-pid, .TERM) catch {};
    var waited: u32 = 0;
    while (waited < shutdown_grace_ms) {
        if (!groupAlive(pid)) return;
        const step = @min(shutdown_poll_ms, shutdown_grace_ms - waited);
        io.sleep(.fromMilliseconds(step), .awake) catch break;
        waited += step;
    }
    if (groupAlive(pid)) std.posix.kill(-pid, .KILL) catch {};
}

const max_tracked_pgids = 128;
var g_tracked_pgids: [max_tracked_pgids]std.atomic.Value(i32) = @splat(.init(0));
var g_shutting_down: std.atomic.Value(bool) = .init(false);
var g_spawning: std.atomic.Value(u32) = .init(0);
threadlocal var tls_in_spawn: bool = false;

fn registerGroup(maybe_pid: ?std.process.Child.Id) void {
    if (comptime !posix_groups) return;
    const raw = maybe_pid orelse return;
    const pid: i32 = @intCast(raw);
    if (pid <= 0) return;
    for (&g_tracked_pgids) |*slot| {
        if (slot.cmpxchgStrong(0, pid, .seq_cst, .monotonic) == null) break;
    }
    if (g_shutting_down.load(.seq_cst)) {
        std.posix.kill(-raw, .TERM) catch {};
    }
}

fn unregisterGroup(pid: std.process.Child.Id) void {
    if (comptime !posix_groups) return;
    const target: i32 = @intCast(pid);
    if (target <= 0) return;
    for (&g_tracked_pgids) |*slot| {
        _ = slot.cmpxchgStrong(target, 0, .seq_cst, .monotonic);
    }
}

/// Spawn a child in its own POSIX process group and register that group so
/// `signalTrackedGroups` tears it down if graff itself receives SIGTERM (#2059).
pub fn spawnGrouped(io: Io, options: std.process.SpawnOptions) !std.process.Child {
    var opts = options;
    if (comptime !posix_groups) return std.process.spawn(io, opts);
    opts.pgid = child_pgid;
    if (g_shutting_down.load(.seq_cst)) return error.Canceled;
    _ = g_spawning.fetchAdd(1, .seq_cst);
    tls_in_spawn = true;
    defer {
        tls_in_spawn = false;
        _ = g_spawning.fetchSub(1, .seq_cst);
    }
    if (g_shutting_down.load(.seq_cst)) return error.Canceled;
    const child = try std.process.spawn(io, opts);
    registerGroup(child.id);
    return child;
}

/// Async-signal-safe teardown of tracked child process groups when graff
/// receives SIGTERM (#2059). Uses atomics, `nanosleep`, `kill`, and `waitpid`.
pub fn signalTrackedGroups(sig: std.posix.SIG) void {
    if (comptime !posix_groups) return;
    g_shutting_down.store(true, .seq_cst);
    const ts: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
    const own_spawn: u32 = @intFromBool(tls_in_spawn);
    var waits: usize = 0;
    while (waits < 25 and g_spawning.load(.seq_cst) > own_spawn) : (waits += 1) {
        _ = std.c.nanosleep(&ts, null);
    }
    var any = false;
    for (&g_tracked_pgids) |*slot| {
        const pid = slot.load(.seq_cst);
        if (pid <= 0) continue;
        std.posix.kill(-pid, sig) catch {};
        any = true;
    }
    if (!any) return;
    var status: c_int = 0;
    var poll: usize = 0;
    while (poll < 100) : (poll += 1) {
        var remaining = false;
        for (&g_tracked_pgids) |*slot| {
            const pid = slot.load(.seq_cst);
            if (pid <= 0) continue;
            const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (rc == 0 or (rc == -1 and std.posix.errno(rc) == .INTR)) {
                remaining = true;
            } else {
                _ = slot.cmpxchgStrong(pid, 0, .seq_cst, .monotonic);
            }
        }
        if (!remaining) return;
        _ = std.c.nanosleep(&ts, null);
    }
    for (&g_tracked_pgids) |*slot| {
        const pid = slot.load(.seq_cst);
        if (pid <= 0) continue;
        std.posix.kill(-pid, .KILL) catch {};
        _ = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        _ = slot.cmpxchgStrong(pid, 0, .seq_cst, .monotonic);
    }
}

/// Signal a normal stdio-server shutdown with EOF, polling `waitpid(WNOHANG)`
/// so clean exits return immediately without a fixed sleep or canceled-wait
/// panic. Escalates to SIGTERM then SIGKILL on the process group we created so
/// wrapper launchers and browser helpers do not become zombies (#2059).
pub fn stopChild(io: Io, child: *std.process.Child) void {
    const pid = child.id orelse return;
    const grouped = isOwnGroupLeader(pid);
    if (child.stdin) |stdin| {
        stdin.close(io);
        child.stdin = null;
    }
    if (comptime !posix_groups) {
        io.sleep(.fromMilliseconds(shutdown_grace_ms), .awake) catch {};
        child.kill(io);
        return;
    }
    defer unregisterGroup(pid);
    if (waitReapWithin(io, child, shutdown_grace_ms)) {
        if (grouped) killGroupGraceful(io, pid);
        return;
    }
    std.posix.kill(if (grouped) -pid else pid, .TERM) catch {};
    if (waitReapWithin(io, child, shutdown_grace_ms)) {
        if (grouped and groupAlive(pid)) std.posix.kill(-pid, .KILL) catch {};
        return;
    }
    std.posix.kill(if (grouped) -pid else pid, .KILL) catch {};
    if (child.id != null) _ = child.wait(io) catch child.kill(io);
}

test "takeLine: one JSON-RPC line" {
    var reader: Io.Reader = .fixed("{\"ok\":true}\nnext\n");
    const line = try takeLine(&reader);
    try std.testing.expectEqualStrings("{\"ok\":true}", line);
}

/// A stream whose first line overflows a 64-byte reader buffer.
fn oversizedStream(comptime head: []const u8) []const u8 {
    const pad: [200]u8 = @splat('x');
    return head ++ pad ++ "\"}\n{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}\n";
}

test "takeLine #1504: an oversized notification is skipped and the reply still arrives" {
    var buf: [64]u8 = undefined;
    var tr: std.testing.Reader = .init(&buf, &.{.{ .buffer = oversizedStream("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"m\":\"") }});
    tr.artificial_limit = .limited(16);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}", try takeLine(&tr.interface));
}

test "takeLine #1504: an oversized reply fails its own call and the stream stays usable" {
    var buf: [64]u8 = undefined;
    var tr: std.testing.Reader = .init(&buf, &.{.{ .buffer = oversizedStream("{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{\"text\":\"") }});
    tr.artificial_limit = .limited(16);
    try std.testing.expectError(error.McpResponseTooLarge, takeLine(&tr.interface));
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}", try takeLine(&tr.interface));
}

test "#2059: stopChild reaps a process-group grandchild" {
    if (comptime !posix_groups) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/marker", .{&tmp.sub_path});
    defer std.testing.allocator.free(marker);
    const script = try std.fmt.allocPrint(std.testing.allocator, "(sleep 0.8; printf survived > '{s}') >/dev/null 2>&1 & sleep 30", .{marker});
    defer std.testing.allocator.free(script);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = child_pgid,
    });
    io.sleep(.fromMilliseconds(50), .awake) catch {};
    stopChild(io, &child);
    io.sleep(.fromMilliseconds(1_200), .awake) catch {};
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "marker", .{}));
}

test "#2059: stopChild returns promptly when a child exits on EOF" {
    if (comptime !posix_groups) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "cat >/dev/null" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = child_pgid,
    });
    io.sleep(.fromMilliseconds(20), .awake) catch {};
    const start = Io.Timestamp.now(io, .awake);
    stopChild(io, &child);
    const elapsed_ms = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    try std.testing.expect(elapsed_ms < 80);
    try std.testing.expect(child.id == null);
}

test "#2059: signalTrackedGroups stops and reaps tracked process groups" {
    if (comptime !posix_groups) return error.SkipZigTest;
    const io = std.testing.io;
    defer g_shutting_down.store(false, .seq_cst);
    const child = try spawnGrouped(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.stdin) |f| f.close(io);
    const pid = child.id.?;
    try std.testing.expect(groupAlive(pid));
    signalTrackedGroups(.TERM);
    io.sleep(.fromMilliseconds(20), .awake) catch {};
    try std.testing.expect(!groupAlive(pid));
    const target: i32 = @intCast(pid);
    for (&g_tracked_pgids) |*slot| {
        try std.testing.expect(slot.load(.seq_cst) != target);
    }
}

test "isNotification reads only the JSON-RPC envelope" {
    try std.testing.expect(isNotification("{\"jsonrpc\":\"2.0\", \"method\" : \"notifications/message\",\"params\":{"));
    try std.testing.expect(!isNotification("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"sampling/createMessage\""));
    try std.testing.expect(!isNotification("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"method\":\"notifications/x\""));
    try std.testing.expect(!isNotification("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"text\":\"\\\"method\\\":\\\"notifications/x"));
}
