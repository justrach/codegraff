//! #1686: an automatic compaction that leaves the context over the compaction
//! point fires again on the very next step. When the provider's compacted
//! state, or a summary that must keep a long live turn verbatim, cannot get
//! under the line, every step paid a compaction and the model reread what it
//! had just lost. A compaction that bought no room holds the next one until
//! the context grows by a twentieth of the window, or reaches the 95% wall
//! where recovery may trim. The in-stream server directive follows the hold.
//!
//! Only a compaction counts (`Agent.history_rewrites`, ADR 0371), and only one
//! that bought no room: a step under the line since it proves the compaction
//! worked, so the next trip over the line is new growth and compacts.

const std = @import("std");

pub const Backoff = struct {
    rewrites: u32 = 0, // compaction generation (history_rewrites) at the previous step
    steps: u32 = std.math.maxInt(u32), // model steps since the last compaction, all over the line; max once one was under
    resume_at: u64 = 0, // context that ends the hold; 0 when not holding
    server_base: u64 = 0, // a fresh provider count, not a reset, proves relief
    pending_blob: bool = false, // automatic output awaiting a safe prune
};

/// Arm before building the first request from a new server window. At this
/// point both meter anchors are about to reset. Reusing the ordinary line
/// until the next step would let that very request compact again.
pub fn serverCompacted(b: *Backoff, rewrites: u32, base: u64, window: u64, before: u64) void {
    b.* = .{ .rewrites = rewrites };
    if (base == 0) return;
    b.server_base = base;
    b.resume_at = @max(base, before) +| @max(window / 20, 1);
}

/// A real post-compaction usage sample with a growth interval of headroom
/// releases the hold. Ignore absent usage and small oscillations at the line.
pub fn reported(b: *Backoff, tokens: u64, window: u64) void {
    if (b.server_base == 0 or tokens == 0) return;
    const margin = @max(@min(window / 20, b.server_base / 2), 1);
    if (tokens > b.server_base -| margin) return;
    b.server_base = 0;
    b.resume_at = 0;
    b.steps = std.math.maxInt(u32);
}

pub const Gate = enum { compact, hold, hold_started };

/// Once per model step, before the pre-send gate. `over`: the context is at or
/// past the compaction point.
pub fn step(b: *Backoff, rewrites: u32, over: bool) void {
    if (rewrites != b.rewrites) {
        if (b.server_base != 0) {
            b.server_base = 0;
            b.resume_at = 0;
        }
        b.rewrites = rewrites;
        b.steps = 0;
    } else b.steps +|= 1;
    if (over or b.server_base != 0) return;
    // Real room: the compaction worked. step() first sees a compaction at the
    // step after it ran, so without this a step under the line followed by
    // one over it read as "rewritten the step before" and held.
    b.resume_at = 0;
    b.steps = std.math.maxInt(u32);
}

/// The pre-send gate just ran a compaction (generation `rewrites`). Recorded at
/// this step rather than the next, with whether it got under the line: one
/// that did bought room, so the next crossing compacts even when it is the
/// very next step (a large tool batch right after a prune or a cut).
pub fn compacted(b: *Backoff, rewrites: u32, still_over: bool) void {
    // The server path already recorded this generation before resetting the meter.
    if (b.server_base != 0 and rewrites == b.rewrites) return;
    b.server_base = 0;
    b.rewrites = rewrites;
    if (still_over) {
        b.steps = 0;
        return;
    }
    b.resume_at = 0;
    b.steps = std.math.maxInt(u32);
}

/// The pre-send gate found `context` over the compaction point.
pub fn gate(b: *Backoff, context: u64, window: u64, near_limit: bool) Gate {
    if (near_limit or b.resume_at != 0) {
        if (!near_limit and context < b.resume_at) return .hold;
        b.resume_at = 0;
        b.server_base = 0;
        return .compact;
    }
    // Compacted this step or the one before, and never under the line since.
    if (b.steps > 1) return .compact;
    b.resume_at = context +| @max(window / 20, 1);
    return .hold_started;
}

/// The in-stream compaction threshold while holding: the server must not
/// compact on every request either. Never past the 95% wall.
pub fn threshold(b: Backoff, base: u64, window: u64) u64 {
    if (b.resume_at <= base) return base;
    return @max(base, @min(b.resume_at, window - window / 20));
}

