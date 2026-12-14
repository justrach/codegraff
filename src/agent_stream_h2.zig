//! HTTPS SSE over http-zig. Returns null to keep the std.http/1.1 path, but
//! only while the request provably never reached the server: the dial failed,
//! the server did not pick h2 via ALPN, or it answered GOAWAY /
//! REFUSED_STREAM for our stream (RFC 9113 §8.7). Once the request is on the
//! wire any other failure is an error for request()'s retry loop -- falling
//! back would silently resend an ambiguously delivered request.

const std = @import("std");
const Io = std.Io;
const Agent = @import("agent.zig").Agent;
const main_mod = @import("main.zig");
const http = @import("http.zig");
const http_headers = @import("http_headers.zig");
const http_stall = @import("http_stall.zig");
const http2_pool = @import("http2_pool.zig");
const http2_reset = @import("http2_reset.zig");
const engine_sink = @import("engine_sink.zig");
const http_zig = @import("http_zig");
const WatchdogFired = http.WatchdogFired;
const watchdogError = http.watchdogError;
const http_send = @import("http_send.zig");
const stream_progress = @import("stream_read_progress.zig");

const ssePayload = Agent.ssePayload;
const escPressed = Agent.escPressed;
const openaiComplete = @import("agent_stream.zig").openaiComplete;
const isStreamEnd = @import("agent_stream.zig").isStreamEnd;

/// After the provider's terminal event, how long to wait for a trailing
/// END_STREAM (servers often send it as its own empty DATA frame) before
/// giving up on reusing the connection.
const trailing_end_ms: u64 = 500;

