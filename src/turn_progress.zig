//! Monotonic, observational watchdog. A quiet operation is not proof of a
//! failure. Never drive a cancellation, retry or prompt from this timer.
const std = @import("std");
const events = @import("turn_lifecycle.zig");

const State = enum { active, awaiting_input, backoff, offline, quiet_tool, stalled };
const interval_ms = 3000;
const silence_ms = 30000;

const health = @import("task_health.zig");
const tools = @import("tools.zig");

/// Counts observed outcomes, never command text, paths or tool output. A
/// background launch is not proof of either completion or current liveness.
pub const Work = struct {
    reads: usize = 0,
    edits: usize = 0,
    commands: usize = 0,
    failures: usize = 0,
    background: usize = 0,
    cancelled: usize = 0,
    retries: usize = 0,
    recovery: enum { none, retrying, offline, exhausted, resumed } = .none,

    pub fn results(self: *Work, calls: []const tools.ToolCall, batch: []const tools.ExecResult) void {
        for (calls, batch) |call, r| {
            if (r.cancelled) {
                self.cancelled += 1;
            } else if (r.not_started or r.is_error) {
                self.failures += 1;
            } else if (r.pending) {
                self.background += 1;
            } else if (std.mem.eql(u8, call.name, "edit_file") or std.mem.eql(u8, call.name, "write_file")) {
                self.edits += 1;
            } else if (std.mem.eql(u8, call.name, "read_file") or std.mem.eql(u8, call.name, "read_tool_result")) {
                self.reads += 1;
            } else if (@import("shell_tool.zig").runsCommand(call.name) and !@import("shell_tool.zig").isJobControl(call)) {
                self.commands += 1;
            }
        }
    }

    pub fn retry(self: *Work, detail: events.Retry, offline: bool) void {
        if (detail.willRetry) self.retries += 1;
        self.recovery = if (!detail.willRetry) .exhausted else if (offline) .offline else .retrying;
    }

    pub fn response(self: *Work) void {
        if (self.recovery != .none) self.recovery = .resumed;
    }
};

pub const Report = struct {
    work: Work,
    elapsedMs: u64,
    verification: health.Verification,
    eval: health.Verdict,
    freshness: health.Freshness,
    openItems: u32,
};

pub const Snapshot = struct {
    work: Work,
    state: State,
    elapsedMs: u64,
    phaseMs: u64,
    idleMs: u64,
    retryRemainingMs: u64,
    attemptsLeft: usize,
    contextTokens: usize,
    windowTokens: usize,
    compactAt: usize,
    reclaimedBytes: usize,
    compactedTokens: usize,
    toolTokens: usize,
    canSteer: bool,
    compactSteerRoom: u64,
    action: enum { wait, answer, inspect, steer_or_cancel, cancel_and_review, check_connection },
};

fn elapsed(now: i64, since: i64) u64 {
    return @intCast(@max(0, now -| since));
}

