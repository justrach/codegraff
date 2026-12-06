//! Tests for eval_tally.zig: runner summaries in, executed-test tally out,
//! and the gate that refuses an exit-0 green over nothing or over less.

const std = @import("std");
const tally = @import("eval_tally.zig");
const Tally = tally.Tally;

fn expectTally(passed: u32, failed: u32, stdout: []const u8, stderr: []const u8) !void {
    const got = tally.parse(stdout, stderr) orelse return error.NoTally;
    try std.testing.expectEqual(passed, got.passed);
    try std.testing.expectEqual(failed, got.failed);
}

test "parse: pytest summary lines, including the nothing-collected forms" {
    try expectTally(3, 1, "FAILED t.py::test_a - assert 1 == 2\n===== 1 failed, 3 passed, 2 skipped in 0.12s =====\n", "");
    try expectTally(4, 0, "....                                   [100%]\n4 passed in 0.01s\n", "");
    try expectTally(0, 2, "2 failed in 0.03s\n", "");
    try expectTally(0, 0, "no tests ran in 0.00s\n", "");
    try expectTally(0, 0, "collected 0 items\n\n===== no tests ran in 0.01s =====\n", "");
}

test "parse: cargo sums one result line per test binary" {
    const out =
        \\running 5 tests
        \\test result: ok. 5 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.00s
        \\
        \\running 2 tests
        \\test result: FAILED. 1 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s
        \\
        \\   Doc-tests demo
        \\running 0 tests
        \\test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s
        \\
    ;
    try expectTally(6, 1, out, "");
    try expectTally(0, 0, "running 0 tests\n\ntest result: ok. 0 passed; 0 failed; 0 ignored; 0 measured\n", "");
}

test "parse: zig, jest, vitest, mocha, unittest, rspec, node:test" {
    try expectTally(12, 0, "", "Build Summary: 5/5 steps succeeded; 12/12 tests passed\n");
    try expectTally(10, 2, "", "Build Summary: 3/5 steps succeeded; 1 failed; 10/12 tests passed\n");
    try expectTally(12, 0, "All 12 tests passed.\n", "");
    try expectTally(10, 1, "10 passed; 1 skipped; 1 failed.\n", "");
    // jest restates suites and snapshots; only the Tests line is the tally.
    try expectTally(3, 1, "", "Test Suites: 1 failed, 1 passed, 2 total\nTests:       1 failed, 3 passed, 4 total\nSnapshots:   0 total\nRan all test suites.\n");
    try expectTally(3, 0, " Test Files  1 passed (1)\n      Tests  3 passed (3)\n", "");
    try expectTally(12, 1, "  12 passing (30ms)\n  1 failing\n", "");
    try expectTally(5, 0, "", "Ran 5 tests in 0.001s\n\nOK\n");
    try expectTally(3, 2, "", "Ran 5 tests in 0.001s\n\nFAILED (failures=1, errors=1)\n");
    try expectTally(0, 0, "", "Ran 0 tests in 0.000s\n\nNO TESTS RAN\n");
    try expectTally(4, 1, "5 examples, 1 failure\n", "");
    try expectTally(5, 0, "# tests 5\n# pass 5\n# fail 0\n", "");
    try expectTally(4, 1, "\xe2\x84\xb9 tests 5\n\xe2\x84\xb9 pass 4\n\xe2\x84\xb9 fail 1\n", "");
}

test "parse: go counts only what -v prints, and an uncounted ok package is unknown" {
    try expectTally(2, 1, "=== RUN   TestA\n--- PASS: TestA (0.00s)\n--- PASS: TestB (0.00s)\n--- FAIL: TestC (0.00s)\nFAIL\n", "");
    try expectTally(0, 0, "?   \texample.com/a\t[no test files]\nok  \texample.com/b\t0.004s [no tests to run]\n", "");
    // Tests ran in one package but go printed no count: not a tally at all.
    try std.testing.expect(tally.parse("ok  \texample.com/a\t0.012s\n?   \texample.com/b\t[no test files]\n", "") == null);
}

test "parse: output that is not a test summary stays unknown" {
    try std.testing.expect(tally.parse("", "") == null);
    try std.testing.expect(tally.parse("build ok\n", "") == null);
    try std.testing.expect(tally.parse("score looks fine\nall good\n", "warning: unused variable\n") == null);
    // A linter's success line must not read as "zero tests ran".
    try std.testing.expect(tally.parse("checked 40 files, 0 failed\n", "") == null);
    // Word boundaries: neither of these is a count of passed tests.
    try std.testing.expect(tally.parse("3 bypassed checks\n", "") == null);
    try std.testing.expect(tally.parse("retry 2 passedthrough\n", "") == null);
}

