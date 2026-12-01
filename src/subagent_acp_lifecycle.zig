//! ACP v2 identity and finalization around the ordinary worker runner.
//! Background jobs announce at registration and their pump owns the final;
//! foreground workers own their association here, including preflight exits.
const std = @import("std");
const tools = @import("tools.zig");
const activity = @import("acp_v2_activity.zig");
const Reason = @import("subagent_reason.zig").Reason;
const cards = @import("cards.zig");

pub const Lifecycle = struct {
    ordinal: u32,
    id_buf: [40]u8 = undefined,
    id_len: usize = 0,
    handle: ?activity.Handle = null,
    state: []const u8 = "failed",
    reason: Reason = Reason.unfinished(),
    report: ?[]u8 = null,

    pub fn init(ctx: tools.ToolCtx, kind: []const u8, label: []const u8, task: []const u8, cwd: ?[]const u8) Lifecycle {
        const preset = if (ctx.subagent_feedback) |fb| (if (fb.subId().len > 0) fb else null) else null;
        var self: Lifecycle = .{ .ordinal = if (preset) |fb| fb.ordinal else cards.g_subagent_seq.fetchAdd(1, .monotonic) };
        var buf: [40]u8 = undefined;
        const child_id = if (preset) |fb| fb.subId() else cards.subagentId(&buf, self.ordinal, label, task);
        self.id_len = @min(child_id.len, self.id_buf.len);
        @memcpy(self.id_buf[0..self.id_len], child_id[0..self.id_len]);
        if (ctx.depth == 0 and !ctx.from_sub and std.mem.eql(u8, kind, "subagent")) {
            self.handle = if (ctx.subagent_feedback) |fb| fb.acp_child else activity.announceChild(ctx.io, self.id(), label, task, ctx.parent_tool_call_id, cwd, false);
        }
        return self;
    }

    pub fn id(self: *const Lifecycle) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn interrupted(self: *const Lifecycle, ctx: tools.ToolCtx) bool {
        if (self.handle) |handle| if (activity.interrupted(ctx.io, handle, @import("agent.zig").Agent.esc_cancel.load(.acquire))) return true;
        return ctx.worker_handoff != null and handoffInterrupted(ctx);
    }

    pub fn start(self: *Lifecycle, ctx: tools.ToolCtx, task: []const u8, local: *@import("subagent_feedback.zig").Inbox) void {
        if (self.handle) |handle| {
            if (ctx.subagent_feedback == null) local.acp_child = handle;
            activity.childStart(ctx.io, handle, task);
        }
    }

    pub fn fail(self: *Lifecycle, err: anyerror) void {
        self.state = if (err == error.Interrupted or err == error.Canceled) "cancelled" else "failed";
        self.reason.fromFailure(err, null, 0);
    }

    /// The runner's arena dies before its caller finalizes this association.
    pub fn setReport(self: *Lifecycle, ctx: tools.ToolCtx, text: []const u8) void {
        if (self.handle == null or ctx.subagent_feedback != null) return;
        self.report = ctx.gpa.dupe(u8, text) catch null;
    }

    pub fn finish(self: *Lifecycle, ctx: tools.ToolCtx) bool {
        defer if (self.report) |report| ctx.gpa.free(report);
        if (ctx.subagent_feedback) |fb| {
            if (self.handle != null) fb.acp_reason = self.reason;
        } else if (self.handle) |handle| {
            return activity.settleChild(ctx.io, handle, self.state, if (std.mem.eql(u8, self.state, "completed")) self.report else null, self.reason.why());
        }
        return false;
    }
};

/// Once a detached v2 handoff is committed, a later foreground cancel or
/// follow-up belongs to the root, not the already-registered consumer.
pub fn handoffInterrupted(ctx: tools.ToolCtx) bool {
    if (ctx.subagent_feedback) |fb| if (fb.acp_child) |handle| {
        if (activity.interrupted(ctx.io, handle, @import("agent.zig").Agent.esc_cancel.load(.acquire))) return true;
        return if (ctx.loop_deadline_ms) |limit| @import("util.zig").unixMs(ctx.io) >= limit else false;
    };
    return @import("worker_handoff.zig").interrupted(ctx);
}
