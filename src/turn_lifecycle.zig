//! Optional observation of the executing root. No inference from rendered
//! output, and no events from other agents sharing the thread or process.
const Agent = @import("agent.zig").Agent;

pub const Phase = enum {
    preparing,
    compacting,
    requesting,
    streaming,
    tool,
    approval,
    steering,
    retrying,
    offline,
    settling,
    completed,
    cancelled,
    recoverable,
    failed,
    yielded,
};

pub const Retry = struct {
    reason: []const u8,
    attempt: usize,
    limit: usize,
    delayMs: u64,
    willRetry: bool,
};
pub const Event = union(enum) {
    phase: Phase,
    applied: []const u8,
    activity,
    response,
    results: struct { calls: []const @import("tools.zig").ToolCall, batch: []const @import("tools.zig").ExecResult },
    reclaimed: usize,
    retry: struct { detail: Retry, offline: bool },
};

pub const Observer = struct {
    owner: *const Agent,
    ctx: *anyopaque,
    notify: *const fn (*anyopaque, Event) void,
    checkpoint: ?*const fn (*anyopaque, ?[]const []const u8) anyerror!void = null,
};

threadlocal var current: ?Observer = null;

pub fn install(observer: ?Observer) ?Observer {
    const previous = current;
    current = observer;
    return previous;
}

fn emit(agent: *const Agent, event: Event) void {
    const target = current orelse return;
    if (target.owner != agent) return;
    target.notify(target.ctx, event);
}

pub fn watching(agent: *const Agent) bool {
    const target = current orelse return false;
    return target.owner == agent;
}

pub fn observed(agent: *const Agent) bool {
    return watching(agent) and current.?.checkpoint != null;
}

/// Non-null is a proposal, null means the results were saved synchronously.
pub fn beforeTools(agent: *const Agent, names: []const []const u8) !void {
    if (observed(agent)) try current.?.checkpoint.?(current.?.ctx, names);
}

/// A completed root request, not a heartbeat or a partial stream.
pub fn response(agent: *const Agent) void {
    emit(agent, .response);
}

/// Synchronous observation does not opt a terminal into durable checkpoints.
pub fn results(agent: *const Agent, calls: []const @import("tools.zig").ToolCall, batch: []const @import("tools.zig").ExecResult) void {
    emit(agent, .{ .results = .{ .calls = calls, .batch = batch } });
}

pub fn afterTools(agent: *const Agent) !void {
    if (observed(agent)) try current.?.checkpoint.?(current.?.ctx, null);
}

pub fn activity(agent: *const Agent) void {
    emit(agent, .activity);
}

pub fn reclaimed(agent: *const Agent, bytes: usize) void {
    if (bytes != 0) emit(agent, .{ .reclaimed = bytes });
}

pub fn phase(agent: *const Agent, p: Phase) void {
    if (current == null) return;
    emit(agent, .{ .phase = if (p == .requesting and agent.compaction_request) .compacting else p });
}

pub fn applied(agent: *const Agent, text: []const u8) void {
    emit(agent, .{ .applied = text });
}

pub fn retry(agent: *const Agent, reason: []const u8, attempt: usize, limit: usize, delay_ms: u64, offline: bool, will_retry: bool) void {
    emit(agent, .{ .retry = .{ .offline = offline, .detail = .{
        .reason = reason,
        .attempt = attempt,
        .limit = limit,
        .delayMs = delay_ms,
        .willRetry = will_retry,
    } } });
}
