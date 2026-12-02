const std = @import("std");
const checked = @import("checked").threaded;

test {
    var heap = checked.Heap.init(std.testing.allocator, .{});
    defer _ = heap.deinit();
    var x: u32 = 0;
    const a = try heap.arc(*u32, &x);
    a.release();
}
