//! Preview expiry for jobs whose owning session is gone (#941, ADR 0385).
//!
//! The preview-consumer grace (ADR 0062, ADR 0379) runs in the pump of the
//! session that started the job, so a preview that outlives that session was
//! never looked at again: it stayed listed by `graff servers` as running with
//! its owner gone. Every live session now applies the same recorded-zero rule
//! to those records. Nothing here widens stop authority: the job needs an
//! ownership record with a start identity, an owner that is provably gone, no
//! user pin, an explicit zero the publisher recorded after the job started
//! for every listening port, the grace elapsed, and the same identity check
//! before the same graceful TERM.

const std = @import("std");
const Io = std.Io;
const job_registry = @import("job_registry.zig");
const guard = @import("job_browser_guard.zig");
const preview = @import("preview_consumers.zig");
const stop = @import("job_registry_stop.zig");
const util = @import("util.zig");

/// Between sweeps. An orphan is nobody's foreground work, so this is slow.
pub const interval_ms: i64 = guard.retry_ms;

/// Whether a record is an orphan this sweep may consider at all. A job kept
/// at session end only because nobody could vouch for its consumers is
/// included; one the user pinned is not, and neither is a record with no
/// owner or no start identity (nothing to verify against).
pub fn candidate(rec: job_registry.Record, state: job_registry.State, owner_alive: bool) bool {
    if (state != .running or owner_alive or rec.pinned) return false;
    if (rec.pid <= 1 or rec.start_id == 0 or rec.owner_pid <= 0) return false;
    if (!rec.retained) return true;
    const reason = rec.retention_reason orelse return false;
    return reason == .unverified_consumers;
}

/// One look is enough: the zero carries its own time (ADR 0379).
pub fn due(zero: ?preview.Zero, now_ms: i64, grace: u64) bool {
    var settled: preview.Settled = .{};
    return settled.observe(zero, now_ms, grace);
}

/// Ask every expired orphan preview to exit. Returns how many were signalled.
pub fn sweep(gpa: std.mem.Allocator, io: Io, home: []const u8) usize {
    if (!stop.native_supported or home.len == 0 or preview.grace == 0) return 0;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var stopped: usize = 0;
    for (job_registry.list(io, a, home)) |rec| {
        if (!candidate(rec, job_registry.state(io, rec), job_registry.ownerAlive(io, rec))) continue;
        const first = preview.read(io, a, home) orelse return stopped;
        if (!first.hasZeroRecord(rec.started_ms, util.unixMs(io))) continue;
        const ports = job_registry.checkedListenPorts(gpa, io, a, rec.pid) orelse continue;
        if (ports.len == 0) continue; // nothing listening: not a preview
        // Read again after the listener probe, as the live pump does.
        const now = util.unixMs(io);
        if (!due(guard.previewZero(preview.read(io, a, home), ports, rec.pinned, rec.started_ms, now), now, preview.grace)) continue;
        if (stop.terminatePreview(rec.pid, rec.start_id, stop.Native{ .io = io })) stopped += 1;
    }
    return stopped;
}

var started: std.atomic.Value(bool) = .init(false);

fn loop(io: Io) void {
    while (true) {
        _ = sweep(std.heap.page_allocator, io, job_registry.home);
        io.sleep(.fromMilliseconds(interval_ms), .awake) catch return;
    }
}

/// Start the sweep for this session, once. Best-effort: no thread, no sweep.
pub fn start(io: Io) void {
    if (!stop.native_supported or job_registry.home.len == 0) return;
    if (started.swap(true, .acq_rel)) return;
    const thread = std.Thread.spawn(.{}, loop, .{io}) catch return;
    thread.detach();
}

test "orphan preview (#941): only a verified, unpinned job whose owner is gone is a candidate" {
    const rec: job_registry.Record = .{ .pid = 4100, .start_id = 7, .owner_pid = 4000, .owner_start_id = 3, .cmd = "serve" };
    try std.testing.expect(candidate(rec, .running, false));
    try std.testing.expect(!candidate(rec, .running, true)); // a live owner still supervises it
    try std.testing.expect(!candidate(rec, .gone, false));
    try std.testing.expect(!candidate(rec, .unverifiable, false));

    var pinned = rec;
    pinned.pinned = true;
    try std.testing.expect(!candidate(pinned, .running, false));
    var unverified = rec;
    unverified.start_id = 0;
    try std.testing.expect(!candidate(unverified, .running, false));
    var ownerless = rec;
    ownerless.owner_pid = 0;
    try std.testing.expect(!candidate(ownerless, .running, false));

    var kept = rec;
    kept.retained = true;
    try std.testing.expect(!candidate(kept, .running, false)); // legacy record: reason unknown
    kept.retention_reason = .user_pin;
    try std.testing.expect(!candidate(kept, .running, false));
    kept.retention_reason = .unverified_consumers;
    try std.testing.expect(candidate(kept, .running, false));
}

test "orphan preview (#941): the grace runs from the recorded zero, and no evidence keeps the job" {
    const zero: preview.Zero = .{ .since = 100_000, .listeners = 1 };
    try std.testing.expect(!due(null, 200_000, 30_000));
    try std.testing.expect(!due(zero, 129_999, 30_000));
    try std.testing.expect(due(zero, 130_000, 30_000));
    try std.testing.expect(!due(zero, 99_000, 30_000)); // a zero in the future
    try std.testing.expect(!due(zero, 200_000, 0)); // grace disabled
}

test "orphan preview (#941): a sweep with no home or no records signals nothing" {
    try std.testing.expectEqual(@as(usize, 0), sweep(std.testing.allocator, std.testing.io, ""));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try std.testing.expectEqual(@as(usize, 0), sweep(std.testing.allocator, std.testing.io, home));
}
