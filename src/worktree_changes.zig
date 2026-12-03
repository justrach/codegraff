//! What a kept child worktree holds when the child ends (ADR 0383): whether
//! its branch tip moved (committed), whether it has uncommitted changes, and
//! which paths changed against the commit it was cut from. The parent reads
//! this on the kept-tree line to merge the branch, and the agent_output
//! roll-up compares the path lists across children to name overlaps.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Paths named on one kept-tree line; the rest are counted.
pub const max_paths = 12;

pub const Changes = struct {
    /// git status ran; without it nothing below is known.
    known: bool = false,
    /// The branch tip is past the commit the tree was cut from.
    commits: bool = false,
    /// Uncommitted or untracked paths remain in the tree.
    dirty: bool = false,
    paths: []const []const u8 = &.{},
};

/// One path per `git status --porcelain` entry: `XY path`, or `XY old -> new`.
fn porcelainPath(line: []const u8) ?[]const u8 {
    if (line.len < 4) return null;
    var path = std.mem.trim(u8, line[3..], " \t\r");
    if (std.mem.indexOf(u8, path, " -> ")) |arrow| path = path[arrow + 4 ..];
    path = std.mem.trim(u8, path, "\"");
    return if (path.len > 0) path else null;
}

/// Pure: the status and `git diff --name-only <base>` output of the tree, its
/// base and its HEAD. Paths are de-duplicated and sorted, so the line is
/// deterministic. They are copied into `arena`: the caller frees the git
/// output before the line is rendered.
pub fn fromGit(arena: Allocator, status_ok: bool, porcelain: []const u8, diff_names: []const u8, base: []const u8, head: []const u8) !Changes {
    if (!status_ok) return .{};
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    var dirty = false;
    var lines = std.mem.tokenizeScalar(u8, porcelain, '\n');
    while (lines.next()) |line| if (porcelainPath(line)) |p| {
        dirty = true;
        try keep(arena, &seen, p);
    };
    var names = std.mem.tokenizeScalar(u8, diff_names, '\n');
    while (names.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t\r");
        if (p.len > 0) try keep(arena, &seen, p);
    }
    const paths = try arena.dupe([]const u8, seen.keys());
    std.mem.sort([]const u8, paths, {}, lessThan);
    return .{ .known = true, .dirty = dirty, .commits = base.len > 0 and head.len > 0 and !std.mem.eql(u8, base, head), .paths = paths };
}

fn keep(arena: Allocator, seen: *std.StringArrayHashMapUnmanaged(void), path: []const u8) !void {
    const slot = try seen.getOrPut(arena, path);
    if (!slot.found_existing) slot.key_ptr.* = try arena.dupe(u8, path);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Runs git in the tree. Never fails the report: an unknown state says so.
pub fn collect(gpa: Allocator, io: Io, arena: Allocator, path: []const u8, base: []const u8) Changes {
    const wt = @import("agent_worktree.zig");
    const runner = @import("process_runner.zig");
    var argv: [24][]const u8 = undefined;
    const st = runner.runCapped(gpa, io, wt.safeGitArgv(&argv, path, &.{ "status", "--porcelain" }), 1 << 16, 4096, 30_000) catch return .{};
    defer {
        gpa.free(st.stdout);
        gpa.free(st.stderr);
    }
    var head: []const u8 = "";
    if (runner.runCapped(gpa, io, wt.safeGitArgv(&argv, path, &.{ "rev-parse", "HEAD" }), 4096, 4096, 15_000)) |r| {
        defer {
            gpa.free(r.stdout);
            gpa.free(r.stderr);
        }
        if (runner.ranOk(r)) head = arena.dupe(u8, std.mem.trim(u8, r.stdout, " \t\r\n")) catch "";
    } else |_| {}
    var diff: []const u8 = "";
    if (base.len > 0) if (runner.runCapped(gpa, io, wt.safeGitArgv(&argv, path, &.{ "diff", "--name-only", base }), 1 << 16, 4096, 30_000)) |r| {
        defer {
            gpa.free(r.stdout);
            gpa.free(r.stderr);
        }
        if (runner.ranOk(r)) diff = arena.dupe(u8, r.stdout) catch "";
    } else |_| {};
    return fromGit(arena, runner.ranOk(st), st.stdout, diff, base, head) catch .{};
}

pub fn stateText(c: Changes) []const u8 {
    if (!c.known) return "state unknown";
    if (c.commits and c.dirty) return "committed on its branch, plus uncommitted changes the branch tip lacks";
    if (c.commits) return "committed on its branch";
    if (c.dirty) return "uncommitted only: the branch tip is its base, so commit in that tree before merging";
    return "no changes";
}

/// `; <state>; changed: a, b (+K more)` for the kept-tree line.
pub fn write(w: *Io.Writer, c: Changes) !void {
    try w.print("; {s}", .{stateText(c)});
    if (c.paths.len == 0) return;
    try w.writeAll("; changed: ");
    for (c.paths[0..@min(c.paths.len, max_paths)], 0..) |p, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", p });
    if (c.paths.len > max_paths) try w.print(" (+{d} more)", .{c.paths.len - max_paths});
}

pub fn render(gpa: Allocator, c: Changes) []const u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    write(&aw.writer, c) catch {
        aw.deinit();
        return "";
    };
    return aw.toOwnedSlice() catch "";
}

