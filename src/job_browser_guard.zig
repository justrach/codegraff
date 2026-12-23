//! Conservative automatic cleanup guard. Socket inventory is NOT browser-tab
//! inventory: even a silent listener may serve an open external browser tab.
const std = @import("std");
const builtin = @import("builtin");
const runner = @import("process_runner.zig");
const idle = @import("job_idle.zig");
pub const Probe = enum { closed, listening, unknown };
pub const retry_ms = 60 * std.time.ms_per_s;

/// Inventory the entire owned process group, not merely the shell leader.
/// Any internet socket protects the job (including UDP and connected sockets).
/// Empty/error/partial inventories are never evidence of absence.
pub fn classify(exit_ok: bool, incomplete: bool, output: []const u8, diagnostics: []const u8) Probe {
    if (!exit_ok or incomplete or diagnostics.len != 0) return .unknown;
    var process = false;
    var file = false;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        switch (line[0]) {
            'p' => {
                if (process and !file) return .unknown;
                const pid = std.fmt.parseInt(u32, line[1..], 10) catch return .unknown;
                if (pid == 0) return .unknown;
                process = true;
                file = false;
            },
            't' => {
                if (!process) return .unknown;
                if (std.mem.eql(u8, line[1..], "IPv4") or std.mem.eql(u8, line[1..], "IPv6")) return .listening;
                // Unknown file types may be sockets on an unsupported platform.
                if (!std.mem.eql(u8, line[1..], "REG") and !std.mem.eql(u8, line[1..], "DIR") and
                    !std.mem.eql(u8, line[1..], "CHR") and !std.mem.eql(u8, line[1..], "FIFO") and
                    !std.mem.eql(u8, line[1..], "PIPE") and !std.mem.eql(u8, line[1..], "unix") and
                    !std.mem.eql(u8, line[1..], "systm")) return .unknown;
                file = true;
            },
            'f' => {}, // lsof always includes file descriptors with field output
            else => return .unknown,
        }
    }
    return if (process and file) .closed else .unknown;
}

pub fn probe(gpa: std.mem.Allocator, io: std.Io, pid: i32) Probe {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return .unknown;
    if (pid <= 0) return .unknown;
    if (comptime builtin.os.tag == .linux) return @import("linux_sockets.zig").probeGroup(gpa, pid); // ADR 0425: lsof is often absent
    var buf: [24]u8 = undefined;
    const group = std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return .unknown;
    const result = runner.runCapped(gpa, io, &.{ "lsof", "-nP", "-a", "-g", group, "-Fpt" }, 256 * 1024, 4096, 1500) catch return .unknown;
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return classify(ok, result.timed_out or result.cancelled or result.stdout_truncated or result.stderr_truncated, result.stdout, result.stderr);
}

/// Failed pipe handoff must keep the existing pump draining, not kill or
/// close the pipes. This can hold session shutdown until the job exits.
pub const ExitAction = enum { stop, detach, drain };
pub fn exitAction(result: Probe, pinned: bool, handoff_ok: bool) ExitAction {
    if (!pinned and result == .closed) return .stop;
    return if (handoff_ok) .detach else .drain;
}

pub fn touch(job: anytype, now: i64) void {
    job.last_active_ms = now;
    job.activity_revision +%= 1;
}

pub fn mayStop(result: Probe, pinned: bool, before: i64, after: i64, still_idle: bool) bool {
    return result == .closed and !pinned and before == after and still_idle;
}

const preview = @import("preview_consumers.zig");
const stop = @import("job_registry_stop.zig");

/// Called with the pool locked, from every live job pump. Output cannot renew
/// a browser observation. Confirm inventory and identity before requesting TERM.
pub fn checkPreview(pool: anytype, job: anytype, gpa: std.mem.Allocator, io: std.Io, pid: i32, now: i64) void {
    if (!stop.native_supported) return;
    const home = @import("job_registry.zig").home;
    if (home.len == 0 or preview.grace == 0 or job.pinned or job.stopped_idle or pid <= 1 or now < job.preview_probe_after_ms) return;
    job.preview_probe_after_ms = now + preview.poll_ms;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const unixMs = @import("util.zig").unixMs;
    const snapshot = preview.read(io, a, home) orelse return forgetPreview(job);
    const wall = unixMs(io);
    // A publisher that refreshes the file is clocked on its mtime; the app,
    // which writes only when a tab changes, on its recorded zero times.
    const fresh = snapshot.hasExplicitZero() and snapshot.isFresh(job.started_ms, wall);
    if (!fresh) _ = job.preview_grace.observe(null, preview.grace);
    if (!fresh and !snapshot.hasZeroRecord(job.started_ms, wall)) return forgetPreview(job);
    const expected_start = job.start_id;
    if (expected_start == 0) return;
    pool.mutex.unlock(io);
    const ports = @import("job_registry.zig").checkedListenPorts(gpa, io, a, pid);
    pool.mutex.lockUncancelable(io);
    if (job.kill_requested or job.detach or job.exit_cleanup or job.pinned) return;
    const confirmed = preview.read(io, a, home);
    const checked = unixMs(io);
    const empty = if (confirmed) |latest| observation: {
        if (!latest.isFresh(job.started_ms, checked)) break :observation null;
        const listeners = ports orelse break :observation null;
        if (!latest.allListenersEmpty(listeners)) break :observation null;
        break :observation preview.Empty{ .timestamp = latest.modified_ms, .listeners = std.hash.Wyhash.hash(0, listeners) };
    } else null;
    const refreshed = job.preview_grace.observe(empty, preview.grace);
    const settled = job.preview_zero.observe(previewZero(confirmed, ports, job.pinned, job.started_ms, checked), checked, preview.grace);
    if (!refreshed and !settled) return;
    if (!stop.terminatePreview(pid, expected_start, stop.Native{ .io = io })) return;
    job.stopped_idle = true;
}

