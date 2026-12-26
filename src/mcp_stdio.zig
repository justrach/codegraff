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

const shutdown_grace = std.Io.Duration.fromMilliseconds(100);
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

/// Signal a normal stdio-server shutdown with EOF, but never let a server's
/// SIGTERM handler stall the CLI. Do not `Child.wait` during the grace
/// window: a canceled POSIX wait clears `id` without reaping, and a second
/// wait then panics. Sleep, then SIGTERM/SIGKILL the process group we
/// created so wrapper launchers and browser helpers do not become zombies
/// (#2059).
pub fn stopChild(io: Io, child: *std.process.Child) void {
    const pid = child.id orelse return;
    const grouped = isOwnGroupLeader(pid);
    if (child.stdin) |stdin| {
        stdin.close(io);
        child.stdin = null;
    }
    io.sleep(shutdown_grace, .awake) catch {};
    if (comptime !posix_groups) {
        child.kill(io);
        return;
    }
    // Leader exit is not tree exit: `npx` and a background subshell can leave
    // descendants in the group. Always SIGKILL a group we created.
    if (grouped) {
        std.posix.kill(-pid, .TERM) catch {};
        io.sleep(shutdown_grace, .awake) catch {};
        std.posix.kill(-pid, .KILL) catch {};
    } else {
        std.posix.kill(pid, .TERM) catch {};
        io.sleep(shutdown_grace, .awake) catch {};
        std.posix.kill(pid, .KILL) catch {};
    }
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
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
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

test "isNotification reads only the JSON-RPC envelope" {
    try std.testing.expect(isNotification("{\"jsonrpc\":\"2.0\", \"method\" : \"notifications/message\",\"params\":{"));
    try std.testing.expect(!isNotification("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"sampling/createMessage\""));
    try std.testing.expect(!isNotification("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"method\":\"notifications/x\""));
    try std.testing.expect(!isNotification("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"text\":\"\\\"method\\\":\\\"notifications/x"));
}
