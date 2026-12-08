//! A serve session's event-tape position. The session's one in-flight
//! request advances it (serve and remote-control drains, under the session's
//! `busy` lock) while the remote-control poll and session create read it
//! under the state mutex, which the drain does not hold; so it is atomic.
const std = @import("std");

pub const Seq = struct {
    value: std.atomic.Value(u64),

    pub fn init(n: u64) Seq {
        return .{ .value = .init(n) };
    }

    /// The highest seq forwarded or persisted so far.
    pub fn last(self: *const Seq) u64 {
        return self.value.load(.monotonic);
    }

    /// A child event with seq `q` went to the tape.
    pub fn note(self: *Seq, q: u64) void {
        _ = self.value.fetchMax(q, .monotonic);
    }

    /// Claims the seq for an event the bridge writes itself.
    pub fn next(self: *Seq) u64 {
        return self.value.fetchAdd(1, .monotonic) + 1;
    }
};

test "a drain advancing the seq while polls read it never goes backwards" {
    var seq: Seq = .init(5);
    var stop: std.atomic.Value(bool) = .init(false);
    const Poll = struct {
        fn run(s: *Seq, done: *std.atomic.Value(bool), regressions: *std.atomic.Value(u32)) void {
            var prev: u64 = 0;
            while (!done.load(.acquire)) {
                const now = s.last();
                if (now < prev) _ = regressions.fetchAdd(1, .monotonic);
                prev = now;
            }
        }
    };
    var regressions: std.atomic.Value(u32) = .init(0);
    var polls: [3]std.Thread = undefined;
    for (&polls) |*t| t.* = try std.Thread.spawn(.{}, Poll.run, .{ &seq, &stop, &regressions });
    const Drain = struct {
        fn run(s: *Seq) void {
            var q: u64 = 6;
            while (q < 20_000) : (q += 1) {
                s.note(q);
                s.note(q - 3); // a replayed, older line never lowers it
                if (q % 1000 == 0) q = s.next();
            }
        }
    };
    const drain = try std.Thread.spawn(.{}, Drain.run, .{&seq});
    drain.join();
    stop.store(true, .release);
    for (polls) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), regressions.load(.acquire));
    try std.testing.expect(seq.last() >= 19_999);
}