/// `poll_stdin`: the root REPL has stdin in raw non-blocking mode (set up by
/// agent_stream.postStream before either transport runs), so Esc and steering
/// keystrokes are polled here exactly as on the HTTP/1.1 path.
pub fn postStream(self: *Agent, body: []const u8, poll_stdin: bool) !?[]u8 {
    if (!http2_pool.want(self.provider.url)) return null;
    const origin = http2_pool.parseOrigin(self.provider.url) catch return null;
    if (http2_pool.knownH1(self.io, origin.host, origin.port)) return null;
    const gpa = self.gpa;
    const provider = self.provider;
    const bearer = switch (provider.auth) {
        .x_api_key, .goog_api_key => "",
        .bearer => try std.fmt.allocPrint(gpa, "Bearer {s}", .{provider.api_key}),
    };
    defer if (bearer.len > 0) gpa.free(bearer);
    var headers_buf: [12]std.http.Header = undefined;
    var conv_buf: [96]u8 = undefined;
    const conv = http_headers.requestCacheKey(self.io, self.label, self, provider, &conv_buf);
    const extra = http_headers.providerHeadersWithConv(self.io, provider, bearer, &headers_buf, conv);

    var name_store: [16][64]u8 = undefined;
    var extras: [20]http_zig.Header = undefined;
    var n: usize = 0;
    extras[n] = .{ .name = "content-type", .value = "application/json" };
    n += 1;
    // The same User-Agent choice as the HTTP/1.1 path (kimi's identity, the
    // gateway's graff/<version>); the rest keep http_zig's default.
    switch (http_headers.userAgent(provider)) {
        .override => |ua| {
            extras[n] = .{ .name = "user-agent", .value = ua };
            n += 1;
        },
        else => {},
    }
    for (extra, 0..) |h, i| {
        if (i >= name_store.len or n >= extras.len) break;
        extras[n] = .{ .name = std.ascii.lowerString(&name_store[i], h.name), .value = h.value };
        n += 1;
    }

    var head: Head = .{
        .timing = self.worker_timing,
        .gpa = gpa,
        .io = self.io,
        .origin = origin,
        .openai = std.mem.startsWith(u8, provider.id, "openai"),
        .req = .{
            .method = "POST",
            .scheme = "https",
            .authority = origin.host,
            .path = origin.path,
            .extra = extras[0..n],
            .body = body,
        },
    };
    var keep = false;
    defer head.deinit(keep);

    // Dial, send and time-to-first-HEADERS race the staged watchdog, as on
    // HTTP/1.1 (#54, #1785): a half-open socket or a server that accepts the
    // stream and goes silent must not hang the turn. http-zig reports no DATA
    // progress, so the upload gets only its size-scaled total.
    switch (raceHead(self, &head, poll_stdin, http_send.Budget.forRequest(body.len, provider.url, provider.model).blind(), @import("agent_interrupt.zig").childHandle(self)) catch |err| {
        if (head.phase != .dial) self.h2_reset = head.tap.diag(if (head.phase == .send) .send else .wait);
        return err;
    }) {
        .ok => {},
        .fallback => return null,
    }
    if (@import("agent_interrupt.zig").foregroundInterrupted(self)) return error.Interrupted;
    if (provider.kind == .responses and @import("responses_error_metadata.zig").captureHttpStatus(head.status, provider.id)) {
        self.responses_error.captureHttp(provider.id, head.status, head.lines.?.header("x-request-id"));
    }
    if (@import("agent_request_quota.zig").httpError(head.status)) |err| return err;
    self.retry_after_ms = head.retry_after_ms;
    if (head.status == 429) return error.RateLimited;
    if (head.status >= 500) return error.ServerError;
    if (head.status == 404 and head.openai) return error.OpenAiFlaky404;
    // Esc pressed while connecting / waiting for headers? Stop before the body.
    if ((poll_stdin and escPressed(true)) or @import("agent_interrupt.zig").foregroundInterrupted(self)) return error.Interrupted;
    const lines = &head.lines.?;
    var reader: stream_progress.H2Lines = .{ .source = lines };

    // Any other status streams its body like the HTTP/1.1 path does: a 4xx
    // error envelope is what request()'s parser classifies.
    const sink = engine_sink.forAgent(self);
    var full: Io.Writer.Allocating = .init(gpa);
    errdefer full.deinit();
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    var loop_guard: @import("agent_model_loop.zig").Stream = .{};
    var got_body = false;
    var saw_done = false;
    var prose_open = false;
    var phase: @import("agent_ws_signal.zig").Phase = .{}; // ADR 0241/0248, same as HTTP/1.1
    const policy = http_stall.streamPolicy(provider.model, provider.url, http.stream_stall_ms);

    while (true) {
        // Buffered generation is over once finish_reason arrives; usage trailers keep the normal deadline.
        const stall_budget = if (saw_done) http_stall.interFrameBudgetMs(http.stream_stall_ms, got_body, prose_open, self.stall.widen) else policy.interFrameBudgetMs(got_body, prose_open, self.stall.widen);
        const got = raceLineOwned(self.io, &reader, &line, gpa, poll_stdin, stall_budget, @import("agent_interrupt.zig").childHandle(self), self.compact_steer_room) orelse {
            // #56 Fix-B: no spare concurrency for the read. Fail safe.
            if (saw_done) break;
            self.stall.tripped_ms = stall_budget;
            sink.emit(self.io, .{ .transport_aborted = .{ .reason = .stalled, .turn_ending = false } });
            return error.StreamStalled;
        };
        switch (got) {
            .line => |r| {
                const more = r catch |e| {
                    if (e == error.Canceled or e == error.StreamTooLong or e == error.StreamEventDeadline) return e;
                    if (saw_done) break;
                    self.h2_reset = head.tap.diag(.body);
                    if (got_body) {
                        if (self.tracer) |tr| {
                            var buf: [192]u8 = undefined;
                            tr.note("h2_body_reset", self.h2_reset.errorLabel(e, &buf));
                        }
                        sink.emit(self.io, .{ .stream_aborted = .dropped });
                        return error.StreamDropped;
                    }
                    return e;
                };
                if (!more) {
                    keep = lines.ended;
                    break;
                }
            },
            .stall => |w| {
                if (w == .steered) return error.Steered;
                if (w == .deadline and saw_done) break;
                if (w == .deadline) self.stall.tripped_ms = stall_budget;
                if (w == .deadline) sink.emit(self.io, .{ .transport_aborted = .{ .reason = .stalled, .turn_ending = false } }) else sink.emit(self.io, .{ .stream_aborted = .interrupted });
                return watchdogError(w, error.StreamStalled);
            },
        }
        if (ssePayload(line.items)) |payload|
            try loop_guard.event(self, payload, true);
        try full.writer.writeAll(line.items);
        try full.writer.writeByte('\n');
        got_body = true;
        const prose_len = self.partial_text.items.len;
        self.printDelta(line.items);
        phase.feed(gpa, line.items);
        if (self.partial_text.items.len > prose_len) prose_open = !phase.commentary else if (@import("agent_ws_signal.zig").closesItem(gpa, line.items)) prose_open = false;
        if (main_mod.g_thinking_fold_request.swap(false, .acq_rel)) {
            sink.emit(self.io, .thinking_fold_toggle);
        }
        if (self.provider.kind == .openai and openaiComplete(line.items)) saw_done = true;
        if (isStreamEnd(self.scratchAlloc(), self.provider.kind, line.items)) {
            saw_done = true;
            keep = settleAfterEnd(self.io, &reader, gpa, @import("agent_interrupt.zig").childHandle(self));
            break;
        }
        if ((poll_stdin and escPressed(true)) or (self.sub and @import("agent_interrupt.zig").foregroundInterrupted(self))) {
            sink.emit(self.io, .{ .stream_aborted = .interrupted });
            return error.Interrupted;
        }
        if (@import("steer_now.zig").compactPending(self.compact_steer_room)) return error.Steered;
        if (@import("steer_now.zig").pending(self)) { // a follow-up supersedes this reply
            sink.emit(self.io, .{ .stream_aborted = .steered });
            return error.Steered;
        }
    }
    // A connection the peer is draining (GOAWAY) takes no new streams.
    keep = keep and head.lease.?.session.reusable();
    sink.emit(self.io, .{ .stream_complete = .{ .streamed_text = self.streamed_text } });
    return try full.toOwnedSlice();
}

