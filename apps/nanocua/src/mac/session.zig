//! What one agent is working on. Agents connect one socket each: refs from
//! one's tree mean nothing to another, and neither moves the other's target
//! nor receives the other's diffs.
const std = @import("std");
const ax = @import("ax.zig");
const ax_compact = @import("ax_compact.zig");

pub const Session = struct {
    refs: ax.Refs,
    last: ?i32 = null,
    /// The last compact tree sent to this agent, the baseline of its next diff.
    compact: ax_compact.State,

    fn deinit(s: *Session) void {
        s.refs.deinit();
        s.compact.deinit();
    }
};

pub const Sessions = struct {
    gpa: std.mem.Allocator,
    map: std.AutoHashMapUnmanaged(u64, *Session) = .empty,

    pub fn get(s: *Sessions, conn: u64) !*Session {
        const gop = try s.map.getOrPut(s.gpa, conn);
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = s.map.remove(conn);
        const session = try s.gpa.create(Session);
        session.* = .{ .refs = .{ .gpa = s.gpa }, .compact = .{ .gpa = s.gpa } };
        gop.value_ptr.* = session;
        return session;
    }

    pub fn remove(s: *Sessions, conn: u64) void {
        const kv = s.map.fetchRemove(conn) orelse return;
        kv.value.deinit();
        s.gpa.destroy(kv.value);
    }

    pub fn deinit(s: *Sessions) void {
        var it = s.map.valueIterator();
        while (it.next()) |v| {
            v.*.deinit();
            s.gpa.destroy(v.*);
        }
        s.map.deinit(s.gpa);
    }
};

test "agents don't share refs or a target; a closed agent's are freed" {
    var s: Sessions = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    const a = try s.get(1);
    const b = try s.get(2);
    try std.testing.expect(a != b);
    a.last = 42;
    try std.testing.expectEqual(@as(?i32, null), b.last);
    try std.testing.expectEqual(a, try s.get(1));
    s.remove(1);
    s.remove(1);
    try std.testing.expectEqual(@as(?i32, null), (try s.get(1)).last);
}
