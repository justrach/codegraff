//! ADR 0381: where `nanocua_default.find` may look once it knows the real
//! home, enumerated without asking the directory service for it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const nanocua = @import("nanocua_default.zig");
const within = nanocua.within;
const installRoot = nanocua.installRoot;
const inRoot = nanocua.inRoot;
const executable = nanocua.executable;

/// Every `real` with `within(home, real)` other than `home` itself is a prefix
/// of `home` that ends just before a '/'. True when one of them holds the app.
pub fn holds(io: Io, arena: Allocator, home: []const u8) bool {
    return nearest(io, arena, home) != null;
}

/// The nearest ancestor of `home` whose Applications folder holds the app.
fn nearest(io: Io, arena: Allocator, home: []const u8) ?[]const u8 {
    var it = ancestors(home);
    while (it.next()) |root| if (inRoot(io, arena, installRoot(arena, root) orelse continue) != null) return root;
    return null;
}

const Ancestors = struct {
    home: []const u8,
    end: usize,

    fn next(self: *Ancestors) ?[]const u8 {
        while (self.end > 1) {
            self.end -= 1;
            if (self.home[self.end] == '/') return self.home[0..self.end];
        }
        return null;
    }
};

fn ancestors(home: []const u8) Ancestors {
    const h = std.mem.trimEnd(u8, home, "/");
    return .{ .home = h, .end = h.len };
}

test "ADR 0381: ancestors name every real home `within` accepts, nearest first" {
    const homes = [_][]const u8{ "/Users/a/.harness/accounts/b", "/Users/a/", "/Users//a/x", "/x", "/", "", "rel/dir" };
    const reals = [_][]const u8{ "/Users", "/Users/", "/Users/a", "/Users/a/", "/Users/a/.harness", "/Users/a/.harness/accounts", "/Users/", "/Users//a", "/x", "/", "rel", "rel/" };
    for (homes) |home| for (reals) |real| {
        if (!within(home, real)) continue;
        const r = std.mem.trimEnd(u8, real, "/");
        if (std.mem.eql(u8, r, std.mem.trimEnd(u8, home, "/"))) continue;
        var it = ancestors(home);
        const found = while (it.next()) |a| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, a, "/"), r)) break true;
        } else false;
        try std.testing.expect(found);
    };
    var it = ancestors("/Users/a/.harness/b");
    try std.testing.expectEqualStrings("/Users/a/.harness", it.next().?);
    try std.testing.expectEqualStrings("/Users/a", it.next().?);
    try std.testing.expectEqualStrings("/Users", it.next().?);
    try std.testing.expect(it.next() == null);
}

test "ADR 0381: an app under an ancestor of HOME is seen without the account lookup" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "acct/inner");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    // `within` and the ancestors split on '/', the separator a macOS or Linux
    // HOME uses (Windows never asks for the account's home). Windows accepts
    // '/' in a path too, so the same shape runs there.
    const home = try std.fmt.allocPrint(arena, "{s}/acct/inner", .{base});
    // An app installed above the temp dir on this machine may answer; none below it.
    if (nearest(io, arena, home)) |found| try std.testing.expect(!std.mem.startsWith(u8, found, base));
    try tmp.dir.createDirPath(io, "Applications/nanocua.app/Contents/MacOS");
    try tmp.dir.writeFile(io, .{ .sub_path = "Applications/" ++ executable, .data = "" });
    try std.testing.expectEqualStrings(base, nearest(io, arena, home).?);
    try std.testing.expect(holds(io, arena, home));
}
