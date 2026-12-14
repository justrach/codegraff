//! Graff's HTTP/2 request/response contract over the pinned http-zig transport.
//!
//! `agent_stream_h2.postStream` is only reachable through a TLS `http2_pool`
//! session, and the repo has no TLS test server to mock one against. So this
//! drives the same contract one layer down, with graff's own code on both ends
//! of it: graff's `providerHeadersWithConv` extras and request body go out
//! through `http_zig.Conn.startLines`, and the response comes back through the
//! `LineStream.readLine` loop that postStream runs. The peer is scripted HTTP/2
//! frame bytes over a fixed Reader/Writer -- no socket, TLS or network.
//!
//! The body is deliberately larger than both the 16384 frame cap and the 65535
//! initial windows. That is the case http-zig used to send as one DATA frame,
//! earning FRAME_SIZE_ERROR / FLOW_CONTROL_ERROR and -- because Session maps
//! those onto a fallback -- a silent drop to HTTP/1.1 that no test could see.

const std = @import("std");
const Io = std.Io;
const http_zig = @import("http_zig");
const http_headers = @import("http_headers.zig");
const ict = @import("http_client_integration_tests.zig");

const sse_body =
    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"root-ok\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n";

/// The shape postStream builds from providerHeadersWithConv: lower-cased names
/// in an http_zig.Header array. Copied rather than skipped so a change to the
/// header names or their casing fails here and not only against a live provider.
fn h2Extras(std_hdrs: []const std.http.Header, out: *[20]http_zig.Header, store: *[16][64]u8) []http_zig.Header {
    var n: usize = 0;
    for (std_hdrs, 0..) |h, i| {
        if (i >= store.len or n >= out.len) break;
        out[n] = .{
            .name = std.ascii.lowerString(&store[i], h.name),
            .value = h.value,
        };
        n += 1;
    }
    return out[0..n];
}

/// DATA frames the client emitted: count, widest frame, where END_STREAM sat.
fn scanData(gpa: std.mem.Allocator, written: []const u8, out: *std.ArrayList(u8)) !struct { frames: usize, biggest: usize, end_stream_frame: usize } {
    out.clearRetainingCapacity();
    var i: usize = 0;
    if (std.mem.startsWith(u8, written, http_zig.preface)) i = http_zig.preface.len;
    var frames: usize = 0;
    var biggest: usize = 0;
    var end_stream_frame: usize = 0;
    while (i + 9 <= written.len) {
        const len = (@as(usize, written[i]) << 16) | (@as(usize, written[i + 1]) << 8) | written[i + 2];
        if (i + 9 + len > written.len) break;
        if (written[i + 3] == 0) { // DATA
            frames += 1;
            if (len > biggest) biggest = len;
            if (written[i + 4] & 0x1 != 0) end_stream_frame = frames;
            try out.appendSlice(gpa, written[i + 9 ..][0..len]);
        }
        i += 9 + len;
    }
    return .{ .frames = frames, .biggest = biggest, .end_stream_frame = end_stream_frame };
}

