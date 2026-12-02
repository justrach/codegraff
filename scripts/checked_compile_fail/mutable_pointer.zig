const checked = @import("checked");

fn work(total: *u64) void {
    total.* += 1;
}

test {
    var total: u64 = 0;
    const t = try checked.spawn(.{}, work, .{&total});
    t.join();
}
