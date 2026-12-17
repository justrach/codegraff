//! Line-terminal presentation only. The spinner receives an immutable sample,
//! never a pointer to the turn, a journal, or a mutable Agent.
const std = @import("std");
const Io = std.Io;
const progress = @import("turn_progress.zig");
const style = &@import("ansi.zig").style;
const elapsed = @import("tool_pulse.zig").formatElapsed;

pub const Live = struct {
    started: i64,
    work: progress.Work = .{},
    used: u64 = 0,
    window: u64 = 0,
};

pub threadlocal var active: ?Live = null;

// Segments are ASCII, except the single-cell separator. Never slice a segment
// or let an optional number push the primary status into the next row.
const Row = struct {
    out: *Io.Writer,
    left: usize,

    fn add(row: *Row, text: []const u8) !void {
        if (text.len == 0 or text.len + 3 > row.left) return;
        try row.out.print("{s} · {s}{s}{s}", .{ style.faint, style.muted, text, style.reset });
        row.left -= text.len + 3;
    }

    fn count(row: *Row, n: usize, noun: []const u8) !void {
        if (n == 0) return;
        var buf: [48]u8 = undefined;
        try row.add(std.fmt.bufPrint(&buf, "{d} {s}{s}", .{ n, noun, if (n == 1) @as([]const u8, "") else "s" }) catch return);
    }
};

pub fn spinner(out: *Io.Writer, live: Live, now: i64, free: usize) !void {
    var row: Row = .{ .out = out, .left = free };
    var buf: [48]u8 = undefined;
    switch (live.work.recovery) {
        .retrying, .offline => try row.add("retrying"),
        else => {},
    }
    try row.add(elapsed(&buf, @intCast(@max(0, now -| live.started))));
    try row.count(live.work.edits, "edit");
    if (live.window != 0 and live.used != 0) {
        const pct = @as(u128, live.used) * 100 / live.window;
        try row.add(if (pct == 0) "context <1%" else std.fmt.bufPrint(&buf, "context ~{d}%", .{pct}) catch return);
    }
}

const Tone = enum { neutral, good, attention, bad };
const Label = struct { text: []const u8, tone: Tone };

fn verification(report: progress.Report) Label {
    if (report.freshness == .current and report.eval == .failed) return .{ .text = "Eval failed", .tone = .bad };
    if (report.freshness == .stale) return .{ .text = "Eval stale", .tone = .attention };
    if (report.freshness == .missing) return .{ .text = "Eval not run", .tone = .attention };
    if (report.verification == .blocked or report.openItems != 0) return .{ .text = "Checks blocked", .tone = .attention };
    if (report.verification == .verified and report.eval == .passed and report.freshness == .current)
        return .{ .text = "Eval passed", .tone = .good };
    if (report.freshness != .unconfigured) return .{ .text = "Unverified", .tone = .attention };
    return .{ .text = "Unverified", .tone = .neutral };
}

fn line(out: *Io.Writer, width: usize, label: Label) !?Row {
    if (width <= label.text.len + 2) return null;
    const color = switch (label.tone) {
        .good => style.green,
        .attention => style.accent,
        .bad => style.red,
        .neutral => style.muted,
    };
    try out.print("  {s}{s}{s}", .{ color, label.text, style.reset });
    return .{ .out = out, .left = width - label.text.len - 3 };
}