test "graff's request body reaches an HTTP/2 peer in flow-controlled chunks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // A realistic model request body: far past the 16384 frame cap and past the
    // 65535 initial windows, so it must both chunk and wait for credit.
    const body = try gpa.alloc(u8, 70000);
    defer gpa.free(body);
    @memset(body, '{');

    // Peer: SETTINGS, credit for both windows, then an SSE response split
    // across two DATA frames.
    var srv: std.Io.Writer.Allocating = .init(gpa);
    defer srv.deinit();
    try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
    var wu: [4]u8 = undefined;
    std.mem.writeInt(u32, &wu, 200_000, .big);
    try http_zig.frame.write(&srv.writer, .{ .typ = .window_update, .flags = 0, .stream_id = 0, .payload = &wu });
    try http_zig.frame.write(&srv.writer, .{ .typ = .window_update, .flags = 0, .stream_id = 1, .payload = &wu });
    const hdr = [_]u8{
        0x88, // :status 200
        0x40,
        0x0c,
        'c',
        'o',
        'n',
        't',
        'e',
        'n',
        't',
        '-',
        't',
        'y',
        'p',
        'e',
        0x11,
        't',
        'e',
        'x',
        't',
        '/',
        'e',
        'v',
        'e',
        'n',
        't',
        '-',
        's',
        't',
        'r',
        'e',
        'a',
        'm',
    };
    try http_zig.frame.write(&srv.writer, .{ .typ = .headers, .flags = 0x4, .stream_id = 1, .payload = &hdr });
    const cut = sse_body.len / 2;
    try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0, .stream_id = 1, .payload = sse_body[0..cut] });
    try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0x1, .stream_id = 1, .payload = sse_body[cut..] });
    const peer_bytes = try gpa.dupe(u8, srv.written());
    defer gpa.free(peer_bytes);

    var reader: std.Io.Reader = .fixed(peer_bytes);
    var client: std.Io.Writer.Allocating = .init(gpa);
    defer client.deinit();
    var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
    defer conn.deinit();

    // graff's real request: its real extras, its real body.
    const p = ict.provider("https://api.x.ai/v1/responses");
    var hbuf: [12]std.http.Header = undefined;
    const std_hdrs = http_headers.providerHeadersWithConv(io, p, "", &hbuf, null);
    var out_hdrs: [20]http_zig.Header = undefined;
    var store: [16][64]u8 = undefined;
    const extras = h2Extras(std_hdrs, &out_hdrs, &store);

    var lines = try conn.startLines(.{
        .method = "POST",
        .scheme = "https",
        .authority = "api.x.ai",
        .path = "/v1/responses",
        .extra = extras,
        .body = body,
    });
    defer lines.deinit();

    try std.testing.expectEqual(@as(u16, 200), try lines.waitStatus());
    try std.testing.expectEqualStrings("text/event-stream", lines.header("content-type") orelse "");

    // The loop postStream runs: readLine until END_STREAM.
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    while (try lines.readLine(&line)) {
        try got.appendSlice(gpa, line.items);
        try got.append(gpa, '\n');
    }
    try std.testing.expect(lines.ended);
    try std.testing.expectEqualStrings(sse_body, got.items);

    // The request framing: chunked, never over the frame cap, END_STREAM last.
    var sent: std.ArrayList(u8) = .empty;
    defer sent.deinit(gpa);
    const scan = try scanData(gpa, client.written(), &sent);
    try std.testing.expectEqual(@as(usize, 5), scan.frames); // 4x16383/16384 + tail
    try std.testing.expect(scan.biggest <= 16384);
    try std.testing.expectEqual(scan.frames, scan.end_stream_frame);
    try std.testing.expectEqual(@as(usize, 70000), sent.items.len);
    try std.testing.expectEqualStrings(body, sent.items);
}

test "an SSE line split across HTTP/2 DATA frames is reassembled" {
    const gpa = std.testing.allocator;
    var srv: std.Io.Writer.Allocating = .init(gpa);
    defer srv.deinit();
    try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
    const hdr = [_]u8{0x88};
    try http_zig.frame.write(&srv.writer, .{ .typ = .headers, .flags = 0x4, .stream_id = 1, .payload = &hdr });
    // "data: AB\n\n" torn mid-line across two DATA frames.
    try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0, .stream_id = 1, .payload = "data: A" });
    try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0x1, .stream_id = 1, .payload = "B\n\n" });
    const peer_bytes = try gpa.dupe(u8, srv.written());
    defer gpa.free(peer_bytes);

    var reader: std.Io.Reader = .fixed(peer_bytes);
    var client: std.Io.Writer.Allocating = .init(gpa);
    defer client.deinit();
    var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
    defer conn.deinit();

    var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "api.x.ai", .path = "/v1/responses", .body = "{}" });
    defer lines.deinit();
    try std.testing.expectEqual(@as(u16, 200), try lines.waitStatus());

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try std.testing.expect(try lines.readLine(&line));
    try std.testing.expectEqualStrings("data: AB", line.items);
    // The blank line that terminates the SSE event is a line of its own.
    try std.testing.expect(try lines.readLine(&line));
    try std.testing.expectEqualStrings("", line.items);
    try std.testing.expect(!try lines.readLine(&line));
}