/// Where the head task got to. Only failures before the request is complete
/// on the wire (or that the server proves it never processed) may fall back.
const Phase = enum { dial, send, wait };

/// State the head task fills and postStream owns. Select.cancelDiscard waits
/// for the task, so deinit always sees a settled lease/lines pair, whether the
/// task succeeded, failed or was cancelled by the watchdog.
const Head = struct {
    timing: ?*@import("worker_transport_timing.zig").Timing = null,
    gpa: std.mem.Allocator,
    io: Io,
    origin: http2_pool.Origin,
    openai: bool,
    req: http_zig.Request,
    phase: Phase = .dial,
    lease: ?http2_pool.Lease = null,
    lines: ?http_zig.LineStream = null,
    tap: http2_reset.FrameTap = .{},
    status: u16 = 0,
    retry_after_ms: u64 = 0, // a throttled head's Retry-After, handed to the agent once the race ends

    fn deinit(self: *Head, keep: bool) void {
        if (self.lines) |*l| l.deinit();
        self.lines = null;
        if (self.lease) |l| {
            self.tap.detach(&l.session.conn, l.session.h2_live);
            l.release(keep);
            self.lease = null;
        }
    }
};

const HeadResult = enum { ok, fallback };

const HeadDone = union(enum) { done: anyerror!void, stall: WatchdogFired };
const Attempts = @import("agent_request_budget.zig").Attempts;
const ChildHandle = @import("agent_interrupt.zig").ChildHandle;

fn raceHead(agent: *Agent, head: *Head, poll_stdin: bool, budget: http_send.Budget, child: ?ChildHandle) !HeadResult {
    var watch: http_send.Watch = .init(agent.io, budget);
    watch.child = child;
    watch.compact_steer_room = agent.compact_steer_room;
    var attempts: Attempts = .{ .sent = 1 }; // the caller admitted the first send
    var fresh_only = false;
    while (true) {
        switch (try raceOneHead(agent.io, head, &watch, poll_stdin, fresh_only, child)) {
            .stall => |w| return watchdogError(w, error.HungRequest),
            .done => |r| r catch |err| {
                if (err == error.Canceled) return err;
                if (err == error.Http11Required or (head.lease != null and head.lease.?.session.h1_only))
                    http2_pool.noteH1(agent.io, head.origin.host, head.origin.port);
                const reused = if (head.lease) |l| l.reused else false;
                switch (try replacement(agent, &attempts, head.phase, reused, err)) {
                    .h1 => return .fallback,
                    .fresh_h2 => {
                        head.deinit(false);
                        fresh_only = true;
                        continue;
                    },
                }
            },
        }
        return .ok;
    }
}

const Replacement = enum { fresh_h2, h1 };

