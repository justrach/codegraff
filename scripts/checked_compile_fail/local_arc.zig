const std = @import("std");
const checked = @import("checked");

test {
    var heap = checked.Heap.init(std.testing.allocator, .{});
    defer _ = heap.deinit();
    const a = try heap.arc(u32, 0);
    _ = a;
}