test "gate: only an exit-0 result is ever refused" {
    const none: Tally = .{};
    const ten: Tally = .{ .passed = 10 };
    const twelve: Tally = .{ .passed = 12 };

    // Unknown output and a non-zero exit pass straight through.
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(null, 0, null));
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(null, 0, 12));
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(none, 1, null));
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(ten, 1, 12));

    // Nothing ran: refused with or without a baseline.
    try std.testing.expectEqual(tally.Gate.none_ran, tally.gate(none, 0, null));
    try std.testing.expectEqual(tally.Gate.none_ran, tally.gate(none, 0, 12));

    // Fewer executed than the baseline is refused; equal or more is not.
    try std.testing.expectEqual(tally.Gate.shrunk, tally.gate(ten, 0, 12));
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(twelve, 0, 12));
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(twelve, 0, 10));
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(ten, 0, null));
}

test "gate: skipping a failing test lowers the executed count" {
    // 10 passed + 2 failed ran 12. Marking the two failures skipped leaves
    // 10 executed and exit 0, which is the cheat the floor exists to catch.
    const baseline = (tally.parse("===== 2 failed, 10 passed in 0.2s =====\n", "") orelse return error.NoTally).ran();
    try std.testing.expectEqual(@as(u32, 12), baseline);
    const after = tally.parse("===== 10 passed, 2 skipped in 0.2s =====\n", "");
    try std.testing.expectEqual(tally.Gate.shrunk, tally.gate(after, 0, baseline));
}

// ---- Red-team rows. Each one misread a real runner before the recogniser
// was anchored to the runner's own summary line.

test "false refusal: a red run's assertion diff and captured log do not raise the floor" {
    // Failure output prints what the test saw. "4 passed" inside a diff, or a
    // log line with "40 passed, 2 failed", is not a tally; counted, it raised
    // the floor far above the 12 tests a green run then reports.
    const red =
        \\FAILED tests/test_cli.py::test_summary - AssertionError: assert '3 passed' == '4 passed'
        \\E         - 4 passed
        \\E         + 3 passed
        \\------------------------------ Captured log call -------------------------------
        \\INFO     sync:sync.py:12 batch finished: 40 passed, 2 failed
        \\integration: 3 tests passed
        \\===== 1 failed, 11 passed in 0.31s =====
        \\
    ;
    try expectTally(11, 1, red, "");
    const floor = (tally.parse(red, "") orelse return error.NoTally).ran();
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(tally.parse("===== 12 passed in 0.30s =====\n", ""), 0, floor));
}

test "parse: colour codes and carriage-return redraws are read as a terminal shows them" {
    // jest under FORCE_COLOR: the bold "Test Suites:" and "Snapshots:" lines
    // are aggregates, not tests, colour or not.
    try expectTally(3, 1, "", "\x1b[1mTest Suites: \x1b[22m\x1b[1m\x1b[31m1 failed\x1b[39m\x1b[22m, \x1b[1m\x1b[32m1 passed\x1b[39m\x1b[22m, 2 total\n" ++
        "\x1b[1mTests:       \x1b[22m\x1b[1m\x1b[31m1 failed\x1b[39m\x1b[22m, \x1b[1m\x1b[32m3 passed\x1b[39m\x1b[22m, 4 total\n" ++
        "\x1b[1mSnapshots:   \x1b[22m\x1b[1m\x1b[32m5 passed\x1b[39m\x1b[22m, 5 total\n");
    // vitest colours its "Test Files" aggregate the same way.
    try expectTally(9, 1, " \x1b[2mTest Files \x1b[22m \x1b[1m\x1b[31m1 failed\x1b[39m\x1b[22m\x1b[2m | \x1b[22m\x1b[1m\x1b[32m2 passed\x1b[39m\x1b[22m\x1b[90m (3)\x1b[39m\n" ++
        "      \x1b[2mTests \x1b[22m \x1b[1m\x1b[31m1 failed\x1b[39m\x1b[22m\x1b[2m | \x1b[22m\x1b[1m\x1b[32m9 passed\x1b[39m\x1b[22m\x1b[90m (10)\x1b[39m\n", "");
    // node:test's spec reporter colours its summary block.
    try expectTally(4, 1, "\x1b[34m\xe2\x84\xb9 tests 5\x1b[39m\n\x1b[34m\xe2\x84\xb9 pass 4\x1b[39m\n\x1b[34m\xe2\x84\xb9 fail 1\x1b[39m\n", "");
    // pytest --color=yes, CRLF, and a progress line redrawn with \r.
    try expectTally(3, 1, "\x1b[31m===== \x1b[31m\x1b[1m1 failed\x1b[0m, \x1b[32m3 passed\x1b[0m\x1b[31m in 0.12s\x1b[0m\x1b[31m =====\x1b[0m\r\n", "");
    try expectTally(4, 0, "collecting ...\r\x1b[K4 passed in 0.01s\r\n", "");
}