fn replacement(agent: *Agent, attempts: *Attempts, phase: Phase, reused: bool, err: anyerror) !Replacement {
    // Switching protocols before any POST (including on a fresh dial after
    // a reset) uses the already-reserved attempt. A peer refusing the POST
    // is safe to replay, but the replay is still another provider request.
    const next: Replacement = if (mayRedialFreshH2(reused, err)) .fresh_h2 else if (mayResendOnH1(phase, err)) .h1 else return err;
    if (phase != .dial and err != error.H1NoStream) {
        attempts.failed(err);
        try attempts.admit(agent);
    }
    return next;
}

fn raceOneHead(io: Io, head: *Head, watch: *http_send.Watch, poll_stdin: bool, fresh_only: bool, child: ?ChildHandle) !HeadDone {
    var hd_buf: [2]HeadDone = undefined;
    var hsel: Io.Select(HeadDone) = .init(io, &hd_buf);
    // #56 Fix-B: no slot for the task means no watchdog either. Nothing has
    // been sent, so fail retryable instead of blocking the turn.
    hsel.concurrent(.done, headTask, .{ head, watch, fresh_only }) catch return error.HungRequest;
    hsel.concurrent(.stall, http_send.Watch.watch, .{ watch, poll_stdin }) catch {
        if (child != null) {
            hsel.cancelDiscard();
            return error.HungRequest;
        }
    };
    const first = hsel.await() catch |e| {
        hsel.cancelDiscard();
        return e;
    };
    hsel.cancelDiscard();
    return first;
}

/// Falling back to HTTP/1.1 re-sends the POST, so it is allowed only when
/// the server cannot have acted on it: dial failed, ALPN selected H1, or the
/// peer said so -- GOAWAY above our stream id, REFUSED_STREAM, or
/// HTTP_1_1_REQUIRED (RFC 9113 §7, §8.7). A send-phase error can occur after
/// the complete POST reached the peer.
pub fn mayResendOnH1(phase: Phase, err: anyerror) bool {
    if (err == error.Canceled) return false;
    if (phase == .dial or err == error.H1NoStream) return true;
    if (http.RetryPlan.no_model_resends) return false;
    if (err == error.Http11Required) return true;
    return err == error.GoAway or err == error.StreamRefused;
}

/// A pooled idle keepalive session that resets or drains before sending any
/// response headers is evicted and redialed once on a fresh H2 connection so
/// stale keepalives do not burn user-visible retry attempts or force H1.
pub fn mayRedialFreshH2(reused: bool, err: anyerror) bool {
    if (!reused or http.RetryPlan.no_model_resends) return false;
    return err == error.StreamRefused or err == error.GoAway or err == error.RstStream;
}

test "HTTP/1.1 fallback only when the request provably never reached the server" {
    try std.testing.expect(mayResendOnH1(.dial, error.ConnectionRefused));
    try std.testing.expect(mayResendOnH1(.dial, error.H1NoStream));
    try std.testing.expect(mayResendOnH1(.send, error.H1NoStream));
    try std.testing.expect(mayResendOnH1(.send, error.Http11Required));
    try std.testing.expect(mayResendOnH1(.send, error.GoAway));
    try std.testing.expect(mayResendOnH1(.send, error.StreamRefused));
    try std.testing.expect(!mayResendOnH1(.send, error.WriteFailed));
    try std.testing.expect(!mayResendOnH1(.send, error.EndOfStream));
    try std.testing.expect(!mayResendOnH1(.send, error.InvalidGoAway));
    try std.testing.expect(mayResendOnH1(.wait, error.Http11Required));
    try std.testing.expect(mayResendOnH1(.wait, error.GoAway));
    try std.testing.expect(mayResendOnH1(.wait, error.StreamRefused));
    // Sent and possibly generating: retry via request(), never a silent re-POST.
    try std.testing.expect(!mayResendOnH1(.wait, error.EndOfStream));
    try std.testing.expect(!mayResendOnH1(.wait, error.RstStream));
    try std.testing.expect(!mayResendOnH1(.wait, error.ReadFailed));
    // Reused pooled keepalives redial fresh H2 once on pre-header reset; fresh ones do not.
    try std.testing.expect(mayRedialFreshH2(true, error.RstStream));
    try std.testing.expect(mayRedialFreshH2(true, error.StreamRefused));
    try std.testing.expect(mayRedialFreshH2(true, error.GoAway));
    try std.testing.expect(!mayRedialFreshH2(true, error.Http11Required));
    try std.testing.expect(!mayRedialFreshH2(true, error.EndOfStream));
    try std.testing.expect(!mayRedialFreshH2(false, error.RstStream));
    // A cancel is never turned into a replacement request.
    try std.testing.expect(!mayResendOnH1(.dial, error.Canceled));
    try std.testing.expect(!mayResendOnH1(.send, error.Canceled));
}

