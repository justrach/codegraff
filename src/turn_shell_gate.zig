//! #2031: explicit completion gate for pending finite shell jobs of the turn.
//!
//! When a root turn starts (or observes) a finite background shell job and the
//! model calls `attempt_completion` before that job's result has reached the
//! model, defer completion without publishing final text, wait until a pending
//! finite job finishes (honouring cancellation and user follow-ups, and never
//! blocking on persistent servers), and let the next turn step deliver the
//! job's exit notice before completion can succeed.

const std = @import("std");
const Io = std.Io;

const main_mod = @import("main.zig");
const Agent = @import("agent.zig").Agent;
const jobs = @import("jobs.zig");
const job_notify = @import("job_notify.zig");
const job_registry = @import("job_registry.zig");
const job_wait = @import("job_wait.zig");
const run_idle = @import("run_idle.zig");
const agent_interrupt = @import("agent_interrupt.zig");
const cancel_source = @import("cancel_source.zig");
const terminal = @import("term.zig");
const tty = terminal.tty;

const cap: usize = 16;
const poll_ms: u64 = 50;
const server_probe_interval_ms: u64 = 1000;
const yield_wait_ms = std.time.ms_per_min;
const max_quiet_yields = 3;

/// Fixed-capacity set of finite background shell job IDs launched or observed
/// running during the current root turn. Zero heap allocation.
pub const TurnJobs = struct {
    ids: [cap]u64 = @splat(0),
    len: usize = 0,
    wait_on_yield: bool = false,
    quiet_yields: u8 = 0,

    pub fn reset(self: *TurnJobs) void {
        self.len = 0;
        self.quiet_yields = 0;
    }

    pub fn add(self: *TurnJobs, id: u64) void {
        if (id == 0) return;
        for (self.ids[0..self.len]) |existing| if (existing == id) return;
        self.quiet_yields = 0;
        if (self.len == cap) {
            std.mem.copyForwards(u64, self.ids[0 .. cap - 1], self.ids[1..cap]);
            self.ids[cap - 1] = id;
            return;
        }
        self.ids[self.len] = id;
        self.len += 1;
    }
};

const Candidate = struct {
    id: u64,
    group_pid: i32,
};

const Status = union(enum) {
    none,
    ready: u64,
    running: u64,
};

pub fn pendingJobId(job: *const jobs.Job) ?u64 {
    if (job.done or job.persistent or job.pinned or job.detach or run_idle.isStandaloneSleep(job.cmd)) return null;
    return job.id;
}

/// Fast lock-only check for live argument streaming suppression: true when at
/// least one tracked turn shell job is still an active finite job or has an
/// undelivered completion notice.
pub fn hasPending(self: *const Agent) bool {
    if (self.sub or self.review_mode or self.pending_turn_shell_jobs.len == 0) return false;
    const io = self.io;
    jobs.g_jobs.mutex.lockUncancelable(io);
    defer jobs.g_jobs.mutex.unlock(io);
    for (self.pending_turn_shell_jobs.ids[0..self.pending_turn_shell_jobs.len]) |id| {
        const job = jobs.g_jobs.find(id) orelse continue;
        if (job.persistent or job.pinned or job.detach or run_idle.isStandaloneSleep(job.cmd)) continue;
        if (!job.done or job_notify.hasPendingId(io, id)) return true;
    }
    return false;
}

fn inspect(self: *const Agent, probe_servers: bool) Status {
    const io = self.io;
    var live: [cap]Candidate = undefined;
    var live_len: usize = 0;
    {
        // Lock order matches jobs.zig and job_notify.zig: g_jobs -> job_notify.
        jobs.g_jobs.mutex.lockUncancelable(io);
        defer jobs.g_jobs.mutex.unlock(io);
        for (self.pending_turn_shell_jobs.ids[0..self.pending_turn_shell_jobs.len]) |id| {
            const job = jobs.g_jobs.find(id) orelse continue;
            if (job.persistent or job.pinned or job.detach or run_idle.isStandaloneSleep(job.cmd)) continue;
            if (job.done) {
                if (job_notify.hasPendingId(io, id)) return .{ .ready = id };
                continue;
            }
            live[live_len] = .{ .id = id, .group_pid = job.group_pid };
            live_len += 1;
        }
    }
    if (live_len == 0) return .none;
    if (!probe_servers) return .{ .running = live[0].id };
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    for (live[0..live_len]) |c| {
        if (c.group_pid != 0 and job_registry.listenPorts(self.gpa, io, a, c.group_pid).len > 0) continue;
        return .{ .running = c.id };
    }
    return .none;
}