fn forgetPreview(job: anytype) void {
    _ = job.preview_grace.observe(null, preview.grace);
    _ = job.preview_zero.observe(null, 0, preview.grace);
}

/// One poll's recorded-zero evidence (ADR 0379), or null to keep the job:
/// pinned, listeners unverifiable, or a snapshot that does not vouch for
/// every listening port.
pub fn previewZero(snapshot: ?preview.Snapshot, listeners: ?[]const u8, pinned: bool, started_ms: i64, now_ms: i64) ?preview.Zero {
    if (pinned) return null;
    const latest = snapshot orelse return null;
    const ports = listeners orelse return null;
    const since = latest.zeroSince(ports, started_ms, now_ms) orelse return null;
    return .{ .since = since, .listeners = std.hash.Wyhash.hash(0, ports) };
}

/// Called with the pool locked; returns locked. The bounded subprocess runs
/// outside the mutex, then activity, pinning and shutdown are checked again.
pub fn checkIdle(pool: anytype, job: anytype, gpa: std.mem.Allocator, io: std.Io, pid: i32, now: i64) void {
    if (job.stopped_idle or now < job.browser_probe_after_ms) return;
    job.browser_probe_after_ms = now + retry_ms;
    const activity = job.activity_revision;
    pool.mutex.unlock(io);
    const result = probe(gpa, io, pid);
    pool.mutex.lockUncancelable(io);
    const idle_ms: u64 = @intCast(@max(now - job.last_active_ms, 0));
    const still_idle = idle.verdictUnder(.{ .warn_ms = 0, .stop_ms = idle.policy.stop_ms }, idle_ms, job.idle_warned, job.pinned) == .stop;
    if (!job.kill_requested and !job.detach and !job.exit_cleanup and mayStop(result, job.pinned, activity, job.activity_revision, still_idle)) {
        job.kill_requested = true;
        job.stopped_idle = true;
    }
}

test "browser guard closed inventory allows ordinary idle jobs only" {
    try std.testing.expectEqual(Probe.closed, classify(true, false, "p12\nf1\ntREG\nf2\ntFIFO\n", ""));
    try std.testing.expect(mayStop(.closed, false, 1, 1, true));
    try std.testing.expect(!mayStop(.closed, true, 1, 1, true));
    try std.testing.expect(!mayStop(.closed, false, 1, 2, true));
    try std.testing.expect(!mayStop(.closed, false, 1, 1, false));
}

test "browser guard listeners and unknown never imply closed tabs" {
    try std.testing.expectEqual(Probe.listening, classify(true, false, "p12\nf4\ntIPv6\n", ""));
    try std.testing.expect(!mayStop(.listening, false, 1, 1, true));
    try std.testing.expect(!mayStop(.unknown, false, 1, 1, true));
}

test "browser guard failures and incomplete inventory fail closed" {
    for ([_]Probe{
        classify(false, false, "p12\ntREG\n", ""),
        classify(true, true, "p12\ntREG\n", ""),
        classify(true, false, "p12\ntREG\n", "permission denied"),
        classify(true, false, "", ""),
        classify(true, false, "p12\n", ""),
        classify(true, false, "p12\ntREG\np13\n", ""),
        classify(true, false, "p12\np13\ntREG\n", ""),
        classify(true, false, "p12\ntUNKNOWN\n", ""),
    }) |result| try std.testing.expectEqual(Probe.unknown, result);
}

test "browser guard exit handoff failure preserves draining without kill" {
    for ([_]Probe{ .listening, .unknown }) |result| {
        try std.testing.expectEqual(ExitAction.drain, exitAction(result, false, false));
        try std.testing.expectEqual(ExitAction.detach, exitAction(result, false, true));
    }
    try std.testing.expectEqual(ExitAction.drain, exitAction(.closed, true, false));
    try std.testing.expectEqual(ExitAction.detach, exitAction(.closed, true, true));
    try std.testing.expectEqual(ExitAction.stop, exitAction(.closed, false, false));
}

test "browser guard tracks same millisecond reads and pin changes" {
    var job = struct { last_active_ms: i64 = 42, activity_revision: i64 = 0 }{};
    const before = job.activity_revision;
    touch(&job, 42);
    try std.testing.expect(!mayStop(.closed, false, before, job.activity_revision, true));
}
