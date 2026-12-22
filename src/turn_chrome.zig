//! Dim chrome for long inner-loop turns and API transport retries (retry n/N).
//!
//! Production default: unlimited inner-loop model calls (`max_turn_model_calls = 0`).
//! `GRAFF_MAX_TURN_MODEL_CALLS` is the opt-in cap. Inner-loop counters stay
//! off the transcript (ADR 0021); retry notices still go through
//! `tool_pulse.emitNotice` (ADR 0020: chrome, not output; --json drops them,
//! and a plain `-p` run prints them on stderr).

const std = @import("std");
const Io = std.Io;

const Agent = @import("agent.zig").Agent;
const tool_pulse = @import("tool_pulse.zig");
const style = &@import("ansi.zig").style;

/// Per-turn inner-loop cap. 0 = unlimited (the production default).
pub var max_turn_model_calls: u64 = 0;

pub fn parseMaxTurnCalls(raw: []const u8) u64 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return 0;
    return std.fmt.parseInt(u64, trimmed, 10) catch 0;
}

/// Presentation only. The attempt is the one that failed, and the delay is
/// the actual jittered wait before the next one, not the policy's base.
pub const RetryNotice = struct {
    err: anyerror,
    attempt: usize,
    limit: usize,
    delay_ms: u64,
    server_hint: bool = false,
    h2_label: ?[]const u8 = null,
};

pub fn formatRetryNotice(buf: []u8, notice: RetryNotice) []const u8 {
    const label = switch (notice.err) {
        error.RateLimited => "rate limited (429)",
        error.ServerError => "server error (5xx)",
        error.OpenAiFlaky404 => "model not found (404)",
        // ADR 0021: mid-turn cuts are lifecycle/trace only. The transport
        // already reports a cut that actually ends the turn.
        error.StreamDropped, error.StreamStalled => return "",
        else => notice.h2_label orelse @errorName(notice.err),
    };
    const hint: []const u8 = if (@import("http.zig").dnsFailure(notice.err))
        " · DNS failed; check your connection"
    else if (notice.server_hint) " · server Retry-After" else "";
    var time: [32]u8 = undefined;
    const ms = notice.delay_ms;
    const wait = if (ms < 1000)
        std.fmt.bufPrint(&time, "{d}ms", .{ms}) catch return ""
    else
        std.fmt.bufPrint(&time, "{d}.{d:0>3}s", .{ ms / 1000, ms % 1000 }) catch return "";
    return std.fmt.bufPrint(buf, "· retry {d}/{d} · {s}{s} · in {s}", .{ notice.attempt, notice.limit, label, hint, wait }) catch return "";
}

pub fn formatTurnPulse(buf: []u8, call_n: u64, cap: u64, tools: u64) []const u8 {
    // Inner-loop counters are bookkeeping (ADR 0021). Tool rows already
    // show the work; "model call N · N tools" sat at the same weight as
    // "Wrote 1 file" and made a turn unreadable.
    _ = buf;
    _ = call_n;
    _ = cap;
    _ = tools;
    return "";
}

pub fn emitRetryNotice(io: Io, notice: RetryNotice) void {
    var buf: [160]u8 = undefined;
    const text = formatRetryNotice(&buf, notice);
    if (text.len == 0) return;
    // A plain `-p` run has no chrome channel, and its stdout is the answer.
    // Say it on stderr: a long Retry-After must not look like a hang.
    if (retryGoesToStderr()) return @import("tick_gate.zig").workerPrint("  {s}\n", .{text});
    tool_pulse.emitNotice(io, "{s}", .{text});
}

/// `-p` without --json. ACP is unattended too, but always in JSON mode, and
/// reports retries through its lifecycle events instead (ADR 0410).
fn retryGoesToStderr() bool {
    const main_mod = @import("main.zig");
    return main_mod.unattended and !main_mod.json_mode and @import("engine_sink.zig").hostedSink() == null;
}