/// Defer `attempt_completion` while a finite shell job started in this turn is
/// still running or has an undelivered exit notice. Waits until a pending job
/// exits (or a cancel/follow-up arrives), returning the deferral tool error so
/// `turn_inbox.deliver` injects the job output before the next model request.
pub fn deferIfPending(self: *Agent) error{ Interrupted, OutOfMemory }!?[]const u8 {
    return waitForJob(self, .completion);
}

/// A one-shot runner can opt into waiting when yield_turn would strand work.
/// Leave the exit notice for the next step, including exits during generation.
pub fn deferYieldIfPending(self: *Agent) error{ Interrupted, OutOfMemory }!?[]const u8 {
    if (!self.pending_turn_shell_jobs.wait_on_yield or self.text_only or self.completed != null) return null;
    return waitForJob(self, .handoff);
}

fn waitForJob(self: *Agent, boundary: enum { completion, handoff }) error{ Interrupted, OutOfMemory }!?[]const u8 {
    if (self.sub or self.review_mode or self.pending_turn_shell_jobs.len == 0) return null;
    if (!@import("agent_empty_completion.zig").PendingWork.canRequest(self)) return null;
    if (agent_interrupt.turnInterrupted(self)) return error.Interrupted;

    const watch_tty = self.in != null and main_mod.use_color and !main_mod.json_mode;
    const orig_tio: ?tty.RawState = if (watch_tty) Agent.rawNonblockStdin() else null;
    defer if (orig_tio) |o| tty.restore(o);

    var waited_ms: u64 = 0;
    var first_check = true;
    while (true) {
        if (agent_interrupt.turnInterrupted(self)) return error.Interrupted;
        if (orig_tio != null and Agent.escPressed(true)) {
            cancel_source.cancelFromStdin();
            return error.Interrupted;
        }
        if (job_wait.followup_pending.load(.acquire)) {
            if (boundary == .handoff) return null;
            return try std.fmt.allocPrint(
                self.arena,
                "completion deferred: a user follow-up arrived while a finite background shell job was still running.",
                .{},
            );
        }
        const probe_servers = first_check or (waited_ms > 0 and waited_ms % server_probe_interval_ms == 0);
        first_check = false;
        switch (inspect(self, probe_servers)) {
            .none => return null,
            .ready => |id| {
                self.pending_turn_shell_jobs.quiet_yields = 0;
                if (boundary == .handoff) return try std.fmt.allocPrint(
                    self.arena,
                    "Background job {d} finished. Review the result below and continue the task.",
                    .{id},
                );
                if (self.tracer) |tr| tr.note("attempt_completion", "deferred until pending finite shell job finished (#2031)");
                return try std.fmt.allocPrint(
                    self.arena,
                    "completion deferred: finite shell job {d} finished and its result is ready below. Review the delivered output before calling attempt_completion.",
                    .{id},
                );
            },
            .running => |id| {
                if (boundary == .handoff) {
                    if (self.pending_turn_shell_jobs.quiet_yields >= max_quiet_yields) return null;
                    if (waited_ms >= yield_wait_ms) {
                        self.pending_turn_shell_jobs.quiet_yields += 1;
                        return try std.fmt.allocPrint(
                            self.arena,
                            "Background job {d} is still running. Check it with shell action=output and a positive wait_ms.",
                            .{id},
                        );
                    }
                }
                self.io.sleep(.fromMilliseconds(poll_ms), .awake) catch return error.Interrupted;
                waited_ms += poll_ms;
            },
        }
    }
}

fn fixture(a: std.mem.Allocator) Agent {
    return .{
        .gpa = std.testing.allocator,
        .arena = a,
        .io = std.testing.io,
        .client = undefined,
        .provider = .{ .id = "openai", .kind = .openai, .auth = .bearer, .url = "", .api_key = "", .model = "gpt-5", .context = 100_000 },
        .messages = .init(a),
        .sub = false,
        .label = "test",
        .out = null,
    };
}

test "#2031 TurnJobs deduplicates, bounds, and resets" {
    var t: TurnJobs = .{};
    t.add(0);
    try std.testing.expectEqual(@as(usize, 0), t.len);
    t.add(10);
    t.add(10);
    t.add(20);
    try std.testing.expectEqual(@as(usize, 2), t.len);
    try std.testing.expectEqual(@as(u64, 10), t.ids[0]);
    try std.testing.expectEqual(@as(u64, 20), t.ids[1]);
    t.reset();
    try std.testing.expectEqual(@as(usize, 0), t.len);
}