test "FrameTap over real http_zig.Conn classifies HTTP_1_1_REQUIRED, REFUSED_STREAM, and PROTOCOL_ERROR" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const h2_reset = @import("http2_reset.zig");
    const stream_h2 = @import("agent_stream_h2.zig");
    const h2_pool = @import("http2_pool.zig");
    const h2_buf = @import("http2_buffered.zig");
    defer h2_pool.shutdown(io);

    // 1) RST_STREAM(HTTP_1_1_REQUIRED / 0xd) -> error.Http11Required -> H1 fallback + noteH1.
    {
        var srv: Io.Writer.Allocating = .init(gpa);
        defer srv.deinit();
        try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        var rst: [4]u8 = undefined;
        std.mem.writeInt(u32, &rst, h2_reset.err_http_1_1_required, .big);
        try http_zig.frame.write(&srv.writer, .{ .typ = .rst_stream, .flags = 0, .stream_id = 1, .payload = &rst });

        var reader: Io.Reader = .fixed(srv.written());
        var client: Io.Writer.Allocating = .init(gpa);
        defer client.deinit();
        var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
        defer conn.deinit();

        var tap: h2_reset.FrameTap = .{};
        tap.attach(&conn, false);
        defer tap.detach(&conn, true);

        var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "h1only.example", .path = "/v1/responses", .body = "{}" });
        defer lines.deinit();
        const raw_err = lines.waitStatus() catch |e| e;
        try std.testing.expectError(error.RstStream, raw_err);
        const refined = tap.refineError(error.RstStream);
        try std.testing.expectEqual(error.Http11Required, refined);
        try std.testing.expect(stream_h2.mayResendOnH1(.wait, refined));
        try std.testing.expect(!stream_h2.mayRedialFreshH2(true, refined));
        h2_pool.noteH1(io, "h1only.example", 443);
        try std.testing.expect(h2_pool.knownH1(io, "h1only.example", 443));
    }

    // 2) GOAWAY(last_stream_id=0, HTTP_1_1_REQUIRED / 0xd) -> error.Http11Required.
    {
        var srv: Io.Writer.Allocating = .init(gpa);
        defer srv.deinit();
        try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        var goaway: [8]u8 = undefined;
        std.mem.writeInt(u32, goaway[0..4], 0, .big);
        std.mem.writeInt(u32, goaway[4..8], h2_reset.err_http_1_1_required, .big);
        try http_zig.frame.write(&srv.writer, .{ .typ = .goaway, .flags = 0, .stream_id = 0, .payload = &goaway });

        var reader: Io.Reader = .fixed(srv.written());
        var client: Io.Writer.Allocating = .init(gpa);
        defer client.deinit();
        var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
        defer conn.deinit();

        var tap: h2_reset.FrameTap = .{};
        tap.attach(&conn, false);
        defer tap.detach(&conn, true);

        var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "goaway.example", .path = "/v1/responses", .body = "{}" });
        defer lines.deinit();
        try std.testing.expectError(error.GoAway, lines.waitStatus());
        try std.testing.expectEqual(error.Http11Required, tap.refineError(error.GoAway));
    }

    // 3) RST_STREAM(REFUSED_STREAM / 0x7) -> error.StreamRefused (reused redials fresh H2; fresh falls back to H1).
    {
        var srv: Io.Writer.Allocating = .init(gpa);
        defer srv.deinit();
        try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        var rst: [4]u8 = undefined;
        std.mem.writeInt(u32, &rst, h2_reset.err_refused_stream, .big);
        try http_zig.frame.write(&srv.writer, .{ .typ = .rst_stream, .flags = 0, .stream_id = 1, .payload = &rst });

        var reader: Io.Reader = .fixed(srv.written());
        var client: Io.Writer.Allocating = .init(gpa);
        defer client.deinit();
        var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
        defer conn.deinit();

        var tap: h2_reset.FrameTap = .{};
        tap.attach(&conn, true);
        defer tap.detach(&conn, true);

        var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "pool.example", .path = "/v1/responses", .body = "{}" });
        defer lines.deinit();
        try std.testing.expectError(error.StreamRefused, lines.waitStatus());
        const refined = tap.refineError(error.StreamRefused);
        try std.testing.expectEqual(error.StreamRefused, refined);
        try std.testing.expect(stream_h2.mayRedialFreshH2(true, refined));
        try std.testing.expect(stream_h2.mayResendOnH1(.wait, refined));
    }

    // 4) RST_STREAM(PROTOCOL_ERROR / 0x1) during headers_wait and response_body preserves non-replay + sanitized stage.
    {
        var srv: Io.Writer.Allocating = .init(gpa);
        defer srv.deinit();
        try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        var rst: [4]u8 = undefined;
        std.mem.writeInt(u32, &rst, h2_reset.err_protocol_error, .big);
        try http_zig.frame.write(&srv.writer, .{ .typ = .rst_stream, .flags = 0, .stream_id = 1, .payload = &rst });

        var reader: Io.Reader = .fixed(srv.written());
        var client: Io.Writer.Allocating = .init(gpa);
        defer client.deinit();
        var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
        defer conn.deinit();

        var tap: h2_reset.FrameTap = .{};
        tap.attach(&conn, false);
        defer tap.detach(&conn, true);

        var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "kimi.example", .path = "/v1/messages", .body = "{}" });
        defer lines.deinit();
        try std.testing.expectError(error.RstStream, lines.waitStatus());
        const refined = tap.refineError(error.RstStream);
        try std.testing.expectEqual(error.RstStream, refined);
        try std.testing.expect(!stream_h2.mayResendOnH1(.wait, refined));
        try std.testing.expect(!stream_h2.mayRedialFreshH2(false, refined));
        try std.testing.expect(stream_h2.mayRedialFreshH2(true, refined));

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const wait_msg = tap.diag(.wait).giveUpApiError(arena_state.allocator(), "network error", refined, "", 6).?;
        try std.testing.expectEqualStrings(
            "network error: RstStream (remote h2 reset: PROTOCOL_ERROR/0x1 during headers_wait on fresh connection; gave up after 6 attempts)",
            wait_msg,
        );
    }

    // 5) Mid-body RST_STREAM(INTERNAL_ERROR / 0x2) tags response_body stage; bufferedRedialFreshH2 guards POST replay.
    {
        var srv: Io.Writer.Allocating = .init(gpa);
        defer srv.deinit();
        try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        const hdr = [_]u8{0x88};
        try http_zig.frame.write(&srv.writer, .{ .typ = .headers, .flags = 0x4, .stream_id = 1, .payload = &hdr });
        try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0, .stream_id = 1, .payload = "data: partial\n" });
        var rst: [4]u8 = undefined;
        std.mem.writeInt(u32, &rst, h2_reset.err_internal_error, .big);
        try http_zig.frame.write(&srv.writer, .{ .typ = .rst_stream, .flags = 0, .stream_id = 1, .payload = &rst });

        var reader: Io.Reader = .fixed(srv.written());
        var client: Io.Writer.Allocating = .init(gpa);
        defer client.deinit();
        var conn = http_zig.Conn.init(gpa, &reader, &client.writer);
        defer conn.deinit();

        var tap: h2_reset.FrameTap = .{};
        tap.attach(&conn, true);
        defer tap.detach(&conn, true);

        var lines = try conn.startLines(.{ .method = "POST", .scheme = "https", .authority = "kimi.example", .path = "/v1/messages", .body = "{}" });
        defer lines.deinit();
        try std.testing.expectEqual(@as(u16, 200), try lines.waitStatus());
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        try std.testing.expect(try lines.readLine(&line));
        try std.testing.expectError(error.RstStream, lines.readLine(&line));

        var lbl_buf: [192]u8 = undefined;
        try std.testing.expectEqualStrings(
            "RstStream (remote h2 reset: INTERNAL_ERROR/0x2 during response_body on reused connection)",
            tap.diag(.body).errorLabel(error.RstStream, &lbl_buf),
        );
    }

    try std.testing.expect(h2_buf.bufferedRedialFreshH2(true, true, error.RstStream));
    try std.testing.expect(!h2_buf.bufferedRedialFreshH2(true, false, error.RstStream));
    try std.testing.expect(h2_buf.bufferedRedialFreshH2(true, false, error.StreamRefused));
    try std.testing.expect(h2_buf.bufferedRedialFreshH2(true, false, error.GoAway));
    try std.testing.expect(!h2_buf.bufferedRedialFreshH2(false, true, error.RstStream));
}

