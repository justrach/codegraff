//! The roll-up around a joined `agent_output(ids)` (ADR 0383): one summary
//! line before the reports ("3 completed, 1 failed (ids 4), 1 running
//! (ids 5)") and a compact per-agent table after them, built only from what
//! the job registry already holds. A root collecting a swarm reads the
//! outcome without scanning every report, and sees which kept worktrees
//! changed the same paths.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const subagent = @import("subagent.zig");
const AgentUsage = @import("subagent_run.zig").AgentUsage;

pub const State = enum { running, completed, failed, unknown };

pub const Tree = struct {
    path: []const u8,
    branch: []const u8,
    state: []const u8 = "",
    changed: []const []const u8 = &.{},
};

pub const Row = struct {
    id: u32,
    label: []const u8 = "",
    state: State,
    usage: AgentUsage = .{},
    retry_safe: bool = true,
    tree: ?Tree = null,
};

/// Overlap lines past this are counted, not listed.
pub const max_overlaps = 12;

const kept_open = "[worktree kept (";
const failed_open = "[worktree left in place after failure — ";

/// The kept-tree line subagent_run appends to a worktree child's report:
/// `path: P, branch: B; <state>; changed: a, b (+K more); …]`.
pub fn parseTree(a: Allocator, result: []const u8) !?Tree {
    const at = std.mem.lastIndexOf(u8, result, kept_open) orelse std.mem.lastIndexOf(u8, result, failed_open) orelse return null;
    const tail = result[at..];
    const close = std.mem.indexOfScalar(u8, tail, ']') orelse return null;
    const body = tail[0..close];
    const p0 = (std.mem.indexOf(u8, body, "path: ") orelse return null) + "path: ".len;
    const b_rel = std.mem.indexOf(u8, body[p0..], ", branch: ") orelse return null;
    var tree: Tree = .{ .path = body[p0..][0..b_rel], .branch = "" };
    var segments = std.mem.splitSequence(u8, body[p0 + b_rel + ", branch: ".len ..], "; ");
    tree.branch = segments.first();
    var changed: std.ArrayList([]const u8) = .empty;
    while (segments.next()) |seg| {
        if (std.mem.startsWith(u8, seg, "changed: ")) {
            var names = std.mem.splitSequence(u8, seg["changed: ".len..], ", ");
            while (names.next()) |raw| {
                const name = if (std.mem.indexOf(u8, raw, " (+")) |more| raw[0..more] else raw;
                if (name.len > 0) try changed.append(a, name);
            }
        } else if (!std.mem.startsWith(u8, seg, "finish is not archive") and tree.state.len == 0) tree.state = seg;
    }
    tree.changed = try changed.toOwnedSlice(a);
    return tree;
}

/// Each id's row, read under the registry lock. Strings are arena copies.
pub fn snapshot(a: Allocator, io: Io, ids: []const u32) ![]Row {
    const rows = try a.alloc(Row, ids.len);
    const registry = &subagent.g_agent_jobs;
    registry.mutex.lockUncancelable(io);
    defer registry.mutex.unlock(io);
    for (rows, ids) |*row, id| {
        const job = registry.find(id) orelse {
            row.* = .{ .id = id, .state = .unknown };
            continue;
        };
        row.* = .{
            .id = id,
            .label = try a.dupe(u8, job.label),
            .state = if (!job.done) .running else if (job.is_error) .failed else .completed,
            .usage = job.usage,
            .retry_safe = !job.done or @import("subagent_failure.zig").failureAllowsRetry(job.result),
            .tree = if (job.done) try parseTree(a, try a.dupe(u8, job.result)) else null,
        };
    }
    return rows;
}

fn writeIds(w: *Io.Writer, rows: []const Row, state: State) !void {
    var first = true;
    for (rows) |row| if (row.state == state) {
        try w.print("{s}{d}", .{ if (first) " (ids " else ", ", row.id });
        first = false;
    };
    if (!first) try w.writeAll(")");
}

/// `agent_output: 3 completed, 1 failed (ids 4), 1 running (ids 5)`.
pub fn summary(w: *Io.Writer, rows: []const Row) !void {
    try w.writeAll("agent_output:");
    var any = false;
    for ([_]State{ .completed, .failed, .running, .unknown }) |state| {
        var n: usize = 0;
        for (rows) |row| n += @intFromBool(row.state == state);
        if (n == 0) continue;
        try w.print("{s} {d} {s}", .{ if (any) "," else "", n, @tagName(state) });
        if (state != .completed) try writeIds(w, rows, state);
        any = true;
    }
    try w.writeAll("\n\n");
}

fn stateLabel(row: Row) []const u8 {
    return switch (row.state) {
        .failed => if (row.retry_safe) "failed (retry ok)" else "failed (retry not safe)",
        else => @tagName(row.state),
    };
}

