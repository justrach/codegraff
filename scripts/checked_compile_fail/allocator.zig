const std = @import("std");
const checked = @import("checked");

fn work(gpa: std.mem.Allocator) void {
    _ = gpa;
}

test {
    const t = try checked.spawn(.{}, work, .{std.testing.allocator});
    t.join();
}