test "#2031 deferIfPending waits for a finite shell job, then lets completion pass once delivered" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    jobs.g_jobs = .{};
    defer jobs.jobsReap(gpa, io);
    job_notify.resetForTest(io);
    defer job_notify.resetForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent = fixture(arena_state.allocator());

    const job = try jobs.spawnJob(gpa, io, "sleep 0.2; echo finite-ok-2031");
    agent.pending_turn_shell_jobs.add(job.id);
    try std.testing.expect(hasPending(&agent));

    // Must wait until the job finishes and return a deferral message without
    // consuming the notice that turn_inbox.deliver will inject.
    const deferred = (try deferIfPending(&agent)).?;
    try std.testing.expect(std.mem.indexOf(u8, deferred, "completion deferred") != null);
    try std.testing.expect(job_notify.hasPendingId(io, job.id));

    // Once job_notify delivers the exit notice, completion is allowed.
    var wake_buf: [4096]u8 = undefined;
    const wake = job_notify.takeWake(io, &wake_buf).?;
    try std.testing.expect(std.mem.indexOf(u8, wake, "finite-ok-2031") != null);
    try std.testing.expect(!hasPending(&agent));
    try std.testing.expect((try deferIfPending(&agent)) == null);
}

test "deferYieldIfPending is opt-in and leaves the exit notice for the next step" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    jobs.g_jobs = .{};
    defer jobs.jobsReap(gpa, io);
    job_notify.resetForTest(io);
    defer job_notify.resetForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent = fixture(arena_state.allocator());
    const job = try jobs.spawnJob(gpa, io, "sleep 0.2; echo job-output");
    const tracked = &agent.pending_turn_shell_jobs;
    tracked.add(job.id);
    try std.testing.expect((try deferYieldIfPending(&agent)) == null);
    tracked.wait_on_yield = true;
    tracked.reset();
    try std.testing.expect((try deferYieldIfPending(&agent)) == null);
    tracked.add(job.id);
    const notice = (try deferYieldIfPending(&agent)).?;
    try std.testing.expect(std.mem.indexOf(u8, notice, "finished") != null);
    try std.testing.expect(job_notify.hasPendingId(io, job.id));
    // A queued exit also wins over the limit on repeated quiet waits.
    tracked.quiet_yields = max_quiet_yields;
    try std.testing.expect((try deferYieldIfPending(&agent)) != null);
    try std.testing.expectEqual(@as(u8, 0), tracked.quiet_yields);
    var buf: [4096]u8 = undefined;
    const wake = job_notify.takeWake(io, &buf).?;
    try std.testing.expect(std.mem.indexOf(u8, wake, "job-output") != null);
    try std.testing.expect((try deferYieldIfPending(&agent)) == null);
}

test "#2031 deferIfPending does not block on persistent jobs or standalone sleep" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    jobs.g_jobs = .{};
    defer jobs.jobsReap(gpa, io);
    job_notify.resetForTest(io);
    defer job_notify.resetForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent = fixture(arena_state.allocator());

    const server_job = try jobs.spawnJobOpts(gpa, io, "sleep 30", .{ .persistent = true });
    agent.pending_turn_shell_jobs.add(server_job.id);
    try std.testing.expect(!hasPending(&agent));
    try std.testing.expect((try deferIfPending(&agent)) == null);

    const sleep_job = try jobs.spawnJob(gpa, io, "sleep 30");
    agent.pending_turn_shell_jobs.add(sleep_job.id);
    try std.testing.expect(!hasPending(&agent));
    try std.testing.expect((try deferIfPending(&agent)) == null);
    agent.pending_turn_shell_jobs.wait_on_yield = true;
    try std.testing.expect((try deferYieldIfPending(&agent)) == null);
}

test "#2031 deferIfPending honours cancellation while a finite job is running" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    jobs.g_jobs = .{};
    defer jobs.jobsReap(gpa, io);
    job_notify.resetForTest(io);
    defer job_notify.resetForTest(io);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var agent = fixture(arena_state.allocator());

    const job = try jobs.spawnJob(gpa, io, "sleep 30; echo never");
    agent.pending_turn_shell_jobs.add(job.id);
    agent.pending_turn_shell_jobs.wait_on_yield = true;
    agent.pending_turn_shell_jobs.quiet_yields = max_quiet_yields;
    try std.testing.expect((try deferYieldIfPending(&agent)) == null);
    const saved_cancel = Agent.esc_cancel.swap(true, .acq_rel);
    defer Agent.esc_cancel.store(saved_cancel, .release);
    try std.testing.expectError(error.Interrupted, deferIfPending(&agent));
    try std.testing.expectError(error.Interrupted, deferYieldIfPending(&agent));
}