/// The per-agent table, then one line per path two kept trees both changed.
pub fn table(w: *Io.Writer, rows: []const Row) !void {
    try w.writeAll("\n\n[agents: id | task | state | ms | tool calls | context tokens | kept worktree]\n");
    for (rows) |row| {
        try w.print("{d} | {s} | {s} | {d} | {d} | {d} | ", .{ row.id, if (row.label.len > 0) row.label else "-", stateLabel(row), row.usage.duration_ms, row.usage.tool_calls, row.usage.context_tokens });
        if (row.tree) |t| {
            try w.print("{s} ({s}", .{ t.path, t.branch });
            if (t.state.len > 0) try w.print("; {s}", .{t.state});
            try w.writeAll(")\n");
        } else try w.writeAll("-\n");
    }
    var shown: usize = 0;
    var extra: usize = 0;
    for (rows, 0..) |left, i| {
        const lt = left.tree orelse continue;
        for (rows[i + 1 ..]) |right| {
            const rt = right.tree orelse continue;
            for (lt.changed) |path| for (rt.changed) |other| {
                if (!std.mem.eql(u8, path, other)) continue;
                if (shown == max_overlaps) {
                    extra += 1;
                    continue;
                }
                try w.print("overlap: agents {d} and {d} both changed {s}\n", .{ left.id, right.id, path });
                shown += 1;
            };
        }
    }
    if (extra > 0) try w.print("overlap: +{d} more\n", .{extra});
    try w.writeAll("[end of agents]");
}

test "roll-up: summary counts and ids, table rows, kept-tree state and overlaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kept = "report\n\n[worktree kept (has changes) — path: /r/.graff/worktrees/agent-a, branch: graff/agents/a; committed on its branch; changed: src/x.zig, src/y.zig (+2 more); finish is not archive — do not spawn a cleanup child]";
    const t2 = (try parseTree(a, kept)).?;
    try std.testing.expectEqualStrings("/r/.graff/worktrees/agent-a", t2.path);
    try std.testing.expectEqualStrings("graff/agents/a", t2.branch);
    try std.testing.expectEqualStrings("committed on its branch", t2.state);
    try std.testing.expectEqual(@as(usize, 2), t2.changed.len);
    try std.testing.expectEqualStrings("src/y.zig", t2.changed[1]);
    const t4 = (try parseTree(a, "x\n\n[worktree left in place after failure — path: /r/b, branch: graff/agents/b; uncommitted only: the branch tip is its base, so commit in that tree before merging; changed: src/y.zig]")).?;
    try std.testing.expect((try parseTree(a, "plain report")) == null);
    const rows = [_]Row{
        .{ .id = 2, .label = "Note ALPHA", .state = .completed, .usage = .{ .duration_ms = 1200, .tool_calls = 3, .context_tokens = 4500 }, .tree = t2 },
        .{ .id = 3, .label = "Note BETA", .state = .completed },
        .{ .id = 4, .label = "Note GAMMA", .state = .failed, .retry_safe = false, .tree = t4 },
        .{ .id = 5, .label = "Note DELTA", .state = .running },
        .{ .id = 6, .label = "Note EPSILON", .state = .completed },
    };
    var aw: Io.Writer.Allocating = .init(a);
    try summary(&aw.writer, &rows);
    try std.testing.expectEqualStrings("agent_output: 3 completed, 1 failed (ids 4), 1 running (ids 5)\n\n", aw.writer.buffered());
    aw.clearRetainingCapacity();
    try table(&aw.writer, &rows);
    const t = aw.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, t, "2 | Note ALPHA | completed | 1200 | 3 | 4500 | /r/.graff/worktrees/agent-a (graff/agents/a; committed on its branch)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "4 | Note GAMMA | failed (retry not safe) | 0 | 0 | 0 | /r/b (graff/agents/b; uncommitted only") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "5 | Note DELTA | running | 0 | 0 | 0 | -\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "overlap: agents 2 and 4 both changed src/y.zig\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "src/x.zig") == null);
    try std.testing.expect(std.mem.endsWith(u8, t, "[end of agents]"));
}

test "agent_output header names the task after the bracket, one line, capped" {
    const gpa = std.testing.allocator;
    const running = try subagent.agentStatusTextLabeled(gpa, 7, "Note ALPHA\nsecond line", false, false, .{}, "");
    defer gpa.free(running);
    try std.testing.expectEqualStrings("[agent 7: running] task: Note ALPHA", running);
    const done = try subagent.agentStatusTextLabeled(gpa, 7, "Note ALPHA", true, false, .{ .duration_ms = 5 }, "report");
    defer gpa.free(done);
    try std.testing.expect(std.mem.startsWith(u8, done, "[agent 7: completed in 5ms"));
    try std.testing.expect(std.mem.endsWith(u8, done, "] task: Note ALPHA\n\nreport"));
    const bare = try subagent.agentStatusTextLabeled(gpa, 7, "", false, false, .{}, "");
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("[agent 7: running]", bare);
}
