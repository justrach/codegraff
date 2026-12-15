//! The parent can finish a tool batch while its detached children still run.
//! Hold write claims until the actual child finishes, under the job registry
//! mutex. Never take a RunBudget model-call permit on behalf of a worker.
const std = @import("std");
const subagent = @import("subagent.zig");
const spawn = @import("subagent_spawn.zig");
const Claim = @import("subagent_writes.zig").Claim;
const ToolCtx = @import("tools.zig").ToolCtx;
const jobs = &subagent.g_agent_jobs;

pub const Slots = [spawn.max_live]?Claim;
pub const empty: Slots = @splat(null);

pub fn width(ctx: ToolCtx) u32 {
    if (ctx.run_budget) |budget| return std.math.clamp(budget.max_concurrency, 1, spawn.max_live);
    return spawn.max_live;
}

fn foregroundCount(reg: *const subagent.AgentJobs) u32 {
    var n: u32 = 0;
    for (reg.foreground) |slot| n += @intFromBool(slot != null);
    return n;
}

/// Count accepted jobs, not just the ones that have entered the pump. A
/// batch of colliding detached writers cannot create an unbounded queue.
pub fn outstandingLocked(reg: *const subagent.AgentJobs) u32 {
    var n = reg.active + foregroundCount(reg);
    for (reg.list.items) |j| if (!j.admitted and !j.done) {
        n += 1;
    };
    return n;
}

pub fn outstanding(io: std.Io) u32 {
    jobs.mutex.lockUncancelable(io);
    defer jobs.mutex.unlock(io);
    return outstandingLocked(jobs);
}

/// Earlier queued claims have priority too. A -> A+B -> B cannot invert
/// the second edge even if the middle job has not yet started.
pub fn blocked(reg: *const subagent.AgentJobs, claim: Claim, prior: []const *subagent.AgentJob) bool {
    if (!claim.writer) return false;
    for (reg.foreground) |slot| if (slot) |other| {
        if (claim.conflicts(other)) return true;
    };
    for (prior) |other| if (!other.done and claim.conflicts(other.claim)) return true;
    return false;
}

/// Only the batch launcher supplies job IDs, after resolving earlier labels.
/// A receipt is not a success. A missing or failed source retires the dependent
/// through its ordinary pump without ever entering the worker runner.
fn prerequisites(reg: *subagent.AgentJobs, job: *subagent.AgentJob) enum { waiting, failed, ready } {
    var waiting = false;
    for (job.prerequisites) |id| {
        const source = reg.find(id) orelse return .failed;
        if (!source.done) waiting = true else if (source.is_error) return .failed;
    }
    return if (waiting) .waiting else .ready;
}

pub fn admitOneLocked(reg: *subagent.AgentJobs) ?*subagent.AgentJob {
    const running = reg.active + foregroundCount(reg);
    if (running >= subagent.max_concurrent_background_agents) return null;
    for (reg.list.items, 0..) |j, i| {
        if (j.admitted or j.done or running >= j.width) continue;
        switch (prerequisites(reg, j)) {
            .waiting => continue,
            .failed => j.dependency_failed = true,
            .ready => if (blocked(reg, j.claim, reg.list.items[0..i])) continue,
        }
        j.admitted = true;
        reg.active += 1;
        return j;
    }
    return null;
}

/// Only foreground callers wait. Background registration returns a handle
/// immediately, and the releasing worker wakes the next eligible pump.
pub fn acquire(ctx: ToolCtx, claim: Claim) !usize {
    var waited = false;
    const child = if (ctx.subagent_feedback) |inbox| inbox.acp_child else null;
    while (true) {
        if (@import("agent_interrupt.zig").interrupted(ctx.io, child)) return error.Interrupted;
        jobs.mutex.lockUncancelable(ctx.io);
        if (jobs.active + foregroundCount(jobs) < width(ctx) and !blocked(jobs, claim, jobs.list.items)) {
            for (&jobs.foreground, 0..) |*slot, i| {
                if (slot.* != null) continue;
                slot.* = claim;
                jobs.mutex.unlock(ctx.io);
                return i;
            }
            unreachable;
        }
        jobs.mutex.unlock(ctx.io);
        if (!waited) {
            if (ctx.tracer) |tr| tr.note("subagent_schedule", "waiting for worker slot or shared write claim");
            waited = true;
        }
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
}

pub fn release(ctx: ToolCtx, slot: usize) void {
    jobs.mutex.lockUncancelable(ctx.io);
    jobs.foreground[slot] = null;
    jobs.mutex.unlock(ctx.io);
    subagent.admitNext(ctx.gpa, ctx.io);
}
