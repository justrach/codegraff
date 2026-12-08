//! Provider Retry-After (429/503): how long request() waits before retrying a
//! throttled attempt. The value belongs to the agent whose response carried
//! it (`Agent.retry_after_ms`, cleared at each attempt), so subagents and the
//! root agent throttled at the same time each wait their own server's ask.
const std = @import("std");

/// Max backoff we honor from a provider's Retry-After (429/503), mirroring
/// opencode's default cap. A larger server value is clamped to this.
pub const cap_ms: u64 = 30_000;

/// Pure: resolve Retry-After headers to a backoff in ms (0 = none/unparseable).
/// Prefers the millisecond form (`retry-after-ms`, which Anthropic/OpenAI send on
/// 429s); `retry-after` is integer seconds — the HTTP-date form is ignored (0),
/// falling back to our own exponential backoff. Capped at cap_ms.
pub fn parse(retry_after: ?[]const u8, retry_after_ms: ?[]const u8) u64 {
    if (retry_after_ms) |v| {
        if (std.fmt.parseInt(u64, std.mem.trim(u8, v, " \t"), 10)) |ms| return @min(ms, cap_ms) else |_| {}
    }
    if (retry_after) |v| {
        if (std.fmt.parseInt(u64, std.mem.trim(u8, v, " \t"), 10)) |secs| return @min(secs *| 1000, cap_ms) else |_| {}
    }
    return 0;
}

/// A 429/503 response's Retry-After, so the throttle backoff waits exactly as
/// long as the server asked (#retry-after).
pub fn ofResponse(response: *const std.http.Client.Response) u64 {
    var ra: ?[]const u8 = null;
    var ra_ms: ?[]const u8 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            ra = h.value;
        } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after-ms")) {
            ra_ms = h.value;
        }
    }
    return parse(ra, ra_ms);
}

test "retryAfterMs: seconds, ms preferred, cap, HTTP-date/none -> 0 (#retry-after)" {
    try std.testing.expectEqual(@as(u64, 5000), parse("5", null)); // integer seconds
    try std.testing.expectEqual(@as(u64, 1500), parse(null, "1500")); // millisecond form
    try std.testing.expectEqual(@as(u64, 1500), parse("60", "1500")); // ms preferred over seconds
    try std.testing.expectEqual(@as(u64, cap_ms), parse("120", null)); // 120s clamped to 30s
    try std.testing.expectEqual(@as(u64, 3000), parse(" 3 ", null)); // whitespace-trimmed
    try std.testing.expectEqual(@as(u64, 0), parse(null, null)); // no header -> our backoff
    try std.testing.expectEqual(@as(u64, 0), parse("Wed, 21 Oct 2025 07:28:00 GMT", null)); // HTTP-date form ignored
}

test "agents throttled at once on different threads each keep their own Retry-After" {
    const Throttled = struct {
        /// One agent's request() loop: clear at attempt start, capture from
        /// its own 429, read back for the backoff.
        fn run(head_bytes: []const u8, want: u64, wrong: *std.atomic.Value(u32)) void {
            const head = std.http.Client.Response.Head.parse(head_bytes) catch {
                _ = wrong.fetchAdd(1, .monotonic);
                return;
            };
            const response: std.http.Client.Response = .{ .request = undefined, .head = head };
            var retry_after_ms: u64 = 0;
            for (0..2000) |_| {
                retry_after_ms = 0;
                retry_after_ms = ofResponse(&response);
                if (retry_after_ms != want) _ = wrong.fetchAdd(1, .monotonic);
            }
        }
    };
    const heads = [_][]const u8{
        "HTTP/1.1 429 Too Many Requests\r\nretry-after-ms: 1200\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 429 Too Many Requests\r\nretry-after: 7\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 90\r\ncontent-length: 0\r\n\r\n",
    };
    const wants = [_]u64{ 1200, 7000, 0, cap_ms };
    var wrong: std.atomic.Value(u32) = .init(0);
    var threads: [heads.len]std.Thread = undefined;
    for (&threads, heads, wants) |*t, h, w| t.* = try std.Thread.spawn(.{}, Throttled.run, .{ h, w, &wrong });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), wrong.load(.acquire));
}

test "a throttled POST hands its Retry-After to the caller's sink, not a global" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const http = @import("http.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Srv = struct {
        fn run(io_: std.Io, server: *std.Io.net.Server) void {
            const c = server.accept(io_) catch return;
            defer c.close(io_);
            var rbuf: [4096]u8 = undefined;
            var sr = std.Io.net.Stream.Reader.init(c, io_, &rbuf);
            while (true) {
                const l = (sr.interface.takeDelimiter('\n') catch return) orelse return;
                if (l.len == 0 or (l.len == 1 and l[0] == '\r')) break;
            }
            _ = sr.interface.take(2) catch {}; // the "{}" body
            var wbuf: [256]u8 = undefined;
            var sw = std.Io.net.Stream.Writer.init(c, io_, &wbuf);
            sw.interface.writeAll("HTTP/1.1 429 Too Many Requests\r\nretry-after-ms: 1234\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
            sw.interface.flush() catch {};
        }
    };
    var addr = try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0");
    var server = try std.Io.net.IpAddress.listen(&addr, io, .{});
    var fut = io.async(Srv.run, .{ io, &server });
    defer fut.await(io);
    defer server.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/x", .{server.socket.address.getPort()});
    const provider: @import("provider.zig").Provider = .{ .id = "test", .kind = .openai, .auth = .x_api_key, .url = url, .api_key = "k", .model = "m", .context = 0 };
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var sink: u64 = 0;
    if (http.postWatchedRetry(gpa, io, &client, provider, "{}", null, &sink)) |resp| {
        gpa.free(resp);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.RateLimited, err);
    try std.testing.expectEqual(@as(u64, 1234), sink);
}