test "#1932: strict HTTP/2 mode permits negotiation but stops all post-send fallback" {
    const prior = http.RetryPlan.no_model_resends;
    defer http.RetryPlan.no_model_resends = prior;
    for ([_]bool{ false, true }) |strict| {
        http.RetryPlan.no_model_resends = strict;
        try std.testing.expect(mayResendOnH1(.dial, error.H1NoStream));
        try std.testing.expect(mayResendOnH1(.send, error.H1NoStream));
        try std.testing.expectEqual(!strict, mayResendOnH1(.send, error.StreamRefused));
        try std.testing.expectEqual(!strict, mayResendOnH1(.wait, error.Http11Required));
        try std.testing.expectEqual(!strict, mayRedialFreshH2(true, error.RstStream));
        try std.testing.expect(!mayResendOnH1(.wait, error.EndOfStream));
    }
}

test "#1932: every post-send H2 replacement draws a model attempt, negotiation shares it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var budget: @import("run_budget.zig").RunBudget = .{ .max_model_attempts = 1 };
    var agent: Agent = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .io = io,
        .client = &client,
        .provider = @import("http_client_integration_tests.zig").provider("https://example.invalid"),
        .messages = std.json.Array.init(arena.allocator()),
        .sub = true,
        .label = "test",
        .out = null,
        .run_budget = &budget,
    };
    var attempts: Attempts = .{};
    try attempts.admit(&agent); // outer request loop
    try std.testing.expectEqual(Replacement.h1, try replacement(&agent, &attempts, .send, false, error.H1NoStream));
    try std.testing.expectError(error.RunBudgetExhausted, replacement(&agent, &attempts, .wait, true, error.RstStream));
    try std.testing.expectError(error.RunBudgetExhausted, replacement(&agent, &attempts, .wait, false, error.Http11Required));
    try std.testing.expectEqual(@as(u64, 1), budget.model_attempts.load(.acquire));

    budget.max_model_attempts = 2;
    try std.testing.expectEqual(Replacement.fresh_h2, try replacement(&agent, &attempts, .send, true, error.StreamRefused));
    // Fresh dial did not offer H2: H1 may use the second admission. If H2
    // instead sent and was refused, an H1 follow-up needs a third admission.
    try std.testing.expectEqual(Replacement.h1, try replacement(&agent, &attempts, .dial, false, error.H1NoStream));
    try std.testing.expectError(error.RunBudgetExhausted, replacement(&agent, &attempts, .wait, false, error.GoAway));
    try std.testing.expectEqual(@as(usize, 2), agent.last_api_error_detail.?.attempts);
    try std.testing.expect(std.mem.indexOf(u8, agent.last_api_error.?, "GoAway") != null);
    try std.testing.expectEqual(@as(u64, 2), budget.model_attempts.load(.acquire));
    budget.max_model_attempts = 0; // unlimited still counts the fallback
    try std.testing.expectEqual(Replacement.h1, try replacement(&agent, &attempts, .wait, false, error.GoAway));
    try std.testing.expectEqual(@as(u64, 3), budget.model_attempts.load(.acquire));
}

