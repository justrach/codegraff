const std = @import("std");
const checked = @import("checked").threaded;

fn work(box: checked.Box(*u32)) void {
    box.claim();
}

test {
    var heap = checked.Heap.init(std.testing.allocator, .{});
    defer _ = heap.deinit();
    var x: u32 = 0;
    const box = try heap.create(*u32, &x);
    const t = try checked.spawn(.{}, work, .{box});
    t.join();
}
