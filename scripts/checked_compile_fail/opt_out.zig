const checked = @import("checked");

const Handle = struct {
    fd: i32,
    pub const checked_send = false;
};

fn work(h: Handle) void {
    _ = h;
}

test {
    const t = try checked.spawn(.{}, work, .{Handle{ .fd = 3 }});
    t.join();
}