/// Gate for a turn-pulse line if one is ever reintroduced. `#665` emptied
/// `formatTurnPulse`; this still skips `-p` / `--json` / subagents so a
/// future pulse cannot land on eval stdout (ADR 0046).
pub fn shouldPulseTurn(unattended: bool, json_mode: bool, sub: bool, call_n: u64) bool {
    return call_n >= 2 and !sub and !json_mode and !unattended;
}

/// Count this inner-loop request and optionally pause if a non-zero cap is
/// set. Returns pause text or null to proceed. Never pauses when the cap is 0.
/// Call 2+ used to print an inner-loop counter; that line is gone (ADR 0021).
pub fn beforeRequest(self: *Agent) !?[]const u8 {
    if (try @import("subagent_interactive.zig").beforeRequest(self)) |text| {
        // ADR 0247: work that resumes the session is named above `›` by the
        // standing block on every redraw; print only what that will not say.
        if (!@import("subagent_interactive.zig").yield_wakes)
            try self.say("{s}↻ {s}{s}\n", .{ style.accent, text, style.reset });
        return text;
    }
    self.model_calls_this_turn += 1;
    const cap = max_turn_model_calls;
    if (cap != 0 and self.model_calls_this_turn > cap) {
        return try std.fmt.allocPrint(
            self.arena,
            "paused after {d} model calls this turn ({d} tools). Reply to continue, or steer.",
            .{ cap, self.tool_calls_this_turn },
        );
    }
    return null;
}

test "default inner-loop cap is unlimited / 0 unless an explicit override parses" {
    try std.testing.expectEqual(@as(u64, 0), max_turn_model_calls);
    try std.testing.expectEqual(@as(u64, 0), parseMaxTurnCalls(""));
    try std.testing.expectEqual(@as(u64, 0), parseMaxTurnCalls("   "));
    try std.testing.expectEqual(@as(u64, 0), parseMaxTurnCalls("nope"));
    try std.testing.expectEqual(@as(u64, 32), parseMaxTurnCalls("32"));
    try std.testing.expectEqual(@as(u64, 16), parseMaxTurnCalls(" 16 "));
}

test "formatRetryNotice gives the actual backoff, DNS guidance and server hint" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("· retry 3/6 · HungRequest · in 1.005s", formatRetryNotice(&buf, .{ .err = error.HungRequest, .attempt = 3, .limit = 6, .delay_ms = 1005 }));
    try std.testing.expectEqualStrings("· retry 1/6 · UnknownHostName · DNS failed; check your connection · in 270ms", formatRetryNotice(&buf, .{ .err = error.UnknownHostName, .attempt = 1, .limit = 6, .delay_ms = 270 }));
    try std.testing.expectEqualStrings("· retry 2/5 · rate limited (429) · server Retry-After · in 3.250s", formatRetryNotice(&buf, .{ .err = error.RateLimited, .attempt = 2, .limit = 5, .delay_ms = 3250, .server_hint = true }));
}

test "stream reconnects do not print mid-turn retry lines (ADR 0021)" {
    var buf: [160]u8 = undefined;
    for ([_]anyerror{ error.StreamStalled, error.StreamDropped }) |err| {
        try std.testing.expectEqualStrings("", formatRetryNotice(&buf, .{ .err = err, .attempt = 1, .limit = 3, .delay_ms = 750 }));
    }
}

