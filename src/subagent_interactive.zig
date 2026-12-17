//! Prompt-based interactive parents may yield after delegation and wake on
//! completion. Explicit positive waits instead honor agent_output's joined
//! completion contract, including cancellation.
const std = @import("std");
const tools = @import("tools.zig");
const subagent = @import("subagent.zig");
const Line = @import("subagent_status.zig").Line;

pub var enabled = std.atomic.Value(bool).init(false);
var requested = std.atomic.Value(bool).init(false);
pub var line_notice = false; // legacy line REPL provenance
pub var yielded = false; // root thread only
/// ADR 0247: the last yield's work resumes the session, so the standing
/// block above `›` names it and the yield itself need not print.
pub var yield_wakes = false;

pub fn stealIdleLine(io: std.Io, owner: []const u8, gpa: std.mem.Allocator, buf: anytype, idle: bool) !?[]u8 {
    if (!idle or !enabled.load(.acquire) or buf.items.len != 0) return null;
    var notice: [512]u8 = undefined;
    const text = takeWake(io, owner, &notice) orelse return null;
    try buf.appendSlice(gpa, text);
    line_notice = true;
    return buf.items;
}

pub fn configure(on: bool) void {
    enabled.store(on, .release);
    requested.store(false, .release);
    yielded = false;
    line_notice = false;
}

pub fn request(ctx: tools.ToolCtx) void {
    if (ctx.interactive_children and !ctx.from_sub) armYield();
}

/// The next model request will be replaced by the yield notice. Job completion
/// must stay queued for the idle auto-turn instead of landing in a turn that
/// is about to return without another model call (#1154).
/// Unattended sessions (ACP, one-shot) have no prompt to hand back. Yielding
/// there ends the turn before the model's next tool.
pub fn armYield() void {
    if (@import("main.zig").unattended) return;
    if (enabled.load(.acquire)) requested.store(true, .release);
}

pub fn yieldPending() bool {
    return enabled.load(.acquire) and requested.load(.acquire);
}

pub fn beforeRequest(root: anytype) !?[]const u8 {
    if (root.sub or !enabled.load(.acquire)) return null;
    yielded = requested.swap(false, .acq_rel);
    if (!yielded) return null;
    // ADR 0247: name what the session waits on and say it resumes on its own;
    // a bare "keep using the prompt" read as graff stopping mid-task.
    const bw = @import("background_wait.zig");
    var buf: [160]u8 = undefined;
    const waiting = bw.describe(root.io, root.session_name, &buf);
    yield_wakes = waiting.wakes;
    return try bw.yieldNotice(root.arena, waiting);
}

/// Consume only complete, previously unread jobs owned by this session. Full
/// reports remain in agent_output. A short buffer never consumes a partial id.
pub fn takeWake(io: std.Io, owner: []const u8, buf: []u8) ?[]const u8 {
    const registry = &subagent.g_agent_jobs;
    registry.mutex.lockUncancelable(io);
    defer registry.mutex.unlock(io);
    var used: usize = 0;
    for (registry.list.items) |job| {
        if (!job.done or job.notified or job.owner == null) continue;
        if (!std.mem.eql(u8, job.owner.?, owner)) continue;
        const line = std.fmt.bufPrint(buf[used..], "{s}[agent {d} {s}] Read its report with agent_output (no wait). Reconcile it with the user's current task; do not restart paused or superseded work.", .{ if (used == 0) "" else "\n", job.id, if (job.is_error) "failed" else "completed" }) catch break;
        used += line.len;
        job.notified = true;
    }
    return if (used == 0) null else buf[0..used];
}

pub fn deliver(root: anytype) void {
    if (root.sub or !enabled.load(.acquire)) return;
    var buf: [512]u8 = undefined;
    const text = takeWake(root.io, root.session_name, &buf) orelse return;
    @import("session_wake.zig").inject(root, text);
}

/// Automatic session-title adoption renames the save file, not its children.
pub fn rename(io: std.Io, old: []const u8, new: []const u8) void {
    const registry = &subagent.g_agent_jobs;
    registry.mutex.lockUncancelable(io);
    defer registry.mutex.unlock(io);
    for (registry.list.items) |job| {
        const owner = job.owner orelse continue;
        if (!std.mem.eql(u8, owner, old)) continue;
        const storage = job.owned orelse continue;
        job.owner = storage.arena.allocator().dupe(u8, new) catch continue;
    }
}

fn ownedRunning(ctx: tools.ToolCtx, id: u32) bool {
    const registry = &subagent.g_agent_jobs;
    registry.mutex.lockUncancelable(ctx.io);
    defer registry.mutex.unlock(ctx.io);
    const job = registry.find(id) orelse return false;
    return !job.done and job.owner != null and std.mem.eql(u8, job.owner.?, ctx.session_name);
}

fn hasSteerableTerminal(ctx: tools.ToolCtx) bool {
    return ctx.interactive_children and !ctx.from_sub and @import("main.zig").use_color and @import("tool_pulse.zig").chromeGoesToStdout();
}

