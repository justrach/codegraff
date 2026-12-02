const checked = @import("checked");

fn work(items: anytype) void {
    items[0] = 1;
}

test {
    var items = [_]u8{ 0, 0 };
    const slice: []u8 = &items;
    const t = try checked.spawn(.{}, work, .{slice});
    t.join();
}