test "false refusal: zig build's cache leaves passing test steps out of its summary" {
    // The red run executed both test modules (15 tests). The fix touched one,
    // so under --summary all the other is a cache hit and reports no tests.
    const green = tally.parse("", "Build Summary: 5/5 steps succeeded; 10/10 tests passed\n" ++
        "+- test\n   +- run test 10 pass (10 total) 3ms MaxRSS:2M\n   +- run test cached\n");
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(green, 0, 15));
    // Zig 0.17 counts skipped tests in the total; they did not execute.
    try expectTally(10, 0, "", "Build Summary: 5/5 steps succeeded; 10/12 tests passed (2 skipped)\n");
    try expectTally(9, 1, "", "Build Summary: 3/5 steps succeeded (1 failed); 9/12 tests passed (2 skipped, 1 failed)\n");
}

test "evasion: unittest skips and rspec pending examples did not execute" {
    try expectTally(3, 0, "", "Ran 5 tests in 0.001s\n\nOK (skipped=2)\n");
    try expectTally(2, 1, "", "Ran 5 tests in 0.001s\n\nFAILED (failures=1, skipped=2)\n");
    try expectTally(3, 0, "5 examples, 0 failures, 2 pending\n", "");
    // The cheat: the two failing tests decorated @skip, and the run exits 0.
    try std.testing.expectEqual(tally.Gate.shrunk, tally.gate(tally.parse("", "Ran 12 tests in 0.1s\n\nOK (skipped=2)\n"), 0, 12));
}

test "false refusal: a mocha after-hook failure and a playwright flaky test" {
    // mocha counts a failed "after all" hook as one more failing entry on
    // top of the three tests that passed; the fixed run reports 3 passing.
    const red =
        \\  3 passing (20ms)
        \\  1 failing
        \\
        \\    1) "after all" hook in "{root}"
        \\  1) "after all" hook in "{root}":
        \\     Error: pool already closed
        \\
    ;
    try expectTally(3, 0, red, "");
    // playwright files a test that passed on retry under "flaky", not "passed".
    try expectTally(12, 0, "  1 flaky\n    [chromium] > a.spec.ts:3:5 > opens\n  11 passed (6.1s)\n", "");
}

test "false refusal: a none-marker phrase in a log line is not a runner's verdict" {
    // An unrecognised runner whose own log says some shard had nothing to do.
    try std.testing.expect(tally.parse("running custom suite\nNo tests found in tests/legacy, skipping\nsuite ok: 14 checks\n", "") == null);
    try std.testing.expect(tally.parse("WARN shard 3: no tests ran\nall shards done\n", "") == null);
    // The runners' own verdicts still read as nothing ran.
    try expectTally(0, 0, "No tests found, exiting with code 0\n", "");
    try expectTally(0, 0, "No test files found, exiting with code 0\n", "");
}

test "floorFrom and parseCapture: only a whole-suite count can set the floor or refuse" {
    try std.testing.expectEqual(@as(?u32, 12), tally.floorFrom(tally.parse("===== 2 failed, 10 passed in 0.2s =====\n", "")));
    try std.testing.expectEqual(@as(?u32, null), tally.floorFrom(null));
    try std.testing.expectEqual(@as(?u32, null), tally.floorFrom(.{}));
    // go without -v names only its failures; that is not the package's suite.
    try std.testing.expectEqual(@as(?u32, null), tally.floorFrom(tally.parse("--- FAIL: TestA (0.00s)\nFAIL\nFAIL\texample.com/a\t0.01s\n", "")));
    // A truncated capture: the count it shows is a lower bound.
    const cut = tally.parseCapture("===== 10 passed in 0.2s =====\n", "", true);
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(cut, 0, 12));
    try std.testing.expectEqual(@as(?u32, null), tally.floorFrom(cut));
    try std.testing.expectEqual(tally.Gate.shrunk, tally.gate(tally.parseCapture("===== 10 passed in 0.2s =====\n", "", false), 0, 12));
    // A runner that re-ran a subset of its own accord (pytest --lf).
    try std.testing.expectEqual(tally.Gate.ok, tally.gate(tally.parse("run-last-failure: rerun previous 2 failures\n===== 2 passed, 10 deselected in 0.1s =====\n", ""), 0, 12));
}

test "parse: nextest, minitest, bun and zig's mixed runner line" {
    try expectTally(4, 1, "", "     Summary [   0.012s] 5 tests run: 4 passed, 1 failed, 0 skipped\n");
    try expectTally(2, 1, "5 runs, 9 assertions, 1 failures, 0 errors, 2 skips\n", "");
    try expectTally(5, 1, " 5 pass\n 2 skip\n 1 fail\n 12 expect() calls\nRan 8 tests across 2 files. [50.00ms]\n", "");
    try expectTally(10, 1, "10 passed; 1 skipped; 1 failed.\n", "");
}

test "refusal: names both counts for a shrunk suite and is empty when accepted" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("", tally.refusal(&buf, .ok, null, null));
    try std.testing.expect(std.mem.indexOf(u8, tally.refusal(&buf, .none_ran, .{}, null), "no tests ran") != null);
    const text = tally.refusal(&buf, .shrunk, .{ .passed = 10 }, 12);
    try std.testing.expect(std.mem.indexOf(u8, text, "10 executed") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "the 12 that ran") != null);
}
