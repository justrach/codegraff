const std = @import("std");
const checked = @import("checked");

fn work(box: checked.Box(u32)) void {
    box.get().* += 1;
}

test {
    var heap = checked.Heap.init(std.testing.allocator, .{});
    defer _ = heap.deinit();
    const box = try heap.create(u32, 0);
    const t = try checked.spawn(.{}, work, .{box});
    t.join();
}
