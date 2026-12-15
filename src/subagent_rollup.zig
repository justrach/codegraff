//! The roll-up around a joined `agent_output(ids)` (ADR 0383): one summary
//! line before the reports ("3 completed, 1 failed (ids 4), 1 running
//! (ids 5)") and a compact per-agent table after them, built only from what
//! the job registry already holds. A root collecting a swarm reads the
//! outcome without scanning every report, and sees overlapping changes
//! between kept trees or shared-checkout writers.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const subagent = @import("subagent.zig");
const ChangedPath = @import("subagent_changes.zig").Path;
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
    shared_changed: []const ChangedPath = &.{},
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
        const shared = if (job.done) job.changes.items() else &.{};
        const changed = try a.alloc(ChangedPath, shared.len);
        for (changed, shared) |*dst, path| dst.* = .{ .key = try a.dupe(u8, path.key), .display_start = path.display_start };
        row.* = .{
            .id = id,
            .label = try a.dupe(u8, job.label),
            .state = if (!job.done) .running else if (job.is_error) .failed else .completed,
            .usage = job.usage,
            .retry_safe = !job.done or @import("subagent_failure.zig").failureAllowsRetry(job.result),
            .tree = if (job.done and job.isolation != .shared_cwd) try parseTree(a, try a.dupe(u8, job.result)) else null,
            .shared_changed = changed,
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

const Overlaps = struct {
    shown: usize = 0,
    extra: usize = 0,

    fn add(self: *Overlaps, w: *Io.Writer, left: u32, right: u32, path: []const u8) !void {
        if (self.shown == max_overlaps) {
            self.extra += 1;
            return;
        }
        try w.print("overlap: agents {d} and {d} both changed {s}\n", .{ left, right, path });
        self.shown += 1;
    }
};

/// The per-agent table, followed by overlaps between comparable checkouts.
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
    var overlaps: Overlaps = .{};
    for (rows, 0..) |left, i| {
        for (rows[i + 1 ..]) |right| {
            if (left.id == right.id) continue;
            if (left.tree != null and right.tree != null) {
                for (left.tree.?.changed) |path| for (right.tree.?.changed) |other| {
                    if (std.mem.eql(u8, path, other)) try overlaps.add(w, left.id, right.id, path);
                };
            }
            for (left.shared_changed) |path| for (right.shared_changed) |other| {
                if (std.mem.eql(u8, path.key, other.key)) try overlaps.add(w, left.id, right.id, path.display());
            };
        }
    }
    if (overlaps.extra > 0) try w.print("overlap: +{d} more\n", .{overlaps.extra});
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

test "rollup: shared-checkout overlaps use path identity and share the twelve-line cap with kept trees" {
    const a = std.testing.allocator;
    const shared = [_]ChangedPath{.{ .key = "/checkout/src/a.zig", .display_start = "/checkout/".len }};
    const elsewhere = [_]ChangedPath{.{ .key = "/elsewhere/src/a.zig", .display_start = "/elsewhere/".len }};
    const tree: Tree = .{ .path = "/tree", .branch = "branch", .changed = &.{ "src/a.zig", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12" } };
    const rows = [_]Row{
        .{ .id = 1, .state = .completed, .shared_changed = &shared },
        .{ .id = 2, .state = .failed, .shared_changed = &shared },
        .{ .id = 3, .state = .completed, .shared_changed = &elsewhere },
        .{ .id = 4, .state = .completed, .tree = tree },
        .{ .id = 5, .state = .completed, .tree = tree },
    };
    var aw: Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try table(&aw.writer, &rows);
    const text = aw.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "overlap: agents 1 and 2 both changed src/a.zig\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "overlap: agents 4 and 5 both changed 11\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "overlap: +1 more\n") != null);
    try std.testing.expectEqual(max_overlaps, std.mem.count(u8, text, "overlap: agents "));
}

test "rollup: native mutations record owned unique paths and ignore a refused edit" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];
    var changes: @import("subagent_changes.zig").Changes = .{};
    defer changes.deinit(a);
    var client: std.http.Client = undefined;
    const ctx: @import("tools.zig").ToolCtx = .{
        .gpa = a,
        .io = io,
        .client = &client,
        .provider = undefined,
        .registry = null,
        .from_sub = true,
        .worker_id = "rollup-test",
        .approvals = null,
        .tracer = null,
        .agent_cwd = cwd,
        .subagent_changes = &changes,
    };
    var args: std.json.ObjectMap = .empty;
    defer args.deinit(a);
    try args.put(a, "path", .{ .string = "note.txt" });
    try args.put(a, "old_string", .{ .string = "alpha" });
    try args.put(a, "new_string", .{ .string = "beta" });
    const failed = try @import("edit_verify.zig").execEdit(ctx, .{ .object = args });
    defer a.free(failed.text);
    try std.testing.expect(failed.is_error);
    try std.testing.expectEqual(@as(usize, 0), changes.items().len);

    try args.put(a, "content", .{ .string = "alpha\n" });
    const created = try @import("write_file.zig").exec(ctx, .{ .object = args });
    defer a.free(created.text);
    try std.testing.expect(!created.is_error);
    try std.testing.expectEqual(@as(usize, 1), changes.items().len);
    try std.testing.expectEqualStrings("note.txt", changes.items()[0].display());

    var edited_changes: @import("subagent_changes.zig").Changes = .{};
    defer edited_changes.deinit(a);
    var editor = ctx;
    editor.subagent_changes = &edited_changes;
    const edited = try @import("edit_verify.zig").execEdit(editor, .{ .object = args });
    defer a.free(edited.text);
    try std.testing.expect(!edited.is_error);
    try std.testing.expectEqual(@as(usize, 1), edited_changes.items().len);
    try std.testing.expectEqualStrings(changes.items()[0].key, edited_changes.items()[0].key);
    edited_changes.note(a, io, changes.items()[0]);
    try std.testing.expectEqual(@as(usize, 1), edited_changes.items().len);

    const cap = @import("subagent_changes.zig").max_paths;
    for (0..cap) |i| {
        var buf: [32]u8 = undefined;
        edited_changes.note(a, io, .{ .key = try std.fmt.bufPrint(&buf, "/test/{d}", .{i}) });
    }
    try std.testing.expectEqual(cap, edited_changes.items().len);
}
