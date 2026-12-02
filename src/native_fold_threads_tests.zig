//! One model response can carry several folded calls (a batch of `subagent`
//! calls, say), and exec's gateExec auto-loads each on the pool thread that
//! runs it. The loaded set has to stay exact under that.
const std = @import("std");
const fold = @import("native_fold.zig");

test "folded tools auto-loaded from several threads at once each load exactly once" {
    const saved_enabled = fold.enabled;
    const saved = fold.snapshot();
    defer {
        fold.enabled = saved_enabled;
        fold.restoreForTest(saved);
    }
    fold.enabled = true;
    fold.restoreForTest(.{});

    const Worker = struct {
        fn run(offset: usize) void {
            var round: usize = 0;
            while (round < 50) : (round += 1) {
                for (0..fold.folded.len) |k| {
                    const name = fold.folded[(k + offset) % fold.folded.len];
                    _ = fold.gateExec(std.testing.allocator, name, false);
                    fold.markLoaded(name);
                    _ = fold.isLoaded(name);
                    _ = fold.loadSeq(name);
                }
                if (round % 10 == 0) fold.unloadForTest(fold.folded[offset % fold.folded.len]);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{i * 3});
    for (threads) |t| t.join();
    // A final pass from this thread loads anything the last unloads removed.
    for (fold.folded) |name| fold.markLoaded(name);

    const loaded = fold.snapshot();
    try std.testing.expectEqual(fold.folded.len, loaded.len);
    for (fold.folded) |name| {
        var hits: usize = 0;
        for (loaded.names()) |n| {
            if (std.mem.eql(u8, n, name)) hits += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), hits);
    }
    // Sequences are distinct: no two slots share an admission.
    for (loaded.seqs[0..loaded.len], 0..) |a, i| {
        for (loaded.seqs[i + 1 .. loaded.len]) |b| try std.testing.expect(a != b);
    }
}
