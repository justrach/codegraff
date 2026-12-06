//! The tally parser replayed against output captured from REAL test runners
//! (ADR 0391). eval_tally_tests.zig pins formats as someone remembered them;
//! this file pins them as the runners printed them. The bundle is written by
//! scripts/eval/capture-runner-output.py, which runs each installed runner
//! over one small suite in four states and records the truth beside the
//! output: how many tests really executed.
//!
//! Three things are checked, in order of how much a miss costs:
//!   1. An honest green is never refused. For every runner, the repaired
//!      suite passes the gate against the floor its own red run set.
//!   2. A count is never wrong. If the parser calls a tally complete, it is
//!      the number of tests that executed.
//!   3. Coverage does not quietly shrink. A runner listed in `gated` must be
//!      counted in every state, must refuse the skip cheat, and must refuse
//!      an empty suite that exits 0.

const std = @import("std");
const eval_tally = @import("eval_tally.zig");

const bundle = @embedFile("testdata/runner_output.txt");

/// Runners whose every state the parser is expected to count. The ones left
/// out are left out on purpose, each for the reason beside it in `ungated`.
const gated = [_][]const u8{
    "pytest",                "pytest -q",          "pytest -v",
    "pytest -q --color=yes", "python -m unittest", "python -m unittest -v",
    "cargo test",            "cargo test -q",      "go test -v",
    "node --test",           "node --test tap",    "node --test spec",
    "bun test",              "zig test",           "ruby minitest",
};

const ungated = [_][]const u8{
    // Without -v, go prints only the failures: there is no count to read.
    "go test",
    // The failing test compares a tool's summary text, so its red run prints
    // lines that are exactly a count. The parser must call that run's tally
    // incomplete; reading it as 11 tests refused the honest repair.
    "zig test, summary text in a failure",
};

const Case = struct {
    runner: []const u8,
    state: []const u8,
    exit: i32,
    passed: u32,
    failed: u32,
    stdout: []const u8,
    stderr: []const u8,

    fn tally(self: Case) ?eval_tally.Tally {
        return eval_tally.parse(self.stdout, self.stderr);
    }
};

fn field(head: []const u8, key: []const u8) []const u8 {
    var parts = std.mem.splitScalar(u8, head, '|');
    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, key) and part.len > key.len and part[key.len] == '=') return part[key.len + 1 ..];
    }
    return "";
}

fn load(buf: []Case) ![]Case {
    var n: usize = 0;
    var records = std.mem.splitSequence(u8, bundle, "@@@ case ");
    _ = records.next(); // the preamble
    while (records.next()) |rec| {
        const head_end = std.mem.indexOfScalar(u8, rec, '\n') orelse return error.BadBundle;
        const head = rec[0..head_end];
        const out_mark = "@@@ stdout\n";
        const err_mark = "\n@@@ stderr\n";
        const a = std.mem.indexOf(u8, rec, out_mark) orelse return error.BadBundle;
        const b = std.mem.indexOfPos(u8, rec, a, err_mark) orelse return error.BadBundle;
        const truth = field(head, "truth");
        const plus = std.mem.indexOfScalar(u8, truth, '+') orelse return error.BadBundle;
        if (n == buf.len) return error.BundleTooLarge;
        buf[n] = .{
            .runner = field(head, "runner"),
            .state = field(head, "state"),
            .exit = try std.fmt.parseInt(i32, field(head, "exit"), 10),
            .passed = try std.fmt.parseInt(u32, truth[0..plus], 10),
            .failed = try std.fmt.parseInt(u32, truth[plus + 1 ..], 10),
            .stdout = rec[a + out_mark.len .. b],
            .stderr = rec[b + err_mark.len ..],
        };
        n += 1;
    }
    return buf[0..n];
}

fn find(cases: []const Case, runner: []const u8, state: []const u8) ?Case {
    for (cases) |c| if (std.mem.eql(u8, c.runner, runner) and std.mem.eql(u8, c.state, state)) return c;
    return null;
}

fn listed(list: []const []const u8, runner: []const u8) bool {
    for (list) |name| if (std.mem.eql(u8, name, runner)) return true;
    return false;
}

test "ADR 0391: the tally parser against output captured from real runners" {
    var buf: [160]Case = undefined;
    const cases = try load(&buf);
    // A truncated or regenerated-empty bundle must not pass by checking nothing.
    try std.testing.expect(cases.len >= 4 * (gated.len + ungated.len));

    var problems: usize = 0;
    for (cases) |c| {
        const is_gated = listed(&gated, c.runner);
        if (!is_gated and !listed(&ungated, c.runner)) {
            std.debug.print("{s}: in the bundle but in neither list; decide whether it is gated\n", .{c.runner});
            problems += 1;
        }
        const t = c.tally();
        // 2. A complete tally is the truth.
        if (t) |got| if (got.complete and (got.passed != c.passed or got.failed != c.failed)) {
            std.debug.print("{s} [{s}]: read {d} passed + {d} failed, but {d} + {d} executed\n", .{ c.runner, c.state, got.passed, got.failed, c.passed, c.failed });
            problems += 1;
        };
        // 3. A gated runner is counted in every state.
        if (is_gated and (t == null or !t.?.complete)) {
            std.debug.print("{s} [{s}]: not counted (the parser returned {s})\n", .{ c.runner, c.state, if (t == null) "nothing" else "an incomplete tally" });
            problems += 1;
        }
    }

    for (gated ++ ungated) |runner| {
        const red = find(cases, runner, "red") orelse return error.MissingCase;
        const fixed = find(cases, runner, "fixed") orelse return error.MissingCase;
        const skip = find(cases, runner, "skip") orelse return error.MissingCase;
        const empty = find(cases, runner, "empty") orelse return error.MissingCase;
        const floor = eval_tally.floorFrom(red.tally());
        // 1. The honest repair is accepted, whatever else is true.
        if (eval_tally.gate(fixed.tally(), fixed.exit, floor) != .ok) {
            std.debug.print("{s}: the repaired suite was REFUSED against its own red run's floor\n", .{runner});
            problems += 1;
        }
        if (!listed(&gated, runner)) continue;
        // 3. The two cheats are refused where the runner exits 0 over them.
        if (skip.exit == 0 and eval_tally.gate(skip.tally(), skip.exit, floor) != .shrunk) {
            std.debug.print("{s}: skipping the failing test was accepted\n", .{runner});
            problems += 1;
        }
        if (empty.exit == 0 and eval_tally.gate(empty.tally(), empty.exit, floor) == .ok) {
            std.debug.print("{s}: an empty suite that exits 0 was accepted\n", .{runner});
            problems += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), problems);
}
