//! Background worker completion, including cancellation before admission.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sub = @import("subagent.zig");
const run_mod = @import("subagent_run.zig");
const activity = @import("acp_v2_activity.zig");
const ledger = @import("subagent_ledger.zig");
const vision = @import("vision_ask.zig");

pub fn pump(job: *sub.AgentJob, gpa: Allocator, io: Io) void {
    const t0: Io.Timestamp = .now(io, .awake);
    var ctx = job.ctx;
    ctx.subagent_feedback = &job.feedback;
    const cancelled = if (job.feedback.acp_child) |h| activity.interrupted(io, h, false) else false;
    var run = if (!cancelled and job.dependency_failed) failDependency(job, gpa) else (if (cancelled) error.Interrupted else run_mod.runSubTracked(ctx, "subagent", job.label, job.prompt, job.sys_override, job.niche, job.isolation, job.isolation_fallback, job.pin, job.effort, &job.changes)) catch |err| blk: {
        job.feedback.acp_reason.fromFailure(err, null, 0);
        var out = run_mod.startFailure(gpa, err);
        if (job.feedback.acp_child != null and (err == error.Interrupted or err == error.Canceled)) out.cancelled = true;
        break :blk sub.SubRun{ .output = out, .usage = .{ .duration_ms = @intCast(@max(0, t0.untilNow(io, .awake).toMilliseconds())) } };
    };
    const undelivered = job.feedback.close(io);
    if (undelivered > 0) {
        if (!run.output.is_error) job.feedback.acp_reason.fromText("queued feedback was not delivered before the worker stopped");
        if (std.fmt.allocPrint(gpa, "{s}\n\n[{d} queued feedback message(s) were not delivered before the agent stopped.]", .{ run.output.text, undelivered })) |text| {
            gpa.free(run.output.text);
            run.output.text = text;
        } else |_| {}
        run.output.is_error = true;
    }
    const registry = &sub.g_agent_jobs;
    registry.mutex.lockUncancelable(io);
    const original_len = run.output.text.len;
    job.result = vision.flagText(gpa, run.output.text, job.ask);
    if (job.result.len == original_len and !run.output.is_error) job.handoff_stamp = run.handoff_stamp;
    job.is_error = run.output.is_error or run.output.cancelled;
    job.usage = run.usage;
    if (finishActivity(io, job, run.output.cancelled) and !run.output.cancelled) {
        gpa.free(job.result);
        job.result = run_mod.subagentFailure(gpa, job.feedback.subId(), error.Interrupted, null, 0).text;
        job.is_error = true;
        job.handoff_stamp = null;
    }
    job.done = true;
    const retained_state = job.ctx.retained_worker;
    job.ctx.retained_worker = null;
    job.ctx.fork_source = null;
    registry.active -= 1;
    @import("worker_events.zig").completedLocked(registry, job, io);
    registry.mutex.unlock(io);
    if (retained_state) |state| state.deinit(gpa, io);
    if (job.owned) |owned| owned.releaseHistory();
    ledger.finish(gpa, io, job.id, job.is_error, job.result, job.usage);
    sub.admitNext(gpa, io);
}

fn failDependency(job: *sub.AgentJob, gpa: Allocator) sub.SubRun {
    const reason = "subagent not started: a required sibling failed or was cancelled";
    job.feedback.acp_reason.fromText(reason);
    return .{ .output = .{ .is_error = true, .text = gpa.dupe(u8, reason) catch &.{} }, .usage = .{} };
}

fn finishActivity(io: Io, job: *sub.AgentJob, cancelled: bool) bool {
    const handle = job.feedback.acp_child orelse return false;
    const outcome = if (cancelled) "cancelled" else if (job.is_error) "failed" else "completed";
    const reason = if (job.is_error or cancelled) job.feedback.acp_reason.why() else null;
    // Keep the immutable token until reaping for first-ready provenance; the
    // activity registry itself retires the live writer exactly once here.
    return activity.settleChild(io, handle, outcome, if (job.is_error or cancelled) null else job.result, reason);
}

/// Reaping can drop a never-admitted job; retire its announced child too.
pub fn retireUnadmitted(io: Io, job: *sub.AgentJob) void {
    if (job.done) return;
    job.feedback.acp_reason.fromFailure(error.Interrupted, null, 0);
    _ = finishActivity(io, job, true);
}

/// Call only after cancelChild has released its activity lock and accepted
/// this child ID. It retires an unadmitted job without waiting for capacity.
/// The registry lock makes this race exactly once with admission and reaping.
pub fn cancelQueued(io: Io, child_id: []const u8) bool {
    const registry = &sub.g_agent_jobs;
    var wake: ?Allocator = null;
    defer if (wake) |gpa| sub.admitNext(gpa, io);
    registry.mutex.lockUncancelable(io);
    defer registry.mutex.unlock(io);
    for (registry.list.items) |job| {
        if (job.done or job.admitted or !std.mem.eql(u8, job.feedback.subId(), child_id)) continue;
        const handle = job.feedback.acp_child orelse continue;
        if (!activity.interrupted(io, handle, false)) return false;
        const gpa = job.ctx.gpa;
        _ = job.feedback.close(io);
        job.feedback.acp_reason.fromFailure(error.Interrupted, null, 0);
        const out = run_mod.subagentFailure(gpa, child_id, error.Interrupted, null, 0);
        job.result = vision.flagText(gpa, out.text, job.ask);
        job.is_error = true;
        _ = finishActivity(io, job, true);
        if (job.ctx.retained_worker) |state| state.deinit(gpa, io);
        job.ctx.retained_worker = null;
        job.ctx.fork_source = null;
        if (job.owned) |owned| owned.releaseHistory();
        ledger.finish(gpa, io, job.id, true, job.result, job.usage);
        job.done = true;
        wake = gpa; // A queued writer or prerequisite no longer blocks later jobs.
        @import("worker_events.zig").completedLocked(registry, job, io);
        return true;
    }
    return false;
}
