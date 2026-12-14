//! Root foreground bash wait (#620 / grok-build auto-background), split out
//! of jobs.zig (600-line cap): wait for the job, or promote it to the
//! background at the bound, or kill it on Esc.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const jobs = @import("jobs.zig");
const Job = jobs.Job;
const g_jobs = &jobs.g_jobs;
const nowMs = jobs.nowMs;
const jobKill = jobs.jobKill;
const job_wait = @import("job_wait.zig");
const job_notify = @import("job_notify.zig");
const browser_guard = @import("job_browser_guard.zig");
const tool_pulse = @import("tool_pulse.zig");
const Agent = @import("agent.zig").Agent;

/// Outcome of a root foreground wait (#620 / grok-build auto-background).
pub const FgDone = struct { exit_code: ?u8, killed: bool, output: []u8, dropped: bool };
pub const FgPartial = struct { id: u64, output: []u8, dropped: bool };
pub const FgWait = union(enum) { done: FgDone, running: FgPartial, cancelled: FgPartial };

fn takeUnread(gpa: Allocator, job: *Job) error{OutOfMemory}!struct { []u8, bool } {
    job.stream = null;
    job.stream_ctx = null;
    const out = try gpa.dupe(u8, job.buf.items[job.cursor..]);
    @import("job_ring.zig").consumeUnread(gpa, &job.buf, &job.cursor);
    const dropped = job.dropped;
    job.dropped = false;
    return .{ out, dropped };
}

pub fn waitForeground(gpa: Allocator, io: Io, id: u64, wait_ms: u64) !FgWait {
    const deadline = if (wait_ms == 0) job_wait.wait_cap_ms else @min(wait_ms, job_wait.wait_cap_ms);
    var waited: u64 = 0;
    var still = tool_pulse.Pulse{};
    while (true) {
        g_jobs.mutex.lockUncancelable(io);
        const job = g_jobs.find(id) orelse {
            g_jobs.mutex.unlock(io);
            return error.NoSuchJob;
        };
        browser_guard.touch(job, nowMs(io)); // the foreground wait is activity (#199)
        if (job.done) {
            const pair = takeUnread(gpa, job) catch {
                g_jobs.mutex.unlock(io);
                return error.OutOfMemory;
            };
            job_notify.dismiss(io, id);
            const result: FgWait = .{ .done = .{ .exit_code = job.exit_code, .killed = job.killed, .output = pair[0], .dropped = pair[1] } };
            g_jobs.mutex.unlock(io);
            return result;
        }
        // A follow-up may predate the job (e.g. waiting for permission).
        // Give a fast command the normal initial ramp to finish before
        // turning its result into a second, unsolicited background turn.
        const yield_to_input = waited >= 100 and job_wait.followup_pending.load(.acquire);
        if (job_wait.shouldPromote(waited >= deadline, yield_to_input)) {
            const pair = takeUnread(gpa, job) catch {
                g_jobs.mutex.unlock(io);
                return error.OutOfMemory;
            };
            job.quiet = false; // completion should now notify (#620)
            const result: FgWait = .{ .running = .{ .id = id, .output = pair[0], .dropped = pair[1] } };
            g_jobs.mutex.unlock(io);
            return result;
        }
        g_jobs.mutex.unlock(io);
        if (Agent.esc_cancel.load(.acquire)) {
            if (jobKill(gpa, io, id)) |out| gpa.free(out.text) else |_| {}
            g_jobs.mutex.lockUncancelable(io);
            if (g_jobs.find(id)) |j| {
                const pair = takeUnread(gpa, j) catch {
                    g_jobs.mutex.unlock(io);
                    return error.OutOfMemory;
                };
                g_jobs.mutex.unlock(io);
                return .{ .cancelled = .{ .id = id, .output = pair[0], .dropped = pair[1] } };
            }
            g_jobs.mutex.unlock(io);
            return .{ .cancelled = .{ .id = id, .output = try gpa.dupe(u8, ""), .dropped = false } };
        }
        const step = pollStepMs(waited, deadline);
        const t0 = nowMs(io);
        waitJobDone(io, job, step) catch {
            waited = deadline; // canceled: promote now, as the old sleep did
            continue;
        };
        const dt = nowMs(io) - t0;
        waited += if (dt <= 0) 1 else @intCast(dt);
        if (still.due(waited)) {
            var ebuf: [16]u8 = undefined;
            tool_pulse.emitNotice(io, "· bash still running · {s}", .{tool_pulse.formatElapsed(&ebuf, waited)});
        }
    }
}

/// Adaptive foreground poll ramp: five 1ms ticks + 10ms + 20ms + 65ms = 100ms,
/// then 100ms ticks. Fast commands return without a 100ms floor; 100ms
/// deadlines and pulse boundaries stay aligned. Waiters also wake as soon as
/// the job's pump marks it done.
pub fn pollStepMs(waited: u64, deadline: u64) u64 {
    const base: u64 = if (waited < 5)
        1
    else if (waited < 15)
        10
    else if (waited < 35)
        20
    else if (waited < 100)
        100 - waited
    else
        100;
    const rel = deadline -| waited;
    return if (rel > 0 and rel < base) rel else base;
}

/// Sleep up to `cap_ms`, waking early when any job's pump sets `done`
/// (`finish` broadcasts `progress` under the same mutex, so a completion
/// between the check and the wait cannot be missed). Portable: no pidfd, which
/// would stay readable while a zombie leader's pipes are still held open.
fn waitJobDone(io: Io, job: *Job, cap_ms: u64) error{Canceled}!void {
    g_jobs.mutex.lockUncancelable(io);
    defer g_jobs.mutex.unlock(io);
    if (job.done) return;
    const timeout: Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(@intCast(@max(cap_ms, 1))), .clock = .awake },
    };
    g_jobs.progress.waitTimeout(io, &g_jobs.mutex, timeout) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
}

test "pollStepMs ramps 1 -> 10 -> 20 -> 65 to 100ms and respects shorter deadlines" {
    var w: u64 = 0;
    const steps = [_]u64{ 1, 1, 1, 1, 1, 10, 20, 65, 100, 100 };
    for (steps) |expected| {
        const s = pollStepMs(w, 1_000);
        try std.testing.expectEqual(expected, s);
        w += s;
    }
    try std.testing.expectEqual(@as(u64, 300), w);
    try std.testing.expectEqual(@as(u64, 1), pollStepMs(0, 1_000));
    try std.testing.expectEqual(@as(u64, 1), pollStepMs(4, 1_000));
    try std.testing.expectEqual(@as(u64, 10), pollStepMs(5, 1_000));
    try std.testing.expectEqual(@as(u64, 12), pollStepMs(200, 212));
}