test "a compaction that leaves the context over the line holds the next one" {
    var b: Backoff = .{};
    const window: u64 = 800_000;
    // Long-running session: no recent rewrite, so the first trip compacts.
    b.steps = 10;
    step(&b, 0, true);
    try std.testing.expectEqual(Gate.compact, gate(&b, 645_000, window, false));
    // The compaction rewrote history, and the next step is still over.
    step(&b, 1, true);
    try std.testing.expectEqual(Gate.hold_started, gate(&b, 641_000, window, false));
    try std.testing.expectEqual(@as(u64, 681_000), b.resume_at);
    try std.testing.expectEqual(@as(u64, 681_000), threshold(b, 640_000, window));
    step(&b, 1, true);
    try std.testing.expectEqual(Gate.hold, gate(&b, 660_000, window, false));
    // Grown by a twentieth of the window: compact once more.
    step(&b, 1, true);
    try std.testing.expectEqual(Gate.compact, gate(&b, 682_000, window, false));
    try std.testing.expectEqual(@as(u64, 640_000), threshold(b, 640_000, window));
}

test "the wall and real relief both end a hold" {
    var b: Backoff = .{};
    const window: u64 = 800_000;
    step(&b, 1, true);
    try std.testing.expectEqual(Gate.hold_started, gate(&b, 750_000, window, false));
    try std.testing.expectEqual(@as(u64, 760_000), threshold(b, 640_000, window)); // capped at 95%
    step(&b, 1, true);
    try std.testing.expectEqual(Gate.compact, gate(&b, 765_000, window, true));

    step(&b, 2, true);
    try std.testing.expectEqual(Gate.hold_started, gate(&b, 650_000, window, false));
    step(&b, 2, false);
    try std.testing.expectEqual(@as(u64, 0), b.resume_at);
    try std.testing.expectEqual(@as(u64, 640_000), threshold(b, 640_000, window));
}

test "a compaction that bought several steps is not a stall" {
    var b: Backoff = .{};
    step(&b, 1, false);
    step(&b, 1, false);
    step(&b, 1, true);
    try std.testing.expectEqual(Gate.compact, gate(&b, 641_000, 800_000, false));
}

test "a compaction that got under the line does not hold the next crossing" {
    // A compaction mid-turn (the gate saw generation 0 before it ran), then a
    // turn whose first step is under the line and whose second, after a large
    // tool batch, is over it again.
    var b: Backoff = .{};
    const window: u64 = 1_000_000;
    step(&b, 0, false); // turn 2, step 1: under the 50k line
    step(&b, 0, true); // turn 2, step 2: 80k after a large tool batch
    try std.testing.expectEqual(Gate.compact, gate(&b, 80_000, window, false));
    // The compaction ran (seen only at the next step), and the turn ended.
    step(&b, 1, false); // turn 3, step 1: 48k, under the line
    step(&b, 1, true); // turn 3, step 2: 80k again after another batch
    try std.testing.expectEqual(Gate.compact, gate(&b, 80_000, window, false));
    try std.testing.expectEqual(@as(u64, 0), b.resume_at);
}

test "a compaction the gate saw get under the line does not hold an immediate crossing" {
    var b: Backoff = .{ .steps = 10 };
    const window: u64 = 1_000_000;
    step(&b, 0, true);
    try std.testing.expectEqual(Gate.compact, gate(&b, 60_000, window, false));
    compacted(&b, 1, false); // a prune got the context to 40k
    step(&b, 1, true); // the very next step's batch crosses again
    try std.testing.expectEqual(Gate.compact, gate(&b, 70_000, window, false));
    // One that left the context over the line still holds the next (#1686).
    compacted(&b, 2, true);
    step(&b, 2, true);
    try std.testing.expectEqual(Gate.hold_started, gate(&b, 70_000, window, false));
}

test "server compaction: an oscillating meter never rearms before growth, real relief or the wall" {
    const base = 400_000;
    const window = 500_000;
    var b: Backoff = .{};
    serverCompacted(&b, 1, base, window, base + 1000);
    for (0..28) |i| {
        const sample: u64 = switch (i % 4) {
            0 => 0, // no provider count after a reset
            1 => base - 1000,
            else => base + i * 100,
        };
        reported(&b, sample, window);
        step(&b, 1, sample >= base);
        if (sample >= base) try std.testing.expectEqual(Gate.hold, gate(&b, sample, window, false));
        try std.testing.expectEqual(@as(u64, 426_000), threshold(b, base, window));
    }
    try std.testing.expectEqual(Gate.compact, gate(&b, 426_000, window, false));
    serverCompacted(&b, 2, base, window, 426_000);
    reported(&b, 200_000, window);
    step(&b, 2, true); // a new large batch can immediately cross again
    try std.testing.expectEqual(Gate.compact, gate(&b, base, window, false));
    serverCompacted(&b, 3, base, window, 470_000);
    try std.testing.expectEqual(@as(u64, 475_000), threshold(b, base, window));
    try std.testing.expectEqual(Gate.compact, gate(&b, 475_000, window, true));
}
