//! What changed between two observations of one app: removed id ranges, and
//! the added and changed lines in display order. A branch that moved among its
//! siblings is reported as added under new ids. Compatible with Percepisco's
//! diff (MIT; see THIRD_PARTY_NOTICES.md), re-implemented from its rules. Pure.
const std = @import("std");
const tree = @import("axtext_tree.zig");
const Line = tree.Line;
const Observation = tree.Observation;
const Change = tree.Change;

pub const Set = std.AutoHashMapUnmanaged(u32, void);

/// Of siblings' previous positions in their new order, the ones that moved:
/// all but a longest run still in order, preferring earlier siblings on ties.
pub fn movedSiblings(a: std.mem.Allocator, positions: []const u32) !Set {
    var moved: Set = .empty;
    errdefer moved.deinit(a);
    const n = positions.len;
    const links = try a.alloc(?usize, n);
    defer a.free(links);
    @memset(links, null);
    var tails: std.ArrayList(usize) = .empty;
    defer tails.deinit(a);
    // Scanning backwards for a decreasing run is a forward increasing one.
    var index = n;
    while (index > 0) {
        index -= 1;
        const p = positions[index];
        var lower: usize = 0;
        var upper: usize = tails.items.len;
        if (tails.items.len > 0 and positions[tails.items[tails.items.len - 1]] > p) {
            lower = upper;
        } else while (lower < upper) {
            const mid = lower + (upper - lower) / 2;
            if (positions[tails.items[mid]] > p) lower = mid + 1 else upper = mid;
        }
        if (lower > 0) links[index] = tails.items[lower - 1];
        if (lower == tails.items.len) try tails.append(a, index) else tails.items[lower] = index;
    }
    var retained: ?usize = if (tails.items.len > 0) tails.items[tails.items.len - 1] else null;
    for (0..n) |i| {
        if (retained != null and i == retained.?) {
            retained = links[i];
        } else try moved.put(a, positions[i], {});
    }
    return moved;
}

/// A new element whose id matches a former one under the same parent takes
/// its place. Returns the ids of moved branches, which print as added.
fn matchReused(a: std.mem.Allocator, lines: []Line, additions: []const u32, previous: *const Observation) !Set {
    var moved: Set = .empty;
    if (additions.len == 0) return moved;
    const Parent = ?u32;
    var parents: std.AutoArrayHashMapUnmanaged(Parent, void) = .empty;
    for (additions) |index| {
        const line = lines[index];
        const prev_parent: ?u32 = if (line.parent) |p| lines[p].prev else null;
        if (line.parent == null or prev_parent != null) if (previous.position(line.id)) |old| {
            if (previous.lines[old].parent == prev_parent) {
                lines[index].prev = old;
                try parents.put(a, line.parent, {});
            }
        };
    }
    for (parents.keys()) |parent| {
        var siblings: std.ArrayList(u32) = .empty;
        for (lines) |l| if (l.parent == parent) try siblings.append(a, l.id);
        if (siblings.items.len <= 1) continue;
        const old_parent: ?u32 = if (parent) |p| lines[p].prev else null;
        var positions: std.ArrayList(u32) = .empty;
        for (siblings.items) |id| if (previous.position(id)) |old| {
            if (previous.lines[old].parent == old_parent) try positions.append(a, old);
        };
        const ps = positions.items;
        var increasing = true;
        for (1..ps.len) |i| if (ps[i - 1] > ps[i]) {
            increasing = false;
        };
        if (increasing) continue;
        var m = try movedSiblings(a, ps);
        var it = m.keyIterator();
        while (it.next()) |old| try moved.put(a, previous.lines[old.*].id, {});
    }
    if (moved.count() > 0) for (lines) |l| if (l.parent) |p| if (moved.contains(lines[p].id)) try moved.put(a, l.id, {});
    return moved;
}

fn unchanged(new: Line, old: Line) bool {
    return new.id == old.id and std.mem.eql(u8, new.rest, old.rest) and std.mem.eql(u8, new.visible, old.visible);
}

/// The update from `previous` to `lines`.
pub fn update(a: std.mem.Allocator, lines: []Line, additions: []const u32, same_order: bool, previous: *const Observation) !tree.Update {
    const old = previous.lines;
    var changes: std.ArrayList(Change) = .empty;
    if (same_order) {
        for (lines, old) |l, o| if (!unchanged(l, o)) try changes.append(a, .{ .added = false, .id = l.id });
        if (changes.items.len == 0) return .unchanged;
        return .{ .difference = .{ .removed = &.{}, .changes = changes.items } };
    }
    const moved = try matchReused(a, lines, additions, previous);
    const Matcher = struct {
        lines: []Line,
        old: []const Line,
        moved: *const Set,
        fn f(m: @This(), pos: usize, old_pos: usize) bool {
            const l = m.lines[pos];
            return l.prev != null and l.prev.? == old_pos and !m.moved.contains(l.id) and unchanged(l, m.old[old_pos]);
        }
    };
    const m: Matcher = .{ .lines = lines, .old = old, .moved = &moved };
    var start: usize = 0;
    while (start < @min(lines.len, old.len) and m.f(start, start)) start += 1;
    var end = lines.len;
    var old_end = old.len;
    while (end > start and old_end > start and m.f(end - 1, old_end - 1)) {
        end -= 1;
        old_end -= 1;
    }
    const removed = try a.alloc(bool, old_end - start);
    @memset(removed, true);
    for (lines[start..end]) |l| {
        const old_pos = l.prev orelse {
            try changes.append(a, .{ .added = true, .id = l.id });
            continue;
        };
        if (old_pos >= start and old_pos < old_end) removed[old_pos - start] = false;
        if (moved.contains(l.id)) {
            try changes.append(a, .{ .added = true, .id = l.id });
            const parent_moved = if (l.parent) |p| moved.contains(lines[p].id) else false;
            if (!parent_moved) {
                // The added branch replaces its whole old subtree, children it lost included.
                var d = old_pos + 1;
                while (d < old_end and old[d].depth > old[old_pos].depth) : (d += 1) {
                    if (d >= start) removed[d - start] = false;
                }
            }
        } else if (!unchanged(l, old[old_pos])) try changes.append(a, .{ .added = false, .id = l.id });
    }
    var ids: std.ArrayList(u32) = .empty;
    for (removed, start..) |r, pos| if (r) try ids.append(a, old[pos].id);
    std.mem.sort(u32, ids.items, {}, std.sort.asc(u32));
    if (changes.items.len == 0 and ids.items.len == 0) return .unchanged;
    return .{ .difference = .{ .removed = try ranges(a, ids.items), .changes = changes.items } };
}

fn ranges(a: std.mem.Allocator, sorted: []const u32) ![]const [2]u32 {
    var out: std.ArrayList([2]u32) = .empty;
    if (sorted.len == 0) return out.items;
    var lower = sorted[0];
    var upper = lower;
    for (sorted[1..]) |i| {
        if (i - upper > 1) {
            try out.append(a, .{ lower, upper });
            lower = i;
        }
        upper = i;
    }
    try out.append(a, .{ lower, upper });
    return out.items;
}