/// A result about the configured eval, not a claim about arbitrary shell
/// output. Simple chat and short read-only turns leave no receipt behind.
pub fn receipt(out: *Io.Writer, report: progress.Report, width: usize, settled: bool, review: bool) !void {
    const work = report.work;
    if (review) {
        if (try line(out, width, .{ .text = "Review effects", .tone = .attention })) |start| {
            var row = start;
            try row.add("/checkpoint");
            try row.add("inspect before retrying");
            try out.writeByte('\n');
        }
    } else if (work.recovery != .none) {
        const recovered = work.recovery == .resumed;
        if (try line(out, width, if (recovered) .{ .text = "Reply resumed", .tone = .neutral } else .{ .text = "Retry stopped", .tone = .attention })) |start| {
            var row = start;
            if (!recovered) try row.add("check external work before retrying");
            try out.writeByte('\n');
        }
    }
    if (work.edits == 0 and work.commands < 2 and work.failures == 0 and report.eval == .none and report.openItems == 0) return;
    const primary: Label = if (settled and !review) verification(report) else .{ .text = "Turn stopped", .tone = .attention };
    var row = (try line(out, width, primary)) orelse return;
    try row.count(report.openItems, "open check");
    try row.count(work.edits, "edit");
    try row.count(work.failures, "tool error");
    try row.count(work.commands, "command");
    var buf: [32]u8 = undefined;
    try row.add(if (report.elapsedMs < 1000) "<1s" else elapsed(&buf, report.elapsedMs));
    if (settled and !review and report.freshness == .unconfigured and report.verification == .unverified) try row.add("no eval set");
    try out.writeByte('\n');
}

test "turn display: quiet chat, bounded segments, and only a current eval can pass" {
    const original = style.*;
    defer style.* = original;
    style.* = .{};
    var storage: [512]u8 = undefined;
    var out = Io.Writer.fixed(&storage);
    var watch = progress.Watch.init(1);
    try receipt(&out, watch.report(1000, .{}), 80, true, false);
    try std.testing.expectEqual(0, out.buffered().len);
    watch.work.edits = 2;
    watch.work.commands = 3;
    const passing = watch.report(74001, .{ .verification = .verified, .freshness = .current, .verdict = .passed });
    try receipt(&out, passing, 80, true, false);
    try std.testing.expectEqualStrings("  Eval passed · 2 edits · 3 commands · 1m14s\n", out.buffered());
    var stale = passing;
    stale.freshness = .stale;
    try std.testing.expectEqualStrings("Eval stale", verification(stale).text);
    stale.openItems = 2;
    stale.freshness = .current;
    try std.testing.expectEqualStrings("Checks blocked", verification(stale).text);
    for (1..90) |cols| {
        out = .fixed(&storage);
        try receipt(&out, passing, cols, false, true);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "passed") == null);
        var rows = std.mem.tokenizeScalar(u8, out.buffered(), '\n');
        while (rows.next()) |text| try std.testing.expect(try std.unicode.utf8CountCodepoints(text) < cols);
        out = .fixed(&storage);
        try spinner(&out, .{ .started = 0, .work = watch.work, .used = 6000, .window = 12000 }, 61000, cols);
        try std.testing.expect(try std.unicode.utf8CountCodepoints(out.buffered()) <= cols);
    }
}

test "turn display: report actual outcomes and distinguish a retry from a response" {
    const Call = @import("tools.zig").ToolCall;
    var watch = progress.Watch.init(0);
    const edit: Call = .{ .name = "edit_file", .id = "secret", .input = .null };
    watch.work.results(&.{ edit, edit, edit, edit }, &.{
        .{ .text = "private", .is_error = false },
        .{ .text = "private", .is_error = false, .pending = true },
        .{ .text = "private", .is_error = true, .not_started = true },
        .{ .text = "private", .is_error = true, .cancelled = true },
    });
    const retry = @import("turn_lifecycle.zig").Retry{ .reason = "private", .attempt = 1, .limit = 3, .delayMs = 2000, .willRetry = true };
    watch.work.retry(retry, true);
    watch.transition(1234, .requesting);
    try std.testing.expectEqual(.offline, watch.snapshot(1300, .requesting, null, false).work.recovery);
    watch.work.response();
    const report = watch.report(2400, .{});
    try std.testing.expectEqual(.resumed, report.work.recovery);
    try std.testing.expectEqual(1, report.work.edits);
    try std.testing.expectEqual(1, report.work.failures);
    try std.testing.expectEqual(1, report.work.background);
    try std.testing.expectEqual(1, report.work.cancelled);
    try std.testing.expectEqual(.unverified, report.verification);
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, report, .{});
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "private") == null and std.mem.indexOf(u8, json, "secret") == null);
}
