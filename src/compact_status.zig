//! REPL-only compaction presentation. Call begin only after committing to real
//! compaction (or an explicit provider compaction-start event), never merely
//! because a request supports automatic compaction. Always defer end, including
//! errors/cancellation. The caller retains responsibility for visible failures.
const std = @import("std");
const Agent = @import("agent.zig").Agent;
const main = @import("main.zig");
const render = @import("agent_stream_render.zig");
const anim = @import("anim.zig");

pub const label = "Compacting…";
var active = std.atomic.Value(bool).init(false);

pub fn isActive() bool {
    return active.load(.acquire);
}

pub const Scope = struct {
    engaged: bool = false,
    resume_spinner: bool = false,

    pub fn end(self: *Scope, agent: *Agent) void {
        if (!self.engaged) return;
        render.spinnerStop(agent);
        active.store(false, .release);
        self.engaged = false;
        if (self.resume_spinner) render.spinnerStart(agent);
    }
};

/// Root human output only: no GUI/JSON, child, title, or quiet-stream output.
/// A nested begin is inert; the outer scope owns cleanup.
pub fn begin(agent: *Agent) Scope {
    if (!eligible(agent.sub, main.json_mode, agent.stream_quiet, agent.call_kind == .title, agent.out != null)) return .{};
    if (active.swap(true, .acq_rel)) return .{};
    const had_spinner = Agent.g_spin_future != null;
    render.spinnerStop(agent);
    // Print immediately: progress must survive disabled animation, no color,
    // and failure to schedule the animation task. No diagnostic payload.
    agent.say("{s}\n", .{label}) catch {};
    if (main.use_color and !anim.g_anim_off) render.spinnerStart(agent);
    return .{ .engaged = true, .resume_spinner = had_spinner };
}

fn eligible(sub: bool, json: bool, quiet: bool, title: bool, has_writer: bool) bool {
    return !sub and !json and !quiet and !title and has_writer;
}

test "context inspector: exact counts fit narrow panes and estimated tokens stay separate from bytes" {
    const inspector = @import("context_inspector.zig");
    const m: inspector.Window = .{ .used = 53_000, .size = 200_000, .compact_at = 135_000 };
    const totals: @import("context_savings.zig").Snapshot = .{
        .handleBytes = 9876,
        .compactedTokens = 78000,
        .cacheReadTokens = 4100,
        .reclaimedBytes = 4000,
        .repeatedReadBytes = 2200,
    };
    var buf: [2048]u8 = undefined;
    for ([_]usize{ 20, 24, 32, 40, 52, 80 }) |cols| {
        var out: std.Io.Writer = .fixed(&buf);
        try inspector.render(&out, cols, .{}, m, totals);
        const text = out.buffered();
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try std.testing.expect(try std.unicode.utf8CountCodepoints(line) <= cols);
        for ([_][]const u8{ "26%", "53,000", "200,000", "147,000", "135,000", "Headroom", "82,000", "9,876 B", "4,000 B", "2,200 B", "Freed (est.)", "78,000 tokens", "Cache reported", "4,100 tokens" }) |part|
            try std.testing.expect(std.mem.indexOf(u8, text, part) != null);
        try std.testing.expect(std.mem.indexOfScalar(u8, text, 0x1b) == null);
    }
    var out: std.Io.Writer = .fixed(&buf);
    const palette = @import("ansi.zig").Style.harness;
    try inspector.render(&out, 80, palette, m, .{});
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), palette.accent) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "53,000 / 200,000") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Process totals") == null);
}

test "context inspector: bare /compact-at reads the live paired meter and configured threshold" {
    const provider = @import("provider.zig");
    const saved = provider.g_compact_pct_override;
    defer provider.g_compact_pct_override = saved;
    provider.g_compact_pct_override = 73;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var agent = @import("agent_compact_test_support.zig").subAgent(a, false);
    agent.context_local_tokens = agent.fullRequestEstimateTokens();
    agent.last_context_tokens = 63_999;
    var keys: provider.Keys = .{ .values = @splat(null) };
    var out: std.Io.Writer.Allocating = .init(a);
    try main.handleCommand(&agent, &keys, a, "/compact-at", &out.writer);
    for ([_][]const u8{ "63,999", "73,000", "Headroom", "9,001" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, out.written(), part) != null);
    try std.testing.expectEqual(63_999, agent.last_context_tokens);
}

test "context inspector: an unknown window has no fake percent or headroom" {
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try @import("context_inspector.zig").render(&out, 40, .{}, .{ .used = 1234, .size = 0, .compact_at = 0 }, .{});
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Window unknown") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.buffered(), '%') == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "Headroom") == null);
}

test "compact status is explicit and restricted to root REPL output" {
    try std.testing.expect(!isActive());
    try std.testing.expect(eligible(false, false, false, false, true));
    try std.testing.expect(!eligible(true, false, false, false, true));
    try std.testing.expect(!eligible(false, true, false, false, true));
    try std.testing.expect(!eligible(false, false, true, false, true));
    try std.testing.expect(!eligible(false, false, false, true, true));
    try std.testing.expect(!eligible(false, false, false, false, false));
    try std.testing.expectEqualStrings("Compacting…", label);
}

test "compact status displays progress without animation and cleans up a failed scope" {
    const old_color = main.use_color;
    const old_json = main.json_mode;
    main.use_color = false;
    main.json_mode = false;
    defer main.use_color = old_color;
    defer main.json_mode = old_json;
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var agent: Agent = undefined;
    agent.sub = false;
    agent.call_kind = .root;
    agent.stream_quiet = false;
    agent.out = &output.writer;
    agent.io = std.testing.io;
    var scope = begin(&agent);
    defer scope.end(&agent);
    try std.testing.expect(isActive());
    try std.testing.expectEqualStrings("Compacting…\n", output.written());
    var nested = begin(&agent);
    nested.end(&agent);
    try std.testing.expect(isActive());
    // This is the same deferred cleanup used on cancellation/request failure.
    scope.end(&agent);
    try std.testing.expect(!isActive());
}