test "kept-tree state: committed, dirty, both, and the path list is sorted, unique and capped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const committed = try fromGit(a, true, "", "src/b.zig\nsrc/a.zig\n", "abc", "def");
    try std.testing.expect(committed.commits and !committed.dirty);
    try std.testing.expectEqualStrings("committed on its branch", stateText(committed));
    const dirty = try fromGit(a, true, " M src/a.zig\n?? notes/\nR  old.zig -> new.zig\n", "src/a.zig\n", "abc", "abc");
    try std.testing.expect(dirty.dirty and !dirty.commits);
    try std.testing.expect(std.mem.indexOf(u8, stateText(dirty), "commit in that tree before merging") != null);
    try std.testing.expectEqual(@as(usize, 3), dirty.paths.len);
    try std.testing.expectEqualStrings("new.zig", dirty.paths[0]);
    const both = try fromGit(a, true, " M x\n", "", "abc", "def");
    try std.testing.expect(std.mem.indexOf(u8, stateText(both), "plus uncommitted") != null);
    try std.testing.expectEqualStrings("state unknown", stateText(try fromGit(a, false, "", "", "", "")));
    var many: std.ArrayList(u8) = .empty;
    for (0..15) |i| try many.appendSlice(a, try std.fmt.allocPrint(a, "f{d:0>2}\n", .{i}));
    var aw: Io.Writer.Allocating = .init(a);
    try write(&aw.writer, try fromGit(a, true, "", many.items, "abc", "def"));
    try std.testing.expectEqualStrings("; committed on its branch; changed: f00, f01, f02, f03, f04, f05, f06, f07, f08, f09, f10, f11 (+3 more)", aw.writer.buffered());
}

test "kept-tree paths outlive the git output they were read from" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const porcelain = try std.testing.allocator.dupe(u8, " M src/a.zig\n?? notes/\n");
    const diff = try std.testing.allocator.dupe(u8, "src/b.zig\n");
    const c = try fromGit(arena.allocator(), true, porcelain, diff, "abc", "abc");
    @memset(porcelain, 'x');
    @memset(diff, 'x');
    std.testing.allocator.free(porcelain);
    std.testing.allocator.free(diff);
    try std.testing.expectEqual(@as(usize, 3), c.paths.len);
    try std.testing.expectEqualStrings("notes/", c.paths[0]);
    try std.testing.expectEqualStrings("src/a.zig", c.paths[1]);
    try std.testing.expectEqualStrings("src/b.zig", c.paths[2]);
}