pub fn noteFirstReadyWait(ctx: tools.ToolCtx) void {
    if (!hasSteerableTerminal(ctx)) return;
    var line = Line.init(@import("term.zig").termCols());
    line.firstReady();
    line.emit(ctx.io);
}

fn noteWait(ctx: tools.ToolCtx, id: u32) void {
    var line = Line.init(@import("term.zig").termCols());
    const registry = &subagent.g_agent_jobs;
    {
        registry.mutex.lockUncancelable(ctx.io);
        defer registry.mutex.unlock(ctx.io);
        const job = registry.find(id) orelse return;
        if (job.done or !std.mem.eql(u8, job.owner orelse return, ctx.session_name)) return;
        line.waiting(registry, job);
    }
    line.emit(ctx.io);
}

pub fn output(ctx: tools.ToolCtx, id: u32, wait_ms: u64) !tools.ToolOutput {
    // A positive wait is an explicit completion wait (ADR 0010), including
    // ACP/TUI roots. Only a zero-wait snapshot should park the interactive
    // parent and arrange a later wake; ignoring wait_ms spends model turns
    // polling a still-running child.
    if (wait_ms > 0 and hasSteerableTerminal(ctx)) noteWait(ctx, id);
    if (!ctx.interactive_children or ctx.from_sub or wait_ms > 0) return subagent.agentOutput(ctx.gpa, ctx.io, id, wait_ms);
    const result = try subagent.agentOutput(ctx.gpa, ctx.io, id, 0);
    if (ownedRunning(ctx, id)) request(ctx);
    return result;
}

/// agent_output with ids: one call returns every listed agent's report,
/// waiting for all of them when wait_ms>0, where a call per id cost the
/// parent a model round trip each (ADR 0232). The agents run concurrently,
/// so the wait is the slowest one's. An error only when every agent failed:
/// each report already says which one did. ADR 0383: a summary line leads
/// and a per-agent table (with kept-tree overlaps) closes the reports.
pub fn outputMany(ctx: tools.ToolCtx, ids: []const std.json.Value, wait_ms: u64) !tools.ToolOutput {
    if (ids.len == 0) return invalidIds(ctx.gpa);
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const parsed = try arena.allocator().alloc(u32, ids.len);
    for (parsed, ids) |*slot, value| slot.* = switch (value) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else return invalidIds(ctx.gpa),
        else => return invalidIds(ctx.gpa),
    };
    var body: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer body.deinit();
    var failed: usize = 0;
    for (parsed, 0..) |id, i| {
        const one = try output(ctx, id, wait_ms);
        defer ctx.gpa.free(one.text);
        if (one.is_error) failed += 1;
        if (i > 0) try body.writer.writeAll("\n\n");
        try body.writer.writeAll(one.text);
    }
    const rollup = @import("subagent_rollup.zig");
    const rows = try rollup.snapshot(arena.allocator(), ctx.io, parsed);
    var out: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer out.deinit();
    try rollup.summary(&out.writer, rows);
    try out.writer.writeAll(body.written());
    try rollup.table(&out.writer, rows);
    return .{ .text = try out.toOwnedSlice(), .is_error = failed == ids.len };
}

fn invalidIds(gpa: std.mem.Allocator) !tools.ToolOutput {
    return .{ .text = try gpa.dupe(u8, "agent_output: ids must be a non-empty list of agent ids"), .is_error = true };
}

test "worker progress: wait distinguishes live prerequisites, ready queue and admitted work" {
    const a = std.testing.allocator;
    var jobs: subagent.AgentJobs = .{};
    defer jobs.list.deinit(a);
    var source: subagent.AgentJob = .{
        .id = 1,
        .label = @constCast("Plan"),
        .prompt = @constCast(""),
        .niche = @constCast(""),
        .isolation = .shared_cwd,
        .isolation_fallback = false,
        .ctx = undefined,
    };
    var child = source;
    child.id = 2;
    child.label = @constCast("Implement");
    child.prerequisites = &.{1};
    try jobs.list.append(a, &source);
    var line = Line.init(80);
    line.waiting(&jobs, &child);
    try std.testing.expect(std.mem.startsWith(u8, line.text(), "Agent 2 · queued · needs #1"));
    try std.testing.expect(std.mem.indexOf(u8, line.text(), "/workers") != null);
    source.done = true;
    line = Line.init(20);
    line.waiting(&jobs, &child);
    try std.testing.expectEqualStrings("Agent 2 · queued", line.text());
    child.admitted = true;
    line = Line.init(100);
    line.waiting(&jobs, &child);
    try std.testing.expect(std.mem.startsWith(u8, line.text(), "Agent 2 · running · Implement · /workers"));
    try std.testing.expect(std.mem.indexOf(u8, line.text(), "follow-up") != null);
}

test "beforeRequest yields so parked shell jobs free the prompt" {
    configure(true);
    defer configure(false);
    requested.store(true, .release);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const Fake = struct { sub: bool = false, session_name: []const u8 = "owner", arena: std.mem.Allocator, io: std.Io = std.testing.io };
    const text = (try beforeRequest(Fake{ .arena = arena_state.allocator() })) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, text, "graff continues") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "prompt is free") != null);
}
