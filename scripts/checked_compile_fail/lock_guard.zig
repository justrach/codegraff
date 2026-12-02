const checked = @import("checked");

fn work(guard: checked.Mutex(u32).Guard) void {
    guard.get().* += 1;
}

test {
    var m: checked.Mutex(u32) = .init(0);
    const t = try checked.spawn(.{}, work, .{m.lock()});
    t.join();
}
