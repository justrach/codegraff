const checked = @import("checked");

fn work(m: *checked.Mutex([]u8)) void {
    _ = m;
}

test {
    var items = [_]u8{ 0, 0 };
    var m: checked.Mutex([]u8) = .init(&items);
    const t = try checked.spawn(.{}, work, .{&m});
    t.join();
}