pub const Watch = struct {
    started: i64,
    changed: i64,
    last: i64,
    sent: i64,
    waiting: bool = false,
    can_steer: bool = false,
    compact_room: u64 = 0,
    tokens: usize = 0,
    window: usize = 0,
    threshold: usize = 0,
    reclaimed: usize = 0,
    compacted: usize = 0,
    tool_tokens: usize = 0,
    work: Work = .{},
    before_tool: ?usize = null,
    before_compact: ?usize = null,

    pub fn init(now: i64) Watch {
        return .{ .started = now, .changed = now, .last = now, .sent = now };
    }

    pub fn report(self: *const Watch, now: i64, evidence: health.Summary) Report {
        return .{
            .work = self.work,
            .elapsedMs = elapsed(now, self.started),
            .verification = evidence.verification,
            .eval = evidence.verdict,
            .freshness = evidence.freshness,
            .openItems = evidence.open_items,
        };
    }

    pub fn due(self: *Watch, now: i64) bool {
        if (elapsed(now, self.sent) < interval_ms) return false;
        self.sent = now;
        return true;
    }

    pub fn transition(self: *Watch, now: i64, next: events.Phase) void {
        self.changed = now;
        self.last = now;
        if (next == .compacting and self.before_compact == null) self.before_compact = self.tokens;
        if (next == .requesting or next == .settling) {
            if (self.before_compact) |before| self.compacted +|= before -| self.tokens;
            self.before_compact = null;
        }
    }

    pub fn tools(self: *Watch, proposal: bool) void {
        if (proposal) {
            self.before_tool = self.tokens;
        } else {
            if (self.before_tool) |before| self.tool_tokens +|= self.tokens -| before;
            self.before_tool = null;
        }
    }

    pub fn snapshot(self: *Watch, now: i64, phase: events.Phase, retry: ?events.Retry, asking: bool) Snapshot {
        const waiting = phase == .approval or asking;
        if (self.waiting and !waiting) self.last = now;
        self.waiting = waiting;
        const idle = elapsed(now, self.last);
        const age = elapsed(now, self.changed);
        const delay = if (retry) |r| if (r.willRetry) r.delayMs else 0 else 0;
        const state: State = if (waiting) .awaiting_input else if (idle >= silence_ms and age -| delay >= silence_ms)
            (if (phase == .tool) .quiet_tool else .stalled)
        else if (phase == .offline) .offline else if (delay > age) .backoff else .active;
        return .{
            .state = state,
            .work = self.work,
            .elapsedMs = elapsed(now, self.started),
            .phaseMs = age,
            .idleMs = idle,
            .retryRemainingMs = delay -| age,
            .attemptsLeft = if (retry) |r| if (r.willRetry) r.limit -| r.attempt else 0 else 0,
            .contextTokens = self.tokens,
            .windowTokens = self.window,
            .compactAt = self.threshold,
            .reclaimedBytes = self.reclaimed,
            .compactedTokens = self.compacted,
            .toolTokens = self.tool_tokens,
            .canSteer = self.can_steer and !waiting and phase != .settling,
            .compactSteerRoom = if (phase == .compacting and self.can_steer) self.compact_room else 0,
            .action = switch (state) {
                .awaiting_input => .answer,
                .offline => .check_connection,
                .quiet_tool => .inspect,
                .stalled => if (self.can_steer) .steer_or_cancel else .cancel_and_review,
                else => .wait,
            },
        };
    }
};

test "watchdog: health pulses do not mask stalls; approval and scheduled backoff are not stalls" {
    const t = std.testing;
    var watch = Watch.init(100);
    watch.transition(200, .requesting);
    try t.expect(!watch.due(3099));
    try t.expect(watch.due(3100));
    try t.expectEqual(.stalled, watch.snapshot(30200, .requesting, null, false).state);
    try t.expectEqual(.awaiting_input, watch.snapshot(60200, .approval, null, false).state);
    try t.expectEqual(.active, watch.snapshot(60300, .tool, null, false).state);
    try t.expectEqual(.quiet_tool, watch.snapshot(90300, .tool, null, false).state);
    const retry: events.Retry = .{ .reason = "busy", .delayMs = 60000, .attempt = 2, .limit = 6, .willRetry = true };
    watch.transition(90400, .retrying);
    const backoff = watch.snapshot(130400, .retrying, retry, false);
    try t.expectEqual(.backoff, backoff.state);
    try t.expectEqual(20000, backoff.retryRemainingMs);
    try t.expectEqual(4, backoff.attemptsLeft);
    try t.expectEqual(.offline, watch.snapshot(130401, .offline, retry, false).state);
    try t.expectEqual(.stalled, watch.snapshot(180400, .retrying, retry, false).state);
    watch.last = 180401;
    try t.expectEqual(.active, watch.snapshot(180402, .streaming, null, false).state);
}