test "#1730: loopback HTTP2 upload reset changes only the next admitted request attempt" {
    const ca = std.c.getenv("GRAFF_UPLOAD_TEST_CA") orelse return error.SkipZigTest;
    const port = try std.fmt.parseInt(u16, std.mem.span(std.c.getenv("GRAFF_UPLOAD_TEST_PORT") orelse return error.SkipZigTest), 10);
    const main = @import("main.zig");
    const plan = @import("http.zig").RetryPlan;
    const old_h2 = main.g_http2;
    const old_strict = plan.no_model_resends;
    defer main.g_http2 = old_h2;
    defer plan.no_model_resends = old_strict;
    main.g_http2 = true;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    defer @import("http2_pool.zig").shutdown(io);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const now = Io.Clock.real.now(io);
    try client.ca_bundle.rescan(gpa, io, now);
    try client.ca_bundle.addCertsFromFilePathAbsolute(gpa, io, now, std.mem.span(ca));
    client.now = now;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const repl = @import("repl_turn.zig");
    var ctx = repl.testCtx(&client);
    ctx.provider = ict.provider(try std.fmt.allocPrint(a, "https://localhost:{d}/reset-upload", .{port}));
    var output: Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    var approvals: @import("approvals.zig").Approvals = .{ .yolo = true };
    var root = try repl.turnAgent(&ctx, gpa, a, .{}, &output.writer, &approvals);
    defer root.tools_used.deinit(gpa);
    defer @import("agent_render.zig").deinitMarkdown(&root);
    const large = try a.alloc(u8, 1024 * 1024);
    @memset(large, 'x');
    try root.messages.append(try @import("messages.zig").textMessage(a, "user", large));
    var budget: @import("run_budget.zig").RunBudget = .{ .max_model_attempts = 2 };
    root.run_budget = &budget;
    plan.no_model_resends = false;
    _ = try root.request(null);
    try std.testing.expectEqual(@as(u64, 2), budget.model_attempts.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "OK") != null);
    // A new request probes H2 again. Neither limit permits a hidden H1 POST.
    budget.max_model_attempts = 3;
    try std.testing.expectError(error.RunBudgetExhausted, root.request(null));
    budget.max_model_attempts = 5;
    plan.no_model_resends = true;
    try std.testing.expectError(error.ApiError, root.request(null));
    try std.testing.expectEqual(@as(u64, 4), budget.model_attempts.load(.acquire));
}

