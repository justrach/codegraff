//! Shared CLI + ACP run-history loader and formatter (#2075).
//! Both `graff climb history <run-id> --json` and ACP `graff/climb` emit the
//! exact same `RunView` JSON payload so terminal and desktop agree on rejected
//! attempts, skipped tests, metrics, and stop reasons.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const types = @import("climb_types.zig");

pub fn listRunIds(io: Io, arena: Allocator, repo_root: []const u8) ![]const []const u8 {
    const root = try std.fmt.allocPrint(arena, "{s}/{s}", .{ repo_root, types.runs_root });
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!types.safeId(entry.name)) continue;
        const mp = try types.manifestPath(arena, repo_root, entry.name);
        Io.Dir.cwd().access(io, mp, .{}) catch continue;
        try out.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .gt;
        }
    }.less);
    return out.items;
}

pub fn writeJson(view: types.RunView, w: *Io.Writer) !void {
    try std.json.Stringify.value(view, .{}, w);
    try w.writeByte('\n');
}

pub fn writeText(view: types.RunView, w: *Io.Writer) !void {
    const m = view.manifest;
    try w.print("run {s}  status={s}  stop={s}\n", .{ m.run_id, @tagName(m.status), m.stop_reason });
    try w.print("  task: {s} (base {s})\n", .{ m.task.title, m.task.base_sha[0..@min(m.task.base_sha.len, 12)] });
    try w.print("  isolation: {s} ({s})\n", .{ m.isolation_mode, m.isolation_note });
    try w.print("  budget: attempts {d}/{d} · calls {d}/{d} · wall {d}/{d}ms\n", .{
        m.budget.spent_attempts, m.budget.max_attempts,
        m.budget.spent_calls,    m.budget.max_calls,
        m.budget.spent_wall_ms,  m.budget.max_wall_ms,
    });
    if (m.winner_agent_id) |win| {
        try w.print("  winner: {s}\n", .{win});
    } else {
        try w.print("  winner: none\n", .{});
    }
    if (m.smallest_reproducer_path) |rp| try w.print("  reproducer: {s}\n", .{rp});
    try w.writeAll("\nagents:\n");
    for (m.summaries) |s| {
        try w.print("  {s}  accept={d} reject={d} pass={d} fail={d} skip={d} stop={s}  ({s})\n", .{
            s.agent_id, s.accepted_attempts, s.rejected_attempts, s.passing_checks, s.failing_checks, s.skipped_checks, s.stop_reason, s.hypothesis,
        });
    }
    if (view.history.len > 0) {
        try w.writeAll("\nattempts:\n");
        for (view.history) |rec| {
            try w.print("  {s}#{d}  {s}  pass={d} fail={d} skip={d}  {d}ms  stop={s}", .{
                rec.agent_id, rec.attempt_index, @tagName(rec.outcome), rec.passing_checks, rec.failing_checks, rec.skipped_checks, rec.duration_ms, rec.stop_reason,
            });
            if (rec.detail.len > 0) try w.print(" — {s}", .{rec.detail});
            try w.writeByte('\n');
        }
    }
}
