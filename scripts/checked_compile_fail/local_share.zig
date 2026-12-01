const std = @import("std");
const checked = @import("checked");

test {
    var heap = checked.Heap.init(std.testing.allocator, .{});
    defer _ = heap.deinit();
    const box = try heap.create(u32, 0);
    box.share();
}