test "#1903: captureErrorBody reads bounded chunks without crossing connection and request allocators" {
    const main_mod = @import("main.zig");
    const stream_h2 = @import("agent_stream_h2.zig");
    const saved_len = main_mod.g_5xx_body_len;
    defer main_mod.g_5xx_body_len = saved_len;

    // Distinct allocators: the H2 connection owns `conn_dbg` while the caller
    // uses `req_dbg` (mirroring a pooled connection vs a per-request allocator).
    var conn_dbg: std.heap.DebugAllocator(.{}) = .init;
    var req_dbg: std.heap.DebugAllocator(.{}) = .init;
    {
        const conn_gpa = conn_dbg.allocator();
        const req_gpa = req_dbg.allocator();

        var srv: Io.Writer.Allocating = .init(req_gpa);
        defer srv.deinit();
        try http_zig.frame.write(&srv.writer, .{ .typ = .settings, .flags = 0, .stream_id = 0, .payload = &.{} });
        // :status 500 (static index 14 => 0x8e)
        const hdr = [_]u8{0x8e};
        try http_zig.frame.write(&srv.writer, .{ .typ = .headers, .flags = 0x4, .stream_id = 1, .payload = &hdr });
        // Multi-line error body exceeding g_5xx_body_buf.len across two DATA frames.
        const part1 = "{\"error\":\"upstream overload\"\n";
        const part2 = ",\"detail\":\"" ++ @as([700]u8, @splat('x')) ++ "\"}\n";
        try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0, .stream_id = 1, .payload = part1 });
        try http_zig.frame.write(&srv.writer, .{ .typ = .data, .flags = 0x1, .stream_id = 1, .payload = part2 });

        var reader: Io.Reader = .fixed(srv.written());
        var client_out: Io.Writer.Allocating = .init(conn_gpa);
        defer client_out.deinit();
        var conn = http_zig.Conn.init(conn_gpa, &reader, &client_out.writer);
        defer conn.deinit();

        var lines = try conn.startLines(.{
            .method = "POST",
            .scheme = "https",
            .authority = "api.example",
            .path = "/v1/responses",
            .body = "{}",
        });
        defer lines.deinit();
        try std.testing.expectEqual(@as(u16, 500), try lines.waitStatus());

        stream_h2.captureErrorBody(&lines);
        const got = main_mod.g_5xx_body_buf[0..main_mod.g_5xx_body_len];
        try std.testing.expectEqual(main_mod.g_5xx_body_buf.len, got.len);
        try std.testing.expect(std.mem.startsWith(u8, got, "{\"error\":\"upstream overload\",\"detail\":\"xxx"));
        try std.testing.expect(std.mem.indexOfScalar(u8, got, '\n') == null);
    }
    try std.testing.expectEqual(std.heap.Check.ok, conn_dbg.deinit());
    try std.testing.expectEqual(std.heap.Check.ok, req_dbg.deinit());
}
