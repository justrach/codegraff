const checked = @import("checked");

const Job = struct { id: u32, out: []u8 };

fn work(job: Job) void {
    job.out[0] = 1;
}

test {
    var buffer: [4]u8 = undefined;
    const t = try checked.spawn(.{}, work, .{Job{ .id = 1, .out = &buffer }});
    t.join();
}