test "retry chrome stays out of ACP JSON and one-shot answer writers" {
    const main_mod = @import("main.zig");
    const prev_json = main_mod.json_mode;
    const prev_unattended = main_mod.unattended;
    const prev_out = main_mod.g_out;
    defer {
        main_mod.json_mode = prev_json;
        main_mod.unattended = prev_unattended;
        main_mod.g_out = prev_out;
    }
    var output: Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    main_mod.g_out = &output.writer;
    for ([_][2]bool{ .{ true, false }, .{ false, true }, .{ true, true } }) |mode| {
        main_mod.json_mode = mode[0];
        main_mod.unattended = mode[1];
        emitRetryNotice(undefined, .{ .err = error.UnknownHostName, .attempt = 1, .limit = 6, .delay_ms = 270 });
        emitRetryNotice(undefined, .{ .err = error.HungRequest, .attempt = 2, .limit = 6, .delay_ms = 550 });
        emitRetryNotice(undefined, .{ .err = error.RateLimited, .attempt = 1, .limit = 5, .delay_ms = 3200, .server_hint = true });
        emitRetryNotice(undefined, .{ .err = error.OpenAiFlaky404, .attempt = 1, .limit = 3, .delay_ms = 280 });
        try std.testing.expectEqualStrings("", output.written());
        // Off the answer stream is not silent: plain -p says it on stderr.
        try std.testing.expectEqual(!mode[0] and mode[1], retryGoesToStderr());
    }
    main_mod.json_mode = false;
    main_mod.unattended = false;
    try std.testing.expect(!retryGoesToStderr());
    emitRetryNotice(undefined, .{ .err = error.UnknownHostName, .attempt = 1, .limit = 6, .delay_ms = 270 });
    emitRetryNotice(undefined, .{ .err = error.HungRequest, .attempt = 2, .limit = 6, .delay_ms = 550 });
    const text = output.written();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "· retry 1/6 · UnknownHostName") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "· retry 2/6 · HungRequest") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[network error:") == null);
}

test "hosted retry chrome is one dim presentation notice, not a durable answer" {
    const sinks = @import("engine_sink.zig");
    const events = @import("engine_events.zig");
    const Capture = struct {
        count: usize = 0,
        dim: bool = false,
        durable: bool = false,
        text: [120]u8 = undefined,
        len: usize = 0,
        fn emit(ctx: *anyopaque, stamped: sinks.Stamped) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            self.durable = events.durable(stamped.event);
            if (stamped.event == .session_notice) {
                const notice = stamped.event.session_notice;
                self.dim = notice.tone == .dim;
                self.len = notice.text.len;
                @memcpy(self.text[0..self.len], notice.text);
            }
        }
    };
    var capture: Capture = .{};
    const vt: sinks.VTable = .{ .emit = Capture.emit, .durable = false };
    sinks.bindTurnSink(.{ .ctx = &capture, .vt = &vt });
    defer sinks.unbindTurnSink();
    emitRetryNotice(undefined, .{ .err = error.HungRequest, .attempt = 3, .limit = 6, .delay_ms = 1005 });
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expect(capture.dim);
    try std.testing.expect(!capture.durable);
    try std.testing.expectEqualStrings("· retry 3/6 · HungRequest · in 1.005s", capture.text[0..capture.len]);
}

test "formatTurnPulse stays off the transcript (ADR 0021)" {
    var buf: [80]u8 = undefined;
    try std.testing.expectEqualStrings("", formatTurnPulse(&buf, 3, 0, 11));
    try std.testing.expectEqualStrings("", formatTurnPulse(&buf, 3, 64, 11));
}

test "beforeRequest does not print an inner-loop pulse (ADR 0021)" {
    const src = @embedFile("turn_chrome.zig");
    const start = std.mem.indexOf(u8, src, "pub fn beforeRequest").?;
    const rest = src[start + 1 ..];
    const end = std.mem.indexOf(u8, rest, "\ntest ").?;
    const body = rest[0..end];
    try std.testing.expect(std.mem.indexOf(u8, body, "emitNotice") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "turn still going") == null);
}

test "one-shot and --json do not pulse turn chrome onto stdout" {
    try std.testing.expect(shouldPulseTurn(false, false, false, 2));
    try std.testing.expect(!shouldPulseTurn(true, false, false, 2));
    try std.testing.expect(!shouldPulseTurn(false, true, false, 2));
    try std.testing.expect(!shouldPulseTurn(false, false, true, 2));
    try std.testing.expect(!shouldPulseTurn(false, false, false, 1));
}