fn headTask(head: *Head, watch: *http_send.Watch, fresh_only: bool) anyerror!void {
    head.phase = .dial;
    if (head.timing) |t| t.select(.http2);
    head.lease = if (fresh_only)
        try http2_pool.acquireFresh(head.gpa, head.io, head.origin.host, head.origin.port)
    else
        try http2_pool.acquire(head.gpa, head.io, head.origin.host, head.origin.port);
    const lease = head.lease.?;
    const sess = lease.session;
    if (head.timing) |t| {
        t.reused = lease.reused;
        t.mark(.ready);
    }
    if (sess.h1_only) return error.H1NoStream;
    if (sess.reusable()) head.tap.attach(&sess.conn, lease.reused);
    head.phase = .send;
    watch.enter(.upload);
    head.lines = sess.startLines(head.req) catch |err| return head.tap.refineError(err);
    if (head.tap.inner == null and sess.h2_live) head.tap.attach(&sess.conn, false);
    head.phase = .wait;
    if (head.timing) |t| t.mark(.sent);
    watch.enter(.head);
    const lines = &head.lines.?;
    head.status = lines.waitStatus() catch |err| return head.tap.refineError(err);
    if (head.timing) |t| t.mark(.headers);
    // Error bodies are read here, still under the head watchdog: request()
    // classifies quota/overflow from the snippet and honours Retry-After.
    const throttled = head.status == 429 or head.status >= 500;
    if (throttled) head.retry_after_ms = http.retryAfterMs(lines.header("retry-after"), lines.header("retry-after-ms"));
    if (throttled or (head.status == 404 and head.openai)) captureErrorBody(lines);
}

/// Same contract as http.capture5xxBodyStream: up to g_5xx_body_buf.len bytes
/// of the body, lines joined without their newlines; best effort. Reads bounded
/// raw chunks into caller-owned stack storage so allocation ownership can never
/// cross between the connection allocator and the request allocator (#1903).
pub fn captureErrorBody(lines: *http_zig.LineStream) void {
    main_mod.g_5xx_body_len = 0;
    var chunk: [256]u8 = undefined;
    while (main_mod.g_5xx_body_len < main_mod.g_5xx_body_buf.len) {
        const n = lines.readChunk(&chunk) catch break;
        if (n == 0) break;
        for (chunk[0..n]) |b| {
            if (b == '\n') continue;
            if (main_mod.g_5xx_body_len >= main_mod.g_5xx_body_buf.len) break;
            main_mod.g_5xx_body_buf[main_mod.g_5xx_body_len] = b;
            main_mod.g_5xx_body_len += 1;
        }
    }
}

pub const ReadDone = union(enum) { line: anyerror!bool, stall: WatchdogFired };

/// One readLine raced against the between-lines watchdog. Null when there is
/// no concurrency slot for the read at all.
pub fn raceLine(io: Io, reader: *stream_progress.H2Lines, line: *std.ArrayList(u8), gpa: std.mem.Allocator, poll_stdin: bool, budget_ms: u64) ?ReadDone {
    return raceLineOwned(io, reader, line, gpa, poll_stdin, budget_ms, null, 0);
}

fn raceLineOwned(io: Io, reader: *stream_progress.H2Lines, line: *std.ArrayList(u8), gpa: std.mem.Allocator, poll_stdin: bool, budget_ms: u64, child: ?ChildHandle, compact_steer_room: u64) ?ReadDone {
    var rd_buf: [2]ReadDone = undefined;
    var rsel: Io.Select(ReadDone) = .init(io, &rd_buf);
    var progress = stream_progress.Progress.init(io, .{ .idle_ms = budget_ms });
    progress.child = child;
    progress.compact_steer_room = compact_steer_room;
    rsel.concurrent(.line, stream_progress.H2Lines.readLine, .{ reader, line, gpa, &progress }) catch return null;
    rsel.concurrent(.stall, stream_progress.Progress.watch, .{ &progress, poll_stdin }) catch {
        if (child != null) {
            rsel.cancelDiscard();
            return .{ .stall = .deadline };
        }
    };
    const first = rsel.await() catch |e| {
        rsel.cancelDiscard();
        return .{ .line = e };
    };
    rsel.cancelDiscard();
    if (first == .stall and first.stall == .deadline and progress.assembly_expired)
        return .{ .line = error.StreamEventDeadline };
    return first;
}

/// The terminal event landed. Reuse the connection only if END_STREAM
/// follows promptly; a server that holds the stream open costs one dial.
fn settleAfterEnd(io: Io, reader: *stream_progress.H2Lines, gpa: std.mem.Allocator, child: ?@import("agent_interrupt.zig").ChildHandle) bool {
    var junk: std.ArrayList(u8) = .empty;
    defer junk.deinit(gpa);
    while (true) {
        const got = raceLineOwned(io, reader, &junk, gpa, false, trailing_end_ms, child, 0) orelse return false;
        switch (got) {
            .line => |r| if (!(r catch return false)) return reader.source.ended,
            .stall => return false,
        }
    }
}

test {
    _ = @import("http2_reset.zig");
}
